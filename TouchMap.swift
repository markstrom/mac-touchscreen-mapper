// touchmap — map a USB HID touchscreen to the display it is actually attached to.
//
// macOS has no touchscreen support. A USB touch panel enumerates as a HID device
// reporting absolute coordinates, and macOS maps those coordinates onto whichever
// display currently holds the cursor. Touching an external panel therefore clicks
// somewhere on your laptop screen instead.
//
// This tool seizes the panel, converts its absolute coordinates against the target
// display's real global bounds, and posts its own mouse events there.

import Foundation
import IOKit
import IOKit.hid
import CoreGraphics
import ColorSync
import ApplicationServices

// HID usage constants.
let kUsagePageGD        = 0x01   // Generic Desktop
let kUsagePageButton    = 0x09
let kUsagePageDigitizer = 0x0D
let kUsageX             = 0x30
let kUsageY             = 0x31
let kUsageTipSwitch     = 0x42
let kUsageTouchScreen   = 0x04

// ── Options ──────────────────────────────────────────────────────────────────
var optSeize        = true
var optVerbose      = false
var optDebug        = false
var optMultitouch   = false
var optProbeModes   = false
var optInvertScroll = false
var optScrollScale  = 1.0
var optHoldTime     = 0.5
var optDisplayUUID: String? = nil
var optVendor: Int? = nil
var optProduct: Int? = nil
var optListDisplays = false
var optListDevices  = false
var optStatus       = false
var optProbeAccess  = false   // hidden: used by --status, see probeOwnAccess()

let VERSION      = "1.1.1"
let INSTALL_PATH = "/usr/local/bin/touchmap"
let AGENT_LABEL  = "io.github.markstrom.touchmap"

var argIt = CommandLine.arguments.dropFirst().makeIterator()

/// A flag that takes a value must actually get one, and it must parse. Silently
/// falling back to a default hides typos until someone wonders why --hold-time
/// made no difference.
func value(for flag: String) -> String {
    guard let v = argIt.next(), !v.hasPrefix("--") else {
        die("\(flag) needs a value")
    }
    return v
}

func doubleValue(for flag: String) -> Double {
    let s = value(for: flag)
    guard let d = Double(s), d.isFinite else { die("\(flag): '\(s)' is not a number") }
    return d
}

func idValue(for flag: String) -> Int {
    let s = value(for: flag)
    let parsed = (s.hasPrefix("0x") || s.hasPrefix("0X"))
        ? Int(s.dropFirst(2), radix: 16)
        : Int(s)
    guard let v = parsed else { die("\(flag): '\(s)' is not a number (use 1234 or 0x04D2)") }
    return v
}

while let a = argIt.next() {
    switch a {
    case "--no-seize":      optSeize = false
    case "-v", "--verbose": optVerbose = true
    case "--debug":         optDebug = true; optVerbose = true
    case "--multitouch":    optMultitouch = true
    case "--probe-modes":   optProbeModes = true; optMultitouch = true
    case "--invert-scroll": optInvertScroll = true
    case "--scroll-scale":  optScrollScale = doubleValue(for: a)
    case "--hold-time":     optHoldTime = doubleValue(for: a)
    case "--display":       optDisplayUUID = value(for: a)
    case "--vendor":        optVendor = idValue(for: a)
    case "--product":       optProduct = idValue(for: a)
    case "--list-displays": optListDisplays = true
    case "--list-devices":  optListDevices = true
    case "--status":        optStatus = true
    case "--probe-access":  optProbeAccess = true
    case "--version":       print("touchmap \(VERSION)"); exit(0)
    case "-h", "--help":
        print("""
        touchmap — map a USB HID touchscreen to the display it belongs to

        USAGE
          touchmap [options]

        SETUP
          --status            Check installation, permissions and hardware, then exit
          --version           Print the version and exit

        DEVICE
          --list-devices      List touchscreen-capable HID devices and exit
          --vendor <id>       Vendor ID (decimal or 0x hex). Default: auto-detect
          --product <id>      Product ID. Default: auto-detect

        DISPLAY
          --list-displays     List connected displays and exit
          --display <uuid>    Target display UUID. Default: first external display

        GESTURES
          --hold-time <sec>   Hold duration before a press becomes scroll (0.5)
          --scroll-scale <n>  Scroll speed multiplier (1.0)
          --invert-scroll     Reverse scroll direction

        DIAGNOSTICS
          -v, --verbose       Log interpreted gestures
          --debug             Log every HID report and element
          --no-seize          Do not take exclusive control of the device
          --multitouch        Try to switch the panel into multitouch mode
          --probe-modes       Write every Device Mode value and read each back
        """)
        exit(0)
    default:
        FileHandle.standardError.write("unknown argument: \(a)\n".data(using: .utf8)!)
        exit(2)
    }
}

// Validate combinations here, before any mode acts on them — otherwise a flag
// error goes unreported whenever an early-exit mode such as --list-devices runs
// first.
if (optVendor == nil) != (optProduct == nil) {
    die("--vendor and --product must be given together")
}

func log(_ s: String) { print(s); fflush(stdout) }
func die(_ s: String) -> Never {
    FileHandle.standardError.write("error: \(s)\n".data(using: .utf8)!); exit(1)
}
func hexRC(_ r: IOReturn) -> String { String(format: "0x%08X", UInt32(bitPattern: r)) }

// ── Displays ─────────────────────────────────────────────────────────────────
func displayUUID(_ id: CGDirectDisplayID) -> String? {
    guard let ref = CGDisplayCreateUUIDFromDisplayID(id)?.takeRetainedValue() else { return nil }
    return CFUUIDCreateString(nil, ref) as String?
}

func onlineDisplays() -> [CGDirectDisplayID] {
    var count: UInt32 = 0
    CGGetOnlineDisplayList(0, nil, &count)
    var ids = [CGDirectDisplayID](repeating: 0, count: Int(count))
    CGGetOnlineDisplayList(count, &ids, &count)
    return Array(ids.prefix(Int(count)))
}

if optListDisplays {
    for id in onlineDisplays() {
        let b = CGDisplayBounds(id)
        let builtin = CGDisplayIsBuiltin(id) != 0 ? "  [built-in]" : ""
        log("\(displayUUID(id) ?? "?")  \(Int(b.width))x\(Int(b.height)) @ (\(Int(b.minX)),\(Int(b.minY)))\(builtin)")
    }
    exit(0)
}

func resolveTarget() -> CGDirectDisplayID? {
    let all = onlineDisplays()
    if let want = optDisplayUUID {
        return all.first { displayUUID($0)?.caseInsensitiveCompare(want) == .orderedSame }
    }
    return all.first { CGDisplayIsBuiltin($0) == 0 }
}

/// Resolves the target display's bounds on demand.
///
/// An earlier version cached the rectangle and refreshed it from
/// CGDisplayRegisterReconfigurationCallback. That callback proved unreliable in a
/// plain command line process — dragging the panel to the other side in System
/// Settings produced no notification at all, so the cached rectangle kept pointing
/// at where the display used to be and touches landed on empty desktop.
///
/// Only the display *id* is cached now, and the bounds are looked up once per
/// gesture — see `activeBounds`. That picks up any rearrangement on the next touch
/// without needing a notification at all.
///
/// CGDisplayBounds is not free: measured at ~11 µs per call on an M2, because it
/// is an IPC round trip to the window server rather than a memory read. Negligible
/// once per gesture; wasteful at the ~125 reports per second a drag produces.
final class Target {
    private var id: CGDirectDisplayID?
    private var logged = CGRect.null

    func bounds() -> CGRect {
        if id == nil { id = resolveTarget() }

        var b = id.map { CGDisplayBounds($0) } ?? .null
        if b.isEmpty || b.isNull {
            // The display went away, or its id was recycled. Look again.
            id = resolveTarget()
            b = id.map { CGDisplayBounds($0) } ?? .null
        }

        if b != logged {
            logged = b
            if b.isEmpty || b.isNull {
                log("display: not found — touches ignored until it is connected")
                // A typo in --display would otherwise wait forever in silence.
                if optDisplayUUID != nil {
                    for d in onlineDisplays() {
                        let db = CGDisplayBounds(d)
                        log("  connected: \(displayUUID(d) ?? "?")  \(Int(db.width))x\(Int(db.height))")
                    }
                }
            } else {
                let uuid = id.flatMap { displayUUID($0) } ?? "?"
                log("display: \(uuid)  \(Int(b.width))x\(Int(b.height)) @ (\(Int(b.minX)),\(Int(b.minY)))")
            }
        }
        return b
    }

    /// Force the id to be looked up again — the target may now be a different
    /// display entirely, for instance when the one named by --display reconnects.
    func invalidate() { id = nil }
}
let target = Target()

// ── Device discovery ─────────────────────────────────────────────────────────
struct DeviceID { let vendor: Int; let product: Int; let name: String }

func deviceProp(_ d: IOHIDDevice, _ key: String) -> Int {
    (IOHIDDeviceGetProperty(d, key as CFString) as? Int) ?? -1
}

/// Any USB HID device whose primary usage says "touch screen". That is the class
/// of panel this tool targets: the Windows-style USB HID digitizer.
///
/// The USB filter matters. A MacBook's built-in trackpad is also a digitizer with
/// usage 0x04, reached over SPI. Without the transport check this tool could seize
/// the trackpad and leave the machine without a pointing device.
func findTouchDevices() -> [DeviceID] {
    let m = IOHIDManagerCreate(kCFAllocatorDefault, IOOptionBits(kIOHIDOptionsTypeNone))
    IOHIDManagerSetDeviceMatching(m, [
        kIOHIDPrimaryUsagePageKey: kUsagePageDigitizer,
        kIOHIDPrimaryUsageKey: kUsageTouchScreen,
    ] as CFDictionary)
    guard let set = IOHIDManagerCopyDevices(m) as? Set<IOHIDDevice> else { return [] }

    var seen = Set<String>()
    var out: [DeviceID] = []
    for d in set {
        let transport = (IOHIDDeviceGetProperty(d, kIOHIDTransportKey as CFString) as? String) ?? ""
        guard transport.caseInsensitiveCompare("USB") == .orderedSame else { continue }
        let v = deviceProp(d, kIOHIDVendorIDKey), p = deviceProp(d, kIOHIDProductIDKey)
        guard v > 0, p >= 0 else { continue }
        let key = "\(v):\(p)"
        if seen.insert(key).inserted {
            let name = (IOHIDDeviceGetProperty(d, kIOHIDProductKey as CFString) as? String) ?? "unnamed"
            out.append(DeviceID(vendor: v, product: p, name: name))
        }
    }
    return out.sorted { $0.vendor == $1.vendor ? $0.product < $1.product : $0.vendor < $1.vendor }
}

if optListDevices {
    let found = findTouchDevices()
    if found.isEmpty {
        log("no touchscreen HID devices found")
        log("(a panel must expose usage page 0x0D usage 0x04 — check it is plugged in)")
    }
    for d in found {
        log(String(format: "vendor 0x%04X  product 0x%04X  %@", d.vendor, d.product, d.name))
    }
    exit(0)
}

// ── Status ───────────────────────────────────────────────────────────────────
/// Interrogate the system directly rather than inferring state from the log.
/// IOHIDCheckAccess and AXIsProcessTrusted give definitive answers for the two
/// permissions that this tool lives or dies by.
func runningPIDs() -> [Int32] {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/usr/bin/pgrep")
    p.arguments = ["-x", "touchmap"]
    let pipe = Pipe()
    p.standardOutput = pipe
    p.standardError = FileHandle.nullDevice
    guard (try? p.run()) != nil else { return [] }
    let data = pipe.fileHandleForReading.readDataToEndOfFile()
    p.waitUntilExit()
    let me = ProcessInfo.processInfo.processIdentifier
    return String(decoding: data, as: UTF8.self)
        .split(separator: "\n").compactMap { Int32($0) }.filter { $0 != me }
}

// ── Permission probe ─────────────────────────────────────────────────────────
// TCC does not judge a command-line tool by itself. It judges the tool's
// *responsible process*: run from Terminal that is Terminal, so
// IOHIDCheckAccess and AXIsProcessTrusted answer for Terminal's grants, not for
// /usr/local/bin/touchmap's. --status therefore reported "NOT granted" to people
// who had granted both permissions correctly (issue #12), while the agent, which
// launchd starts as its own responsible process, worked fine.
//
// So --status does not ask about itself. It re-runs this binary with
// responsibility disclaimed, which makes the child its own responsible process
// exactly as under launchd, and reports the child's answer.
if optProbeAccess {
    print(IOHIDCheckAccess(kIOHIDRequestTypeListenEvent) == kIOHIDAccessTypeGranted ? 1 : 0)
    print(AXIsProcessTrusted() ? 1 : 0)
    exit(0)
}

/// (inputMonitoring, accessibility) as TCC sees them for `path` itself, or nil if
/// that could not be determined. responsibility_spawnattrs_setdisclaim is private
/// but long-standing; Chromium, LLDB and Qt Creator use it for the same reason.
func probeOwnAccess(path: String) -> (Bool, Bool)? {
    typealias Disclaim = @convention(c) (UnsafeMutablePointer<posix_spawnattr_t?>, Int32) -> Int32
    guard let sym = dlsym(UnsafeMutableRawPointer(bitPattern: -2), // RTLD_DEFAULT
                          "responsibility_spawnattrs_setdisclaim") else { return nil }
    let disclaim = unsafeBitCast(sym, to: Disclaim.self)

    var attr: posix_spawnattr_t? = nil
    posix_spawnattr_init(&attr)
    defer { posix_spawnattr_destroy(&attr) }
    guard disclaim(&attr, 1) == 0 else { return nil }

    var fds: [Int32] = [0, 0]
    guard pipe(&fds) == 0 else { return nil }
    var actions: posix_spawn_file_actions_t? = nil
    posix_spawn_file_actions_init(&actions)
    defer { posix_spawn_file_actions_destroy(&actions) }
    posix_spawn_file_actions_adddup2(&actions, fds[1], STDOUT_FILENO)
    posix_spawn_file_actions_addclose(&actions, fds[0])

    var pid: pid_t = 0
    let argv: [UnsafeMutablePointer<CChar>?] = [strdup(path), strdup("--probe-access"), nil]
    defer { argv.forEach { free($0) } }
    let rc = posix_spawn(&pid, path, &actions, &attr, argv, environ)
    close(fds[1])
    guard rc == 0 else { close(fds[0]); return nil }

    let out = FileHandle(fileDescriptor: fds[0], closeOnDealloc: true).readDataToEndOfFile()
    var status: Int32 = 0
    waitpid(pid, &status, 0)
    let lines = String(decoding: out, as: UTF8.self).split(separator: "\n")
    guard lines.count == 2 else { return nil }
    return (lines[0] == "1", lines[1] == "1")
}

if optStatus {
    let green = "\u{1B}[32m", red = "\u{1B}[31m", yellow = "\u{1B}[33m", off = "\u{1B}[0m"
    func ok(_ s: String)   { log("  \(green)ok\(off)   \(s)") }
    func bad(_ s: String)  { log("  \(red)fail\(off) \(s)") }
    func warn(_ s: String) { log("  \(yellow)note\(off) \(s)") }

    log("touchmap status")
    log("")

    let fm = FileManager.default
    let agentPath = NSHomeDirectory() + "/Library/LaunchAgents/\(AGENT_LABEL).plist"

    fm.isExecutableFile(atPath: INSTALL_PATH)
        ? ok("binary installed: \(INSTALL_PATH)")
        : bad("binary not installed at \(INSTALL_PATH) — run ./install.sh")

    fm.fileExists(atPath: agentPath)
        ? ok("starts automatically at login")
        : bad("LaunchAgent not installed — run ./install.sh")

    let pids = runningPIDs()
    pids.isEmpty
        ? bad("not running — launchctl kickstart -k gui/$UID/\(AGENT_LABEL)")
        : ok("running (pid \(pids.map(String.init).joined(separator: " ")))")

    // Permissions apply to the binary being executed, so say which one that is.
    //
    // Not from argv[0]: invoked through PATH that is the bare command name, and
    // URL(fileURLWithPath:) then resolves it against the working directory. The
    // check reported paths that did not exist and warned about the installed
    // binary while running it — from the very invocation the README recommends.
    // Bundle.main.executablePath is the actual image path in both cases.
    let selfPath = (Bundle.main.executablePath.map {
        URL(fileURLWithPath: $0).resolvingSymlinksInPath().path
    }) ?? INSTALL_PATH
    let installed = URL(fileURLWithPath: INSTALL_PATH).resolvingSymlinksInPath().path
    if selfPath != installed {
        warn("checking THIS copy (\(selfPath)), not the installed one.")
        warn("permissions are per-binary — run '\(INSTALL_PATH) --status' for the real answer.")
    }

    let access: (Bool, Bool)
    if let probed = probeOwnAccess(path: selfPath) {
        access = probed
    } else {
        // Fall back to asking in-process. From Terminal this answers for
        // Terminal, so say so rather than present it as the binary's answer.
        access = (IOHIDCheckAccess(kIOHIDRequestTypeListenEvent) == kIOHIDAccessTypeGranted,
                  AXIsProcessTrusted())
        warn("could not check the binary on its own; the answers below may be")
        warn("those of the app you ran this from (Terminal), not of touchmap.")
    }

    if access.0 {
        ok("Input Monitoring granted — can read the panel")
    } else {
        bad("Input Monitoring NOT granted — the panel cannot be read")
        log("       open \"x-apple.systempreferences:com.apple.preference.security?Privacy_ListenEvent\"")
        log("       then add \(INSTALL_PATH)")
    }

    if access.1 {
        ok("Accessibility granted — can move the cursor and click")
    } else {
        bad("Accessibility NOT granted — clicks go nowhere")
        log("       open \"x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility\"")
        log("       then add \(INSTALL_PATH)")
    }

    let devices = findTouchDevices()
    if let d = devices.first {
        ok(String(format: "touchscreen: %@ (vendor 0x%04X, product 0x%04X)",
                  d.name, d.vendor, d.product))
        if devices.count > 1 { warn("\(devices.count) touchscreens present — first one is used") }
    } else {
        bad("no USB touchscreen found — is the panel plugged in?")
    }

    if let id = resolveTarget() {
        let b = CGDisplayBounds(id)
        ok("target display: \(Int(b.width))x\(Int(b.height)) @ (\(Int(b.minX)),\(Int(b.minY)))")
    } else {
        bad("no external display found")
    }

    exit(0)
}

// Resolve which panel to drive: explicit flags win, otherwise auto-detect.
let deviceID: DeviceID
if let v = optVendor, let p = optProduct {
    deviceID = DeviceID(vendor: v, product: p, name: "specified on command line")
} else {
    let found = findTouchDevices()
    guard let first = found.first else {
        die("""
            no touchscreen found.
            Run with --list-devices to see what is connected, and pass
            --vendor/--product if your panel is not detected automatically.
            """)
    }
    if found.count > 1 {
        log("note: \(found.count) touchscreens found, using the first — override with --vendor/--product")
    }
    deviceID = first
}
log(String(format: "device: %@ (vendor 0x%04X, product 0x%04X)",
           deviceID.name, deviceID.vendor, deviceID.product))

_ = target.bounds()   // resolve and log the target once at startup

// Belt and braces. The bounds are read fresh on every touch anyway, so this only
// forces the display *id* to be looked up again — which matters when the target
// is named by --display and that display reconnects with a different id.
CGDisplayRegisterReconfigurationCallback({ _, flags, _ in
    guard !flags.contains(.beginConfigurationFlag) else { return }
    target.invalidate()
}, nil)

// ── Gesture state ────────────────────────────────────────────────────────────
// A panel may deliver on either of two paths depending on its mode:
//   Mouse collection      button 1 + absolute X/Y   (mouse emulation)
//   Digitizer collection  TipSwitch + absolute X/Y  (per finger)
// Both are treated the same way: one "contact" per HID collection.
struct Contact {
    var x = 0, y = 0
    var xMin = 0, xMax = 0
    var yMin = 0, yMax = 0
    var down = false
    var fromDigitizer = false   // digitizer collection, as opposed to mouse emulation

    var hasPos: Bool { xMax > xMin && yMax > yMin }

    /// Position as a 0...1 fraction of the panel surface.
    ///
    /// Logical minimum is not always zero — the reference panel reports 0..16383
    /// but the HID spec does not require it, and assuming zero silently maps every
    /// touch to the wrong place on hardware that does otherwise. Clamped because a
    /// controller reporting slightly past its declared maximum near the bezel
    /// would otherwise place the cursor outside the target display entirely.
    var fraction: (x: Double, y: Double) {
        let fx = Double(x - xMin) / Double(xMax - xMin)
        let fy = Double(y - yMin) / Double(yMax - yMin)
        return (Swift.min(Swift.max(fx, 0), 1), Swift.min(Swift.max(fy, 0), 1))
    }
}
var contacts: [UInt32: Contact] = [:]

enum Phase { case idle, pending, dragging, scrolling }
var phase: Phase = .idle

var lastPt = CGPoint.zero        // latest finger position, global coordinates
var touchStart = CGPoint.zero    // where the finger first landed
var touchStartAt: TimeInterval = 0
var scrollAnchor = CGPoint.zero  // point we last scrolled from
var lastUpPt = CGPoint.zero
var lastDownAt: TimeInterval = 0
var clickState = 1
var activeBounds = CGRect.null   // target display, resolved once per gesture

let MOVE_SLOP = 8.0              // how far a finger may drift and still count as still

func nowTS() -> TimeInterval { Date().timeIntervalSince1970 }

func post(_ type: CGEventType, _ p: CGPoint) {
    guard let e = CGEvent(mouseEventSource: nil, mouseType: type,
                          mouseCursorPosition: p, mouseButton: .left) else { return }
    e.setIntegerValueField(.mouseEventClickState, value: Int64(clickState))
    e.post(tap: .cghidEventTap)
}

func postScroll(_ dx: Double, _ dy: Double) {
    let sign = optInvertScroll ? -1.0 : 1.0
    let vy = Int32((sign * dy * optScrollScale).rounded())
    let vx = Int32((sign * dx * optScrollScale).rounded())
    guard vx != 0 || vy != 0 else { return }
    guard let e = CGEvent(scrollWheelEvent2Source: nil, units: .pixel,
                          wheelCount: 2, wheel1: vy, wheel2: vx, wheel3: 0) else { return }
    e.post(tap: .cghidEventTap)
    if optVerbose { log("scroll \(vx),\(vy)") }
}

func updateClickState(_ p: CGPoint) {
    let t = nowTS()
    let near = hypot(p.x - lastUpPt.x, p.y - lastUpPt.y) < 12
    clickState = (t - lastDownAt < 0.45 && near) ? min(clickState + 1, 3) : 1
    lastDownAt = t
}

/// Called every 50 ms. A finger held still produces no value changes and therefore
/// no HID callbacks, so the transition into scroll mode has to be timer-driven.
func checkHold() {
    guard phase == .pending,
          nowTS() - touchStartAt >= optHoldTime,
          hypot(lastPt.x - touchStart.x, lastPt.y - touchStart.y) <= MOVE_SLOP
    else { return }
    // The button has been down since touch-down; release it before scrolling.
    post(.leftMouseUp, lastPt)
    lastUpPt = lastPt
    phase = .scrolling
    scrollAnchor = lastPt
    if optVerbose { log("scroll mode  \(Int(lastPt.x)),\(Int(lastPt.y))") }
}

func emit() {
    var downs = contacts.values.filter { $0.down && $0.hasPos }

    // A panel switched into multitouch mode reports the same finger on both the
    // digitizer and its mouse-emulation collection. Counting both would make one
    // finger look like two and silently turn every tap into a scroll. The
    // digitizer wins whenever it is speaking.
    if downs.contains(where: { $0.fromDigitizer }) {
        downs = downs.filter { $0.fromDigitizer }
    }

    // ── All fingers lifted ───────────────────────────────────────────────────
    // Releasing works off lastPt, so it needs no bounds at all.
    if downs.isEmpty {
        switch phase {
        case .pending, .dragging:
            post(.leftMouseUp, lastPt)
            lastUpPt = lastPt
            if optVerbose { log("up    \(Int(lastPt.x)),\(Int(lastPt.y))") }
        case .scrolling, .idle:
            break   // button was already released when scroll mode engaged
        }
        phase = .idle
        return
    }

    // Resolve the display once, when the gesture starts. A screen cannot be
    // rearranged while a finger is already down, and holding the rectangle steady
    // for the duration also keeps a drag from shifting under itself.
    if phase == .idle { activeBounds = target.bounds() }
    let b = activeBounds
    guard !b.isEmpty, !b.isNull else { return }

    // ── Two or more fingers: scroll directly ─────────────────────────────────
    // Panels stuck in mouse emulation never report more than one contact, but
    // this branch costs nothing and is correct for hardware that does.
    if downs.count >= 2 {
        if phase == .dragging || phase == .pending { post(.leftMouseUp, lastPt) }
        let cx = downs.map { $0.fraction.x }.reduce(0, +) / Double(downs.count)
        let cy = downs.map { $0.fraction.y }.reduce(0, +) / Double(downs.count)
        let p = CGPoint(x: b.minX + cx * b.width, y: b.minY + cy * b.height)
        if phase == .scrolling { postScroll(p.x - scrollAnchor.x, p.y - scrollAnchor.y) }
        phase = .scrolling
        scrollAnchor = p
        lastPt = p
        return
    }

    // ── One finger ───────────────────────────────────────────────────────────
    guard let c = downs.first else { return }
    let f = c.fraction
    let p = CGPoint(x: b.minX + f.x * b.width, y: b.minY + f.y * b.height)

    switch phase {
    case .idle:
        // Press the button on touch-down. Deferring it to lift-off produced a
        // zero-duration click that applications silently ignored.
        phase = .pending
        touchStart = p
        touchStartAt = nowTS()
        lastPt = p
        updateClickState(p)
        post(.leftMouseDown, p)
        if optVerbose { log("down  \(Int(p.x)),\(Int(p.y))  click=\(clickState)") }

    case .pending:
        // The button is already down, so the event is the same either way; passing
        // MOVE_SLOP only decides that this is a drag and not a candidate for the
        // hold-to-scroll timer.
        lastPt = p
        if hypot(p.x - touchStart.x, p.y - touchStart.y) > MOVE_SLOP {
            phase = .dragging
            if optVerbose { log("drag  \(Int(p.x)),\(Int(p.y))") }
        }
        post(.leftMouseDragged, p)

    case .dragging:
        lastPt = p
        post(.leftMouseDragged, p)

    case .scrolling:
        lastPt = p
        postScroll(p.x - scrollAnchor.x, p.y - scrollAnchor.y)
        scrollAnchor = p
    }
}

// ── HID ──────────────────────────────────────────────────────────────────────
let manager = IOHIDManagerCreate(kCFAllocatorDefault, IOOptionBits(kIOHIDOptionsTypeNone))

// Match ALL collections on the device. A panel in mouse-emulation mode delivers
// on the Mouse collection, not the digitizer one.
IOHIDManagerSetDeviceMatching(manager, [
    kIOHIDVendorIDKey: deviceID.vendor,
    kIOHIDProductIDKey: deviceID.product,
] as CFDictionary)

// Windows Digitizer "Device Configuration": report ID 33 = { Device Mode, Device Index }.
// Mode 2 requests multitouch. Many cheap controllers acknowledge the write and
// then ignore it — use --probe-modes to find out whether yours stores anything.
func readDeviceMode(_ device: IOHIDDevice) -> String {
    var back = [UInt8](repeating: 0, count: 8)
    var len = back.count
    let g = IOHIDDeviceGetReport(device, kIOHIDReportTypeFeature, 33, &back, &len)
    guard g == kIOReturnSuccess else { return "read failed \(hexRC(g))" }
    return back.prefix(max(len, 1)).map { String($0) }.joined(separator: ",")
}

@discardableResult
func setDeviceMode(_ device: IOHIDDevice, _ mode: UInt8) -> IOReturn {
    var withoutID: [UInt8] = [mode, 0x00]
    var r = IOHIDDeviceSetReport(device, kIOHIDReportTypeFeature, 33, &withoutID, withoutID.count)
    if r != kIOReturnSuccess {
        var withID: [UInt8] = [33, mode, 0x00]
        r = IOHIDDeviceSetReport(device, kIOHIDReportTypeFeature, 33, &withID, withID.count)
    }
    return r
}

func probeModes(_ device: IOHIDDevice) {
    log("  Device Mode before: \(readDeviceMode(device))")
    for mode in [UInt8(0), 1, 2, 3] {
        let r = setDeviceMode(device, mode)
        log("  wrote mode \(mode): \(hexRC(r)) → reads back: \(readDeviceMode(device))")
    }
    setDeviceMode(device, 2)
    log("  restored to mode 2")
}

let valueCallback: IOHIDValueCallback = { _, _, _, value in
    let el = IOHIDValueGetElement(value)
    let page = Int(IOHIDElementGetUsagePage(el))
    let usage = Int(IOHIDElementGetUsage(el))
    let v = Int(IOHIDValueGetIntegerValue(value))

    if optDebug {
        let pc = IOHIDElementGetParent(el).map { String(IOHIDElementGetCookie($0)) } ?? "nil"
        log(String(format: "  val page=0x%02X usage=0x%02X val=%d parent=%@", page, usage, v, pc))
    }

    // Group by parent collection: one finger, or the mouse collection.
    guard let parent = IOHIDElementGetParent(el) else { return }
    let key = IOHIDElementGetCookie(parent)
    var c = contacts[key] ?? Contact()

    switch (page, usage) {
    // Contact down: TipSwitch (digitizer) or button 1 (mouse emulation).
    case (kUsagePageDigitizer, kUsageTipSwitch), (kUsagePageButton, 0x01):
        c.down = (v != 0)
        if page == kUsagePageDigitizer { c.fromDigitizer = true }
        contacts[key] = c
        emit()

    case (kUsagePageGD, kUsageX):
        if IOHIDElementIsRelative(el) { return }   // a real relative mouse, not our panel
        c.x = v
        c.xMin = Int(IOHIDElementGetLogicalMin(el))
        c.xMax = Int(IOHIDElementGetLogicalMax(el))
        contacts[key] = c
        if c.down { emit() }

    case (kUsagePageGD, kUsageY):
        if IOHIDElementIsRelative(el) { return }
        c.y = v
        c.yMin = Int(IOHIDElementGetLogicalMin(el))
        c.yMax = Int(IOHIDElementGetLogicalMax(el))
        contacts[key] = c
        if c.down { emit() }

    default:
        return
    }
}

IOHIDManagerRegisterInputValueCallback(manager, valueCallback, nil)

var rawBufs: [UnsafeMutablePointer<UInt8>] = []

IOHIDManagerRegisterDeviceMatchingCallback(manager, { _, _, _, device in
    let page = deviceProp(device, kIOHIDPrimaryUsagePageKey)
    let usage = deviceProp(device, kIOHIDPrimaryUsageKey)
    let name: String
    switch (page, usage) {
    case (0x01, 0x02): name = "Mouse"
    case (0x0D, 0x04): name = "TouchScreen digitizer"
    default:           name = "vendor/other"
    }
    log(String(format: "collection: %@ (page=0x%02X usage=0x%02X)", name, page, usage))

    if page == kUsagePageDigitizer {
        if optProbeModes {
            probeModes(device)
        } else if optMultitouch {
            let r = setDeviceMode(device, 2)
            log(r == kIOReturnSuccess
                ? "  multitouch requested (Device Mode = 2), stored value: \(readDeviceMode(device))"
                : "  could not set Device Mode (\(hexRC(r)))")
        }
    }

    if optDebug {
        let buf = UnsafeMutablePointer<UInt8>.allocate(capacity: 1024)
        rawBufs.append(buf)
        IOHIDDeviceRegisterInputReportCallback(device, buf, 1024, { _, _, _, _, reportID, report, length in
            var hex = ""
            for i in 0..<min(Int(length), 24) { hex += String(format: "%02X ", report[i]) }
            log("  raw id=\(reportID) len=\(length): \(hex)")
        }, nil)
    }
}, nil)

IOHIDManagerRegisterDeviceRemovalCallback(manager, { _, _, _, _ in
    log("touch panel disconnected")
    if phase == .dragging || phase == .pending { post(.leftMouseUp, lastPt) }
    contacts.removeAll()
    phase = .idle
}, nil)

IOHIDManagerScheduleWithRunLoop(manager, CFRunLoopGetCurrent(), CFRunLoopMode.defaultMode.rawValue)

let rc = IOHIDManagerOpen(manager, IOOptionBits(optSeize ? kIOHIDOptionsTypeSeizeDevice
                                                         : kIOHIDOptionsTypeNone))
if rc != kIOReturnSuccess {
    if UInt32(bitPattern: rc) == 0xE00002C5 {
        die("""
            device is already held exclusively by another process (\(hexRC(rc))).
            An earlier touchmap is probably still running:
                pkill -x touchmap
            """)
    }
    if optSeize {
        // Falling back to shared mode here was a mistake. Without exclusive
        // control macOS keeps mapping the panel its own wrong way *while* this
        // process posts corrected events, so every touch clicks twice, in two
        // different places. That is worse than not running, and it looks like the
        // tool is broken rather than unpermitted.
        //
        // Exiting is also the better failure: launchd restarts the agent, so the
        // moment Input Monitoring is granted it simply starts working, with no
        // kickstart needed.
        die("""
            could not take exclusive control of the panel (\(hexRC(rc))).

            This is almost always a missing Input Monitoring grant. Add the binary
            and the agent will pick it up by itself:

                open "x-apple.systempreferences:com.apple.preference.security?Privacy_ListenEvent"

            then add \(INSTALL_PATH), and enable the switch.

            Running without exclusive control is deliberately not offered: macOS
            would keep mapping the panel to the wrong display while this process
            posts corrected events, so every touch would click twice, in two
            places. Pass --no-seize if you want that anyway, for diagnostics.
            """)
    } else {
        die("could not open the HID device (\(hexRC(rc))).")
    }
} else if optSeize {
    log("exclusive control of the touch panel — macOS's own mapping is disabled")
}

// Releasing the button on the way out is not optional. The documented upgrade
// path ends in `launchctl kickstart -k`, which sends SIGTERM — and if a finger
// happens to be on the panel at that moment, leftMouseDown has been posted and
// never matched. The left button then stays down system-wide, dragging everything
// the user touches, and only a physical click clears it.
//
// A C signal handler may not call CGEvent. A dispatch signal source delivers on
// the main queue instead, which the run loop drains, so the shutdown runs as
// ordinary code.
func shutdown() -> Never {
    if phase == .pending || phase == .dragging { post(.leftMouseUp, lastPt) }
    IOHIDManagerClose(manager, 0)
    exit(0)
}

var signalSources: [DispatchSourceSignal] = []
for sig in [SIGINT, SIGTERM] {
    signal(sig, SIG_IGN)   // the dispatch source handles it instead
    let src = DispatchSource.makeSignalSource(signal: sig, queue: .main)
    src.setEventHandler { shutdown() }
    src.resume()
    signalSources.append(src)
}

let holdTimer = CFRunLoopTimerCreateWithHandler(
    kCFAllocatorDefault, CFAbsoluteTimeGetCurrent() + 0.05, 0.05, 0, 0) { _ in checkHold() }
CFRunLoopAddTimer(CFRunLoopGetCurrent(), holdTimer, .defaultMode)

log("touchmap running. Ctrl-C to stop.")
CFRunLoopRun()
