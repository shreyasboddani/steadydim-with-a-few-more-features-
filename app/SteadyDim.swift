// SteadyDim.swift  (v14)
//
// Keeps the built-in PROLED panel at maximum hardware brightness, the one setting measured as
// free of pulsing (Notebookcheck: 240 Hz / 56% modulation below 100%, nothing at 100%), and
// dims the picture instead, so the panel never leaves its steady state. See research/VALIDATION.md.
//
// Dimming is done with a black, click-through overlay over every screen: the hardware stays at
// maximum and the overlay darkens what you see. This is the one everyday dimming method as of
// v10. The gamma transfer table is kept only for the flicker test (side B and calibration),
// where a colour-pipeline dim is needed for the A/B comparison; both keep the hardware at
// maximum, so the PWM result is the same either way.
//
// EDR CHECK in the flicker test shows an EDR (Metal) patch driven to the panel's peak next to
// ordinary SDR white, hardware at maximum and no software dimming, to confirm SDR white at 100%
// is already in the steady band. Read only: it renders bright pixels, it writes no driver.
//
// A Help panel (the "?" in the top bar) explains the PWM problem and the fix to the user.
//
// v11 reworks the panel UI: brightness is set with a circular dial (the nits read in its centre),
// the ACTIVE badge turns green while running, and the flicker-test button is removed from the
// panel. The test code stays in the source but is no longer opened from the UI.
//
// v12 adds Mesh Dimming, an optional mode for the built-in panel: instead of darkening every
// pixel, a share of the pixels is switched fully off in a fine pattern and the rest stay driven
// hard. See MeshOverlay below. Off by default, with its own "?" in the panel.
//
// Build with build.sh (same folder). It compiles this file, wraps it in
// SteadyDim.app with an icon, signs it locally and installs it in /Applications.
//
// v13-v14 (fork): the built-in panel is dimmed through the colour table so the pointer dims too,
// with extra-dim levels below the stock minimum; brightness keys are remapped with hidutil and
// caught as hot keys (no Accessibility permission, no indicator) and show the system brightness
// pop-up; the lid's Apple logo follows SteadyDim's level or a manual one; brightness-change
// callbacks re-pin the panel at once and the timer stops while asleep or locked; dithering and
// auto-brightness are turned off only while SteadyDim dims.
//
// Nothing here modifies firmware or kernel drivers. Quit, Pause and screen lock hand everything
// back to stock (hardware level, keys, logo, dithering, auto-brightness).

import AppKit
import Carbon
import SwiftUI
import Combine
import CoreGraphics
import ApplicationServices
import ServiceManagement
import IOKit
import Metal
import QuartzCore

// MARK: - Hardware brightness

typealias DSGetFn = @convention(c) (CGDirectDisplayID, UnsafeMutablePointer<Float>) -> Int32
typealias DSSetFn = @convention(c) (CGDirectDisplayID, Float) -> Int32
typealias CDSetFn = @convention(c) (CGDirectDisplayID, Double) -> Void

func symbol(_ library: String, _ name: String) -> UnsafeMutableRawPointer? {
    guard let h = dlopen(library, RTLD_NOW) else { return nil }
    return dlsym(h, name)
}

let dsLib = "/System/Library/PrivateFrameworks/DisplayServices.framework/DisplayServices"
let cdLib = "/System/Library/Frameworks/CoreDisplay.framework/CoreDisplay"
let dsGetPtr = symbol(dsLib, "DisplayServicesGetBrightness")
let dsSetPtr = symbol(dsLib, "DisplayServicesSetBrightness")
let cdSetPtr = symbol(cdLib, "CoreDisplay_Display_SetUserBrightness")

func hardwareBrightness(_ display: CGDirectDisplayID) -> Float? {
    guard let p = dsGetPtr else { return nil }
    let fn = unsafeBitCast(p, to: DSGetFn.self)
    var value: Float = 0
    return fn(display, &value) == 0 ? value : nil
}

func setHardwareBrightness(_ display: CGDirectDisplayID, _ value: Float) {
    if let p = dsSetPtr {
        let fn = unsafeBitCast(p, to: DSSetFn.self)
        if fn(display, value) == 0 { return }
    }
    if let p = cdSetPtr {
        let fn = unsafeBitCast(p, to: CDSetFn.self)
        fn(display, Double(value))
    }
}

// Event-driven re-pin: DisplayServices calls back whenever anything (Control Center, a stray key,
// auto-brightness, another app) moves the hardware level, so the app does not have to poll fast
// to catch it. Verified on macOS 27.3 / M5 Pro: the callback runs on a background thread and
// carries the new level in userInfo["value"]. Falls back to polling if the symbol is missing.
typealias DSRegisterFn = @convention(c) (CGDirectDisplayID, UnsafeRawPointer?, CFNotificationCallback) -> Int32
let dsRegisterPtr = symbol(dsLib, "DisplayServicesRegisterForBrightnessChangeNotifications")

@discardableResult
func registerBrightnessChanges(_ display: CGDirectDisplayID) -> Bool {
    guard let p = dsRegisterPtr, display != 0 else { return false }
    let fn = unsafeBitCast(p, to: DSRegisterFn.self)
    return fn(display, nil) { _, _, _, _, info in
        var value: Double? = nil
        if let dict = info as NSDictionary?, let v = dict["value"] {
            value = (v as? NSNumber)?.doubleValue ?? Double("\(v)")
        }
        DispatchQueue.main.async { Dimmer.shared.hardwareChanged(to: value) }
    } == 0
}

// Stock auto-brightness keeps pulling the hardware level down, which brings the PWM back and
// fights the pin. These read and switch the same setting as System Settings > Displays >
// "Automatically adjust brightness", through the CoreBrightness client the system uses.
let cbLoaded: Bool = dlopen("/System/Library/PrivateFrameworks/CoreBrightness.framework/CoreBrightness", RTLD_NOW) != nil

/// One shared client: a fresh one per call can drop a request that is still in flight.
let gBrightnessClient: NSObject? = {
    guard cbLoaded, let cls = NSClassFromString("BrightnessSystemClient") as? NSObject.Type else { return nil }
    return cls.init()
}()

func brightnessClient() -> NSObject? { return gBrightnessClient }

func autoBrightnessEnabled() -> Bool? {
    guard let c = brightnessClient(), c.responds(to: NSSelectorFromString("copyPropertyForKey:")),
          let v = c.perform(NSSelectorFromString("copyPropertyForKey:"), with: "CBAutoBrightnessEnabled")?
            .takeRetainedValue() as? NSNumber else { return nil }
    return v.boolValue
}

@discardableResult
func setAutoBrightness(_ on: Bool) -> Bool {
    guard let c = brightnessClient(), c.responds(to: NSSelectorFromString("setProperty:forKey:")) else { return false }
    _ = c.perform(NSSelectorFromString("setProperty:forKey:"), with: NSNumber(value: on), with: "CBAutoBrightnessEnabled")
    return autoBrightnessEnabled() == on
}

// MARK: - Apple logo on the lid
//
// The PROLED MacBook Pro lights the Apple logo on the lid with an LED strip (IORegistry node
// bklb-backlight, PWM at ~25 kHz, too fast to flicker). CoreBrightness sets its level from the
// panel's hardware brightness through LEPWMBrightnessNitsMapping (display nits -> logo nits),
// clamped by ambient-light tables. SteadyDim pins the panel at maximum, so stock would leave the
// logo at its brightest. Instead SteadyDim rewrites the mapping to a flat line at the level the
// logo should have: what stock gives at SteadyDim's own level, or a level chosen by hand. The
// tables are readable and writable through BrightnessSystemClient; corebrightnessd picks up a
// change at its next light-sensor sample (about a second). The stock tables are saved and put
// back whenever SteadyDim hands over (pause, lock, quit).
enum LidLogo {
    static let mapKey = "LEPWMBrightnessNitsMapping"
    static let modeKey = "LEBacklightMode"         // 0 = logo off, 2 = on (stock); remembered across restarts
    static let minNits = 12.5                      // the logo's lowest lit level in Apple's tables
    static let maxNits = 1000.0                    // and its highest
    static var stock: [[Double]]?
    static var stockMode = 2
    static var written = ""                        // the mapping SteadyDim last wrote
    static var modeWritten: Int?
    static var available: Bool { return stock != nil }

    static func read(_ key: String) -> Any? {
        guard let c = brightnessClient(), c.responds(to: NSSelectorFromString("copyPropertyForKey:")) else { return nil }
        return c.perform(NSSelectorFromString("copyPropertyForKey:"), with: key)?.takeRetainedValue()
    }

    static func set(_ value: Any, _ key: String) {
        guard let c = brightnessClient(), c.responds(to: NSSelectorFromString("setProperty:forKey:")) else { return }
        _ = c.perform(NSSelectorFromString("setProperty:forKey:"), with: value, with: key)
    }

    static func readMapping() -> [[Double]]? {
        guard let raw = read(mapKey) as? [Any] else { return nil }
        var points: [[Double]] = []
        for item in raw {
            guard let pair = item as? [Any], pair.count == 2 else { return nil }
            points.append(pair.map { v -> Double in
                if let n = v as? NSNumber { return n.doubleValue }
                return Double("\(v)") ?? 0
            })
        }
        return points.isEmpty ? nil : points
    }

    static var pending: [[Double]]?
    static var lastWrite = Date.distantPast

    /// Writes are coalesced to at most ~12 a second: corebrightnessd saves the table on every write.
    static func writeMapping(_ points: [[Double]]) {
        let tag = points.map { "\($0[0]),\($0[1])" }.joined(separator: ";")
        if written == tag { pending = nil; return }
        let wait = 0.08 - Date().timeIntervalSince(lastWrite)
        if wait > 0 {
            let first = pending == nil
            pending = points
            if first { DispatchQueue.main.asyncAfter(deadline: .now() + wait) { flushPending() } }
            return
        }
        pending = nil
        set(points.map { [NSNumber(value: $0[0]), NSNumber(value: $0[1])] } as NSArray, mapKey)
        written = tag
        lastWrite = Date()
        nudge()
    }

    static func flushPending() {
        guard let p = pending else { return }
        pending = nil
        lastWrite = .distantPast
        writeMapping(p)
    }

    /// corebrightnessd only re-evaluates the logo when the panel level is set or the light reading
    /// changes, and the panel level is pinned, so a new table could wait many seconds in a steady
    /// room. Setting the panel to the level it already has (no visible change) makes it re-evaluate
    /// at once: the new level is taken in ~30 ms and faded in over ~0.4 s, as stock does.
    static func nudge() {
        guard gDisplay != 0, let hw = hardwareBrightness(gDisplay) else { return }
        setHardwareBrightness(gDisplay, hw)
    }

    static func writeMode(_ mode: Int) {
        if modeWritten == mode { return }
        set(NSNumber(value: mode), modeKey)
        modeWritten = mode
        UserDefaults.standard.set(mode != stockMode, forKey: "logoModeChanged")
    }

    /// Remember Apple's table and mode. If an earlier run did not get to put them back, use the saved copy.
    static func captureStock() {
        let d = UserDefaults.standard
        if let now = readMapping(), !(now.count == 2 && now[0][1] == now[1][1]) {
            stock = now
            d.set(now, forKey: "logoStock")
        } else if let saved = d.array(forKey: "logoStock") as? [[Double]], !saved.isEmpty {
            stock = saved
        }
        let mode = (read(modeKey) as? NSNumber)?.intValue
        if d.bool(forKey: "logoModeChanged") {
            stockMode = d.object(forKey: "logoStockMode") != nil ? d.integer(forKey: "logoStockMode") : 2
        } else if let m = mode {
            stockMode = m
            d.set(m, forKey: "logoStockMode")
        }
        if stockMode == 0 { stockMode = 2 }        // never treat "off" as the level to hand back
        logLine("logo: \(available ? "found the lid logo controls (mode \(mode.map { String($0) } ?? "?"))" : "no lid logo controls on this Mac")")
    }

    static func interpolate(_ points: [[Double]], _ x: Double) -> Double {
        guard let first = points.first else { return 0 }
        if x <= first[0] { return first[1] }
        for i in 1..<points.count where x <= points[i][0] {
            let a = points[i - 1], b = points[i]
            let t = b[0] > a[0] ? (x - a[0]) / (b[0] - a[0]) : 1
            return a[1] + (b[1] - a[1]) * t
        }
        return points[points.count - 1][1]
    }

    static func flat(_ nits: Double) -> [[Double]] {
        let v = (nits * 10).rounded() / 10
        return [[0, v], [1e9, v]]
    }

    /// Follow the screen: the logo level stock macOS gives at `screenNits`.
    static func follow(screenNits: Double) {
        guard let map = stock else { return }
        writeMode(stockMode)
        writeMapping(flat(interpolate(map, screenNits)))
    }

    /// Manual: `level` 0...1, 0 = off, then Apple's lowest to highest level on a perceptual scale.
    /// macOS still applies its room-light limits on top (in a dark room roughly 12 to 220 nits).
    static func manual(_ level: Double) {
        guard available else { return }
        if level <= 0.001 { writeMode(0); return }
        writeMode(stockMode)
        writeMapping(flat(minNits * pow(maxNits / minNits, min(1, level))))
    }

    /// Put Apple's table and mode back.
    static func restore() {
        guard let map = stock, !written.isEmpty || modeWritten != nil else { return }
        writeMode(stockMode)
        pending = nil
        lastWrite = .distantPast            // quitting: write now, not later
        writeMapping(map)
        written = ""
        modeWritten = nil
        logLine("logo: handed back to stock")
    }
}

func builtinDisplay() -> CGDirectDisplayID? {
    var count: UInt32 = 0
    var ids = [CGDirectDisplayID](repeating: 0, count: 16)
    if CGGetActiveDisplayList(16, &ids, &count) != .success { return nil }
    for i in 0..<Int(count) where CGDisplayIsBuiltin(ids[i]) != 0 { return ids[i] }
    return nil
}

func regProp(_ entry: io_registry_entry_t, _ key: String) -> Any? {
    guard let u = IORegistryEntryCreateCFProperty(entry, key as CFString, kCFAllocatorDefault, 0) else { return nil }
    return u.takeRetainedValue()
}

/// Read-only: the panel level in nits that the display driver reports for the built-in panel.
func panelNits() -> Double? {
    for cls in ["IOMobileFramebufferShim", "IOMobileFramebuffer", "AppleCLCD2"] {
        var it: io_iterator_t = 0
        if IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching(cls), &it) != KERN_SUCCESS { continue }
        var found: Double? = nil
        while true {
            let s = IOIteratorNext(it)
            if s == 0 { break }
            let name = (regProp(s, "IONameMatched") as? String) ?? ""
            if name.hasPrefix("disp0"), let n = regProp(s, "IOMFBBrightnessLevel") as? NSNumber {
                found = n.doubleValue / 65536.0
            }
            IOObjectRelease(s)
        }
        IOObjectRelease(it)
        if let f = found { return f }
    }
    return nil
}

/// Read-only: the built-in panel's native size in pixels, as the display driver reports it.
func panelPixelSize() -> (width: Int, height: Int)? {
    for cls in ["IOMobileFramebufferShim", "IOMobileFramebuffer", "AppleCLCD2"] {
        var it: io_iterator_t = 0
        if IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching(cls), &it) != KERN_SUCCESS { continue }
        var found: (width: Int, height: Int)? = nil
        while true {
            let s = IOIteratorNext(it)
            if s == 0 { break }
            let name = (regProp(s, "IONameMatched") as? String) ?? ""
            if name.hasPrefix("disp0"),
               let w = regProp(s, "DisplayWidth") as? NSNumber,
               let h = regProp(s, "DisplayHeight") as? NSNumber,
               w.intValue > 0, h.intValue > 0 {
                found = (w.intValue, h.intValue)
            }
            IOObjectRelease(s)
        }
        IOObjectRelease(it)
        if let f = found { return f }
    }
    return nil
}

/// Read-only: asks the system brightness service for its own step table and knee, so the
/// app follows whatever panel it runs on instead of numbers copied from one machine.
func readSystemBrightnessModel() -> (table: [Double], knee: Double?, autoBrightness: Bool?) {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/libexec/corebrightnessdiag")
    process.arguments = ["status-info"]
    let pipe = Pipe()
    process.standardOutput = pipe
    process.standardError = FileHandle.nullDevice
    do { try process.run() } catch { return ([], nil, nil) }
    let data = pipe.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    guard let text = String(data: data, encoding: .utf8), !text.isEmpty else { return ([], nil, nil) }

    var table: [Double] = []
    let whole = NSRange(text.startIndex..., in: text)
    if let re = try? NSRegularExpression(pattern: "<key>NitsToUserBrightnessTable</key>\\s*<array>(.*?)</array>",
                                         options: [.dotMatchesLineSeparators]),
       let m = re.firstMatch(in: text, options: [], range: whole),
       let r = Range(m.range(at: 1), in: text) {
        let body = String(text[r])
        if let num = try? NSRegularExpression(pattern: "<(?:real|integer)>([^<]+)<", options: []) {
            for hit in num.matches(in: body, options: [], range: NSRange(body.startIndex..., in: body)) {
                if let rr = Range(hit.range(at: 1), in: body),
                   let value = Double(body[rr].trimmingCharacters(in: .whitespacesAndNewlines)) {
                    table.append(value)
                }
            }
        }
    }
    var knee: Double? = nil
    if let re = try? NSRegularExpression(pattern: "<key>SnappingSDRLimit</key>\\s*<(?:real|integer)>([^<]+)<", options: []),
       let m = re.firstMatch(in: text, options: [], range: whole),
       let r = Range(m.range(at: 1), in: text) {
        knee = Double(text[r].trimmingCharacters(in: .whitespacesAndNewlines))
    }
    var autoBrightness: Bool? = nil
    if let re = try? NSRegularExpression(pattern: "<key>CBAutoBrightnessEnabled</key>\\s*<(true|false)/>", options: []),
       let m = re.firstMatch(in: text, options: [], range: whole),
       let r = Range(m.range(at: 1), in: text) {
        autoBrightness = (text[r] == "true")
    }
    return (table, knee, autoBrightness)
}

// MARK: - Screen lookup

func builtinScreen(_ id: CGDirectDisplayID) -> NSScreen? {
    for screen in NSScreen.screens {
        if let n = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber, n.uint32Value == id {
            return screen
        }
    }
    return NSScreen.main
}

// MARK: - Temporal dithering (optional, experimental)
//
// macOS applies temporal dithering on the display pipeline: pixels alternate quickly between two
// shades to fake colours between the panel's native levels. Some flicker-sensitive people find
// turning it off reduces eye strain. This sets the IOMobileFramebuffer runtime property
// "enableDither" on the built-in display, the same approach the open-source Stillcolor app uses
// (github.com/aiaf/Stillcolor). It is a rendering setting: it does not change how the panel emits
// light or how hard it is driven. macOS resets it to on at every reboot, so the app reapplies it.
// No special privileges are needed to set this property.
enum Dither {
    /// Writes enableDither on the built-in framebuffer services. Returns whether a service took the
    /// write. IOMobileFramebufferAP is the shared ancestor of the built-in framebuffer objects, so
    /// one match covers them. This writes every framebuffer node, built-in and external alike.
    @discardableResult
    static func setEnabled(_ enabled: Bool) -> (ok: Bool, detail: String) {
        var iterator = io_iterator_t()
        guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("IOMobileFramebufferAP"), &iterator) == KERN_SUCCESS else {
            return (false, "no IOMobileFramebufferAP service found")
        }
        defer { IOObjectRelease(iterator) }
        let value: CFBoolean = enabled ? kCFBooleanTrue : kCFBooleanFalse
        var wrote = 0
        var seen = 0
        var service = IOIteratorNext(iterator)
        while service != IO_OBJECT_NULL {
            seen += 1
            if IORegistryEntrySetCFProperty(service, "enableDither" as CFString, value) == KERN_SUCCESS { wrote += 1 }
            IOObjectRelease(service)
            service = IOIteratorNext(iterator)
        }
        return (wrote > 0, "framebuffer nodes written: \(wrote) of \(seen) seen")
    }

    /// True if any framebuffer node has dithering on (or reports nothing). Reading is free;
    /// writing makes macOS announce a display change, so SteadyDim only writes when this says so.
    static func anyEnabled() -> Bool {
        var iterator = io_iterator_t()
        guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("IOMobileFramebufferAP"), &iterator) == KERN_SUCCESS else {
            return true
        }
        defer { IOObjectRelease(iterator) }
        var any = false
        var service = IOIteratorNext(iterator)
        while service != IO_OBJECT_NULL {
            if let v = IORegistryEntryCreateCFProperty(service, "enableDither" as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() as? Bool, v {
                any = true
            }
            IOObjectRelease(service)
            service = IOIteratorNext(iterator)
        }
        return any
    }
}

// MARK: - Debug log (temporary, while this is being tuned)

let logURL = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/SteadyDim/steadydim.log")
let logStart = Date()
var logCount = 0

func logLine(_ text: String) {
    logCount += 1
    if logCount > 600 { return }
    let line = String(format: "%8.1f  %@\n", Date().timeIntervalSince(logStart), text)
    guard let data = line.data(using: .utf8) else { return }
    if logCount > 1, let handle = try? FileHandle(forWritingTo: logURL) {
        handle.seekToEndOfFile()
        handle.write(data)
        handle.closeFile()
    } else {
        try? FileManager.default.createDirectory(at: logURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: logURL)      // first line of a run starts a fresh file
    }
}

/// The NSScreen that is exactly this display, with no fallback to another screen.
func exactScreen(_ id: CGDirectDisplayID) -> NSScreen? {
    for screen in NSScreen.screens {
        if let n = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber, n.uint32Value == id {
            return screen
        }
    }
    return nil
}

// MARK: - Measured display response

/// How the colour table turns into light on this panel, measured with tools/calibrate_clip.py.
/// Each pair is (share of maximum white, table value that produces it with the panel at maximum).
/// Empty means "not measured": the app then falls back to the sRGB curve, which the first real
/// recording showed to be far too bright at the low steps. A file at
/// ~/Library/Application Support/SteadyDim/calibration.json with the same pairs takes precedence.
let builtInCalibration: [(fraction: Double, scale: Double)] = []

// MARK: - Globals for the signal handlers and the key tap

var gDisplay: CGDirectDisplayID = 0
var gRestoreHardware: Float = 0.5
var gEngaged = false            // true while the app has the panel at maximum or a test is open
var gTap: CFMachPort? = nil

// MARK: - Dark overlay dimming

/// An alternative to the gamma table: a black, click-through window over every screen whose
/// opacity dims the picture while the hardware stays pinned at maximum. Nothing in the colour
/// pipeline is touched, so there is no banding from the transfer table; the trade-off is that
/// screenshots and screen recordings capture the overlay. One window per screen, rebuilt when
/// the screen layout changes. The opacity is capped below full black so the display is never
/// driven dark (the brightness keys and the menu stay reachable).
final class DimOverlay {
    private var windows: [NSWindow] = []
    private let cap: CGFloat = 0.995

    private func makeWindow(_ screen: NSScreen) -> NSWindow {
        let w = NSWindow(contentRect: screen.frame, styleMask: .borderless, backing: .buffered, defer: false)
        w.isReleasedWhenClosed = false
        w.backgroundColor = .black
        w.isOpaque = false
        w.hasShadow = false
        w.ignoresMouseEvents = true                 // clicks pass straight through to the windows below
        w.level = .screenSaver                       // above the menu bar and ordinary windows
        w.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle, .fullScreenAuxiliary]
        w.sharingType = .none                        // keep it out of captures where the OS allows
        w.animationBehavior = .none
        w.hidesOnDeactivate = false
        w.alphaValue = 0.0
        return w
    }

    private func ensureWindows() {
        let screens = NSScreen.screens
        if windows.count != screens.count {
            for w in windows { w.orderOut(nil) }
            windows = screens.map { makeWindow($0) }
        }
    }

    /// Drop every window; the next set() rebuilds them. Call when the screen layout changes.
    func rebuild() {
        for w in windows { w.orderOut(nil) }
        windows = []
    }

    /// Show the overlay at `opacity` (capped), or hide it when `shown` is false or opacity is ~0.
    /// `builtinOpacity`, when given, replaces `opacity` on the built-in screen only. Mesh dimming
    /// uses it: the mesh does most of the dimming there, so this layer only adds what is left.
    func set(opacity: CGFloat, shown: Bool, builtinOpacity: CGFloat? = nil) {
        ensureWindows()
        let op = max(0.0, min(cap, opacity))
        let screens = NSScreen.screens
        for (i, w) in windows.enumerated() {
            var target = op
            if i < screens.count {
                let f = screens[i].frame
                if w.frame != f { w.setFrame(f, display: false) }
                if let b = builtinOpacity, gDisplay != 0,
                   let n = screens[i].deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber,
                   n.uint32Value == gDisplay {
                    target = max(0.0, min(cap, b))
                }
            }
            if shown && target > 0.001 {
                if abs(w.alphaValue - target) > 0.001 { w.alphaValue = target }
                if !w.isVisible { w.orderFrontRegardless() }
            } else if w.isVisible {
                w.orderOut(nil)
            }
        }
    }
}

let gDimOverlay = DimOverlay()

// MARK: - Mesh dimming

/// Mesh dimming: instead of darkening every pixel, switch a share of the built-in panel's pixels
/// fully off in a fine pattern and leave the rest untouched, so the pixels that stay lit keep
/// being driven hard. A click-through window on the built-in screen holds a mask drawn one to one
/// on the panel's physical pixels: opaque black where a pixel is off, clear where it is lit. The
/// ordinary overlay still runs for whatever dimming is left between two mesh steps. The pattern
/// moves by one pixel every minute so every pixel takes its turn. Nothing is written to a driver.
/// Whether this lowers the flicker that reaches the eye is not measured yet; it is an experiment.
final class MeshOverlay {
    /// Share of the pixels left lit at each mesh step, densest first.
    static let densities: [Double] = [0.75, 0.5, 0.25, 0.125]
    static let rotateEvery: TimeInterval = 60.0

    private var window: NSWindow?
    private var layer = CALayer()
    private var shownKey = ""
    private var phase = 0
    private var lastRotation = Date()
    private(set) var visible = false

    /// The mesh step for a wanted share of maximum white: the sparsest mesh that still lets that
    /// much light through, so the lit pixels are dimmed as little as possible. Nil above the
    /// densest step, where no mesh is needed.
    static func step(for fraction: Double) -> Int? {
        for i in stride(from: densities.count - 1, through: 0, by: -1) where densities[i] >= fraction - 1e-9 {
            return i
        }
        return nil
    }

    static func isLit(_ step: Int, _ x: Int, _ y: Int, _ phase: Int) -> Bool {
        switch step {
        case 0:  return !(x % 2 == phase % 2 && y % 2 == (phase / 2) % 2)                          // 3 of 4
        case 1:  return (x + y + phase) % 2 == 0                                                    // 1 of 2
        case 2:  return x % 2 == phase % 2 && y % 2 == (phase / 2) % 2                              // 1 of 4
        default: return y % 2 == (phase / 4) % 2 && (x + 2 * ((y / 2) % 2)) % 4 == phase % 4        // 1 of 8
        }
    }

    /// Clear where a pixel stays lit, opaque black where it is switched off.
    private func makeMask(step: Int, phase: Int, width: Int, height: Int) -> CGImage? {
        let bytesPerRow = width * 4
        var data = [UInt8](repeating: 0, count: bytesPerRow * height)
        // Every pattern repeats every 4 rows, so compute 4 rows and copy them down the mask:
        // ~6 million pixel tests become ~12 thousand plus fast memory copies (this runs once a minute).
        let period = 4
        data.withUnsafeMutableBufferPointer { buf in
            guard let base = buf.baseAddress else { return }
            for y in 0..<min(period, height) {
                let row = y * bytesPerRow
                for x in 0..<width where !MeshOverlay.isLit(step, x, y, phase) {
                    buf[row + x * 4 + 3] = 255
                }
            }
            if height > period {
                for y in period..<height {
                    memcpy(base + y * bytesPerRow, base + (y % period) * bytesPerRow, bytesPerRow)
                }
            }
        }
        guard let provider = CGDataProvider(data: Data(data) as CFData) else { return nil }
        return CGImage(width: width, height: height,
                       bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: bytesPerRow,
                       space: CGColorSpaceCreateDeviceRGB(),
                       bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                       provider: provider, decode: nil,
                       shouldInterpolate: false, intent: .defaultIntent)
    }

    /// Shows the mesh for this step on `screen`. The window and the mask are only rebuilt when the
    /// step, the pattern position or the screen size changed, so calling this often is cheap.
    func set(step: Int, screen: NSScreen) {
        let scale = screen.backingScaleFactor
        let pw = Int((screen.frame.width * scale).rounded())
        let ph = Int((screen.frame.height * scale).rounded())
        if window == nil {
            let w = NSWindow(contentRect: screen.frame, styleMask: .borderless, backing: .buffered, defer: false)
            w.isReleasedWhenClosed = false
            w.isOpaque = false
            w.backgroundColor = .clear
            w.hasShadow = false
            w.ignoresMouseEvents = true
            w.level = .screenSaver
            w.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle, .fullScreenAuxiliary]
            w.sharingType = .none
            w.animationBehavior = .none
            w.hidesOnDeactivate = false
            layer = CALayer()
            layer.contentsGravity = .resize
            layer.magnificationFilter = .nearest
            layer.minificationFilter = .nearest
            let view = NSView(frame: NSRect(origin: .zero, size: screen.frame.size))
            view.layer = layer
            view.wantsLayer = true
            w.contentView = view
            window = w
            shownKey = ""
        }
        guard let w = window else { return }
        if w.frame != screen.frame { w.setFrame(screen.frame, display: false) }
        let key = "\(step)/\(phase)/\(pw)x\(ph)"
        if key != shownKey {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            layer.contentsScale = scale
            layer.frame = NSRect(origin: .zero, size: screen.frame.size)
            layer.contents = makeMask(step: step, phase: phase, width: pw, height: ph)
            CATransaction.commit()
            shownKey = key
        }
        if !w.isVisible { w.orderFrontRegardless() }
        visible = true
    }

    func hide() {
        if let w = window, w.isVisible { w.orderOut(nil) }
        visible = false
    }

    /// Drop the window; the next set() rebuilds it. Call when the screen layout changes.
    func rebuild() {
        window?.orderOut(nil)
        window = nil
        shownKey = ""
        visible = false
    }

    /// Moves the pattern on by one pixel once it has sat still long enough. The next set() redraws it.
    func rotateIfDue() {
        guard visible, Date().timeIntervalSince(lastRotation) >= MeshOverlay.rotateEvery else { return }
        phase = (phase + 1) % 8
        lastRotation = Date()
    }
}

let gMeshOverlay = MeshOverlay()

/// Hands the display back to stock. gRestoreHardware is kept equal to the stock slider position
/// that gives the same white level, so the picture does not jump. The hardware is lowered
/// first and the software dimming released a moment later, which avoids a bright flash.
/// Does nothing while paused: stock is already in charge then, and its slider must not be moved.
/// Stock settings SteadyDim changes only while it is in charge, and gives back whenever it hands
/// over (pause, lock, quit), so a paused SteadyDim leaves the Mac exactly as stock.
var gDitherOff = false          // temporal dithering currently turned off by SteadyDim
var gAutoTurnedOff = false      // auto-brightness currently turned off by SteadyDim

func handBackStockSettings() {
    if gDitherOff {
        _ = Dither.setEnabled(true)
        gDitherOff = false
        logLine("dither: back on (stock)")
    }
    if gAutoTurnedOff {
        _ = setAutoBrightness(true)
        gAutoTurnedOff = false
        logLine("auto-brightness: back on (stock)")
    }
}

func restoreEverything() {
    setKeyRemap(false)
    LidLogo.restore()
    handBackStockSettings()
    guard gEngaged else { return }
    gEngaged = false
    if gDisplay != 0 {
        setHardwareBrightness(gDisplay, gRestoreHardware)
        usleep(300_000)
    }
    CGDisplayRestoreColorSyncSettings()
    gDimOverlay.set(opacity: 0, shown: false)
    gMeshOverlay.hide()
}

// Runs on the main run loop. Returning nil swallows the key so macOS never moves the hardware level.
func tapCallback(proxy: CGEventTapProxy, type: CGEventType, event: CGEvent, refcon: UnsafeMutableRawPointer?) -> Unmanaged<CGEvent>? {
    if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
        if let tap = gTap { CGEvent.tapEnable(tap: tap, enable: true) }
        return Unmanaged.passUnretained(event)
    }
    let dimmer = Dimmer.shared
    // Control plus a brightness key is the stock shortcut for an external display: let it through.
    guard type.rawValue == 14, dimmer.active || dimmer.testOpen, dimmer.displayPresent,
          !event.flags.contains(.maskControl),
          let ns = NSEvent(cgEvent: event), ns.subtype.rawValue == 8 else {
        return Unmanaged.passUnretained(event)
    }
    let data = ns.data1
    let keyCode = (data & 0xFFFF0000) >> 16
    if keyCode != 2 && keyCode != 3 { return Unmanaged.passUnretained(event) }   // 2 = brightness up, 3 = down
    let isDown = ((data & 0x0000FF00) >> 8) == 0x0A
    if isDown {
        let fine = event.flags.contains(.maskShift) && event.flags.contains(.maskAlternate)
        let direction = keyCode == 2 ? 1.0 : -1.0
        logLine("key intercepted: \(keyCode == 2 ? "up" : "down")\(fine ? " (fine)" : "")\(dimmer.testOpen ? " [test]" : "")")
        if dimmer.testOpen {
            dimmer.testKeyStep(direction: direction, fine: fine)
        } else {
            dimmer.keyStep(direction: direction, fine: fine)
        }
    }
    return nil
}

// MARK: - Brightness keys without an event tap
//
// An event tap that can swallow keys needs the "System & App Protection Override" permission, and
// macOS 27 shows "Accessing keyboard and mouse" in the island for as long as one is installed.
// Instead, while SteadyDim is in charge, the brightness keys are remapped at the HID level to F18
// (up) and F19 (down), which nothing uses, and caught as ordinary hot keys. Neither step needs a
// permission or shows an indicator. macOS never sees a brightness key, so it never moves the
// hardware level (no flash). The remap is removed on pause, lock and quit, and does not survive
// a restart, so the keys always fall back to stock if SteadyDim is not running.
//
// The built-in keyboard sends Apple top-case usages 0xFF/0x05 (down) and 0xFF/0x04 (up)
// (its FnFunctionUsageMap); Apple's external keyboards send consumer 0x0C/0x70 and 0x0C/0x6F.

var gRemapOn = false
var gHotKeyRefs: [EventHotKeyRef?] = []

func setKeyRemap(_ on: Bool) {
    guard on != gRemapOn else { return }
    let up = 0x70000006D, down = 0x70000006E            // keyboard page: F18, F19
    let pairs: [(Int, Int)] = on ? [(0xFF00000004, up), (0xFF00000005, down), (0xC0000006F, up), (0xC00000070, down)] : []
    let list = pairs.map { "{\"HIDKeyboardModifierMappingSrc\":\($0.0),\"HIDKeyboardModifierMappingDst\":\($0.1)}" }
    let task = Process()
    task.executableURL = URL(fileURLWithPath: "/usr/bin/hidutil")
    task.arguments = ["property", "--set", "{\"UserKeyMapping\":[\(list.joined(separator: ","))]}"]
    task.standardOutput = FileHandle.nullDevice
    task.standardError = FileHandle.nullDevice
    do {
        try task.run()
        task.waitUntilExit()
        gRemapOn = on && task.terminationStatus == 0
        logLine("brightness keys \(on ? "remapped to F18/F19" : "back to stock") (hidutil status \(task.terminationStatus))")
    } catch {
        logLine("hidutil failed: \(error)")
    }
}

func installHotKeys() -> Bool {
    if !gHotKeyRefs.isEmpty { return true }
    var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
    let status = InstallEventHandler(GetApplicationEventTarget(), { _, event, _ in
        var hk = EventHotKeyID()
        GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID),
                          nil, MemoryLayout<EventHotKeyID>.size, nil, &hk)
        Dimmer.shared.hotKey(hk.id)
        return noErr
    }, 1, &spec, nil, nil)
    guard status == noErr else { return false }
    let fineMods = UInt32(optionKey | shiftKey)
    let keys: [(Int, UInt32, UInt32)] = [(kVK_F18, 0, 1), (kVK_F19, 0, 2), (kVK_F18, fineMods, 3), (kVK_F19, fineMods, 4)]
    for (code, mods, id) in keys {
        var ref: EventHotKeyRef?
        let st = RegisterEventHotKey(UInt32(code), mods, EventHotKeyID(signature: OSType(0x5344_4B59), id: id),
                                     GetApplicationEventTarget(), 0, &ref)
        if st != noErr { logLine("hot key \(id) not registered (\(st))"); return false }
        gHotKeyRefs.append(ref)
    }
    return true
}

/// The old way, kept for `defaults write local.steadydim keyMode tap`.
func installTap() -> Bool {
    if gTap != nil { return true }
    let mask = CGEventMask(1) << 14
    guard let tap = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap, options: .defaultTap,
                                      eventsOfInterest: mask, callback: tapCallback, userInfo: nil) else { return false }
    let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
    CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
    CGEvent.tapEnable(tap: tap, enable: true)
    gTap = tap
    return true
}

// MARK: - Model

final class Dimmer: ObservableObject {
    static let shared = Dimmer()

    var maxNits = 600.0          // white level at maximum hardware brightness; re-read from the driver while running
    var whiteCandidate = 0.0
    var whiteCandidateCount = 0
    let keySteps = 16.0
    let lowestStep = 1.0 / 16.0  // one key press above off, about 1 nit
    // Extra-dim range below stock's lowest step: three more quarter steps down to minNits.
    // Stock cannot go below ~1 nit; with the panel held steady there is no reason not to.
    let minLevel = 1.0 / 64.0
    let minNits = 0.12

    // How stock macOS maps the 16 key steps to white level, as reported by the brightness
    // service on a PROLED MacBook Pro (sdprobe, 28 Nov 2026):
    //   - up to the knee (140 nits, step 8) the white level is the table value itself
    //   - above the knee the steps are evenly spaced in ratio up to the table top (1000),
    //     then squeezed in a straight line so the top step lands on the current maximum
    //     white level (600 nits indoors)
    // Step 0 is display off. Both the table and the knee are re-read from the system at launch.
    var stockTable: [Double] = [0.0, 1.0, 2.03, 4.10, 8.31, 16.84, 34.11, 69.11, 140.0,
                                192.22, 254.85, 329.99, 420.12, 528.22, 657.89, 813.44, 1000.0]
    var kneeNits = 140.0

    @Published var level: Double = 0.5       // slider position 0...1, same idea as the stock slider
    @Published var active = true
    @Published var keysIntercepted = false
    @Published var hardwareAtMax = false
    @Published var launchAtLogin = false
    @Published var loginNote = ""
    @Published var testOpen = false
    @Published var testSide = 1                    // 0 = A stock dimming, 1 = B SteadyDim
    @Published var panelLevel: Double = 0.0        // what the display driver reports, in nits
    @Published var headroomNow: Double = 1.0       // current HDR headroom reported by macOS
    @Published var autoBrightnessOn = false        // stock auto-brightness fights the hardware pin
    @Published var displayPresent = true           // false while the lid is closed or the panel is off
    @Published var proofRunning = false            // automatic A/B sequence for filming
    @Published var proofBlank = false              // black gap between segments, a marker for analysis
    var proofGeneration = 0
    @Published var calRunning = false              // brightness calibration sequence for filming
    @Published var calLabel = ""                   // what that sequence is showing right now
    @Published var calibrated = false              // true once measured points are loaded
    @Published var fieldGrey = false               // test field shows 50% grey instead of white
    @Published var edrCheck = false                // test shows SDR white next to an EDR peak patch, no dimming
    @Published var ditherDisabled = false          // experimental: turn off temporal dithering on the built-in panel
    @Published var meshDimming = false             // experimental: dim the built-in panel with a pixel mesh (MeshOverlay)
    @Published var dimCursor = true                // built-in panel dims through the colour table, so the pointer dims too
    @Published var logoManual = false              // Apple logo on the lid: false = follow SteadyDim's level
    @Published var logoLevel: Double = 0.4         // manual logo level, 0 = off
    @Published var handoffAbove: Double = 1.0      // above this level stock dimming takes over (saves power); 1 = never
    @Published var popupStyle = 0                  // brightness pop-up: 0 = macOS, 1 = island pill, 2 = original SteadyDim HUD
    @Published var meshUnavailable = false         // mesh is on but cannot be used right now (scaled resolution)
    var panelPixels: (width: Int, height: Int)? = nil
    var panelPixelsRead = false
    var hardwareChangedAt = Date.distantPast       // when the test last moved the hardware level on purpose
    var scaleOverride: Double? = nil               // calibration only: send this plain table value, bypassing the model
    var calScales: [Double] = []                   // measured table values, rising, ending in 1.0
    var calFractions: [Double] = []                // the share of maximum white each one gives, ending in 1.0
    var sessionActive = true                       // false while another user has the screen
    var screenLocked = false                       // the lock screen sits above the overlay, so hand back while locked
    var screensAsleep = false                      // nothing to do while the display is off: the timer stops
    var inUse: Bool { return sessionActive && !screenLocked }
    var brightnessEventsDisplay: CGDirectDisplayID = 0   // display registered for change callbacks, 0 = polling only
    var lastWhiteCheck = Date.distantPast
    var timerInterval: TimeInterval = 0
    @Published var shadowDetail: Double = 1.0      // 0 = exact light scaling, 1 = plain signal scaling. 1 matched stock best by eye (28 Nov 2026)
    var testHardware: Bool { return testSide == 0 } // stock hardware dimming is in charge on side A
    @Published var testNits: Double = 84.0
    @Published var testPosition: Double = 0.5     // slider position used by both sides of the test

    var timer: Timer?
    var onChange: (() -> Void)?
    var onOpenTest: (() -> Void)?
    var onKeyStep: (() -> Void)?
    var useTap = false

    func nitsFor(_ x: Double) -> Double {
        if x <= 0.0005 { return 0.0 }
        let last = stockTable.count - 1
        let position = min(1.0, x) * Double(last)
        var kneeIndex = 0
        for i in 0...last where stockTable[i] <= kneeNits + 0.01 { kneeIndex = i }
        if position <= Double(kneeIndex) || kneeIndex >= last {
            let index = min(last - 1, Int(position))
            let fraction = position - Double(index)
            let n0 = stockTable[index]
            let n1 = stockTable[index + 1]
            if n0 <= 0.0 {
                // Below stock's first step: fall in even ratio from n1 to minNits at minLevel.
                let q = max(0.0, (position - 0.25) / 0.75)
                return minNits * pow(n1 / minNits, q)
            }
            return min(maxNits, n0 * pow(n1 / n0, fraction))    // even ratio between neighbouring steps
        }
        let knee = stockTable[kneeIndex]
        let top = stockTable[last]
        let t = (position - Double(kneeIndex)) / Double(last - kneeIndex)
        let unsqueezed = knee * pow(top / knee, t)
        return knee + (unsqueezed - knee) * (maxNits - knee) / (top - knee)
    }

    var nits: Double { return nitsFor(level) }
    func nitsText(_ n: Double) -> String {
        if n <= 0.0 { return "OFF" }
        return n < 1.0 ? String(format: "%.2f", n) : n < 10.0 ? String(format: "%.1f", n) : String(format: "%.0f", n)
    }
    var nitsLabel: String { return nitsText(nits) }
    var percent: Int { return Int((level * 100.0).rounded()) }
    // EDR CHECK drives the panel at full SDR white (no dimming) so the steady regime is tested as is.
    var outputNits: Double { return edrCheck ? maxNits : (testOpen ? testNits : nits) }

    func start() {
        let startHW: Float?
        if let display = builtinDisplay() {
            gDisplay = display
            startHW = hardwareBrightness(display)
        } else {
            gDisplay = 0
            startHW = nil
            displayPresent = false
            logLine("launch: built-in display not active (lid closed?), waiting for it")
        }
        logLine("launch: hardware brightness read = \(startHW.map { String(format: "%.4f", $0) } ?? "unreadable"), gamma table capacity = \(gDisplay != 0 ? CGDisplayGammaTableCapacity(gDisplay) : 0)")

        let model = readSystemBrightnessModel()
        let systemTable = model.table
        if systemTable.count >= 9, systemTable[0] == 0.0, let top = systemTable.last, top >= 300.0, top <= 5000.0,
           zip(systemTable, systemTable.dropFirst()).allSatisfy({ $0 <= $1 }) {
            stockTable = systemTable
            if let k = model.knee, k > 1.0, k < top { kneeNits = k }
            logLine("launch: system brightness table adopted, \(systemTable.count) entries, top \(top), knee \(kneeNits)")
        } else {
            logLine("launch: system brightness table not readable (\(systemTable.count) entries), using built-in copy")
        }
        if let auto = model.autoBrightness {
            autoBrightnessOn = auto
            if auto { logLine("launch: stock auto-brightness is on; it will fight the hardware pin") }
        }

        loadCalibration()

        let defaults = UserDefaults.standard
        if defaults.object(forKey: "position") != nil {
            level = defaults.double(forKey: "position")
        } else if let hw = startHW, hw > 0.001, hw < 0.995 {
            // Very first run: take over from stock at the same step. On later runs the saved level
            // wins: it is what was last chosen in this app, while the stock slider may hold an
            // older value after a restart.
            level = Double(hw)
        }
        if defaults.object(forKey: "shadowDetail") != nil {
            shadowDetail = min(1.0, max(0.0, defaults.double(forKey: "shadowDetail")))
        }
        ditherDisabled = defaults.bool(forKey: "ditherDisabled")
        meshDimming = defaults.bool(forKey: "meshDimming")
        if defaults.object(forKey: "dimCursor") != nil { dimCursor = defaults.bool(forKey: "dimCursor") }
        logoManual = defaults.bool(forKey: "logoManual")
        popupStyle = min(2, max(0, defaults.integer(forKey: "popupStyle")))
        if defaults.object(forKey: "handoffAbove") != nil { handoffAbove = min(1.0, max(0.25, defaults.double(forKey: "handoffAbove"))) }
        if defaults.object(forKey: "logoLevel") != nil { logoLevel = min(1.0, max(0.0, defaults.double(forKey: "logoLevel"))) }
        LidLogo.captureStock()
        level = min(1.0, max(minLevel, level))       // never start up with the display off

        // The overlay does the dimming, so the gamma table stays at identity. Raise the hardware
        // to maximum; apply() then puts the overlay up at the right opacity.
        if gDisplay != 0 {
            setHardwareBrightness(gDisplay, 1.0)
        }
        apply()          // also turns dithering off, if that setting is on

        useTap = defaults.string(forKey: "keyMode") == "tap"
        if !useTap {
            keysIntercepted = installHotKeys()
            logLine("launch: brightness keys via remap + hot keys = \(keysIntercepted)")
        }
        let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: useTap] as CFDictionary
        let trusted = AXIsProcessTrustedWithOptions(options)
        // macOS 27 split the old Accessibility list: blocking the brightness keys needs
        // Device Control and Data Access, and on 27.3 also Input Monitoring. Ask for both, then
        // just try the tap: whether it can be created is the only test that matters.
        if useTap {
        if !CGPreflightListenEventAccess() { _ = CGRequestListenEventAccess() }
        keysIntercepted = installTap()
        logLine("launch: accessibility trusted = \(trusted), input monitoring = \(CGPreflightListenEventAccess()), post events = \(CGPreflightPostEventAccess()), key tap installed = \(keysIntercepted)")
        }
        if useTap && !keysIntercepted {
            // Which half is missing: a listen-only tap needs Input Monitoring alone.
            let probe = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap, options: .listenOnly,
                                          eventsOfInterest: CGEventMask(1) << 14, callback: { _, _, e, _ in Unmanaged.passUnretained(e) }, userInfo: nil)
            logLine("launch: listen-only tap possible = \(probe != nil)")
            if let p = probe { CFMachPortInvalidate(p) }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) {
            logLine("launch +1s: hardware brightness read = \(hardwareBrightness(gDisplay).map { String(format: "%.4f", $0) } ?? "unreadable")")
        }

        if gDisplay != 0 { watchBrightness(gDisplay) }
        updateTimer()

        // Wake, display wake and display rearrangement all reset the colour table.
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            gDimOverlay.rebuild()        // the overlay windows can be lost across sleep
            gMeshOverlay.rebuild()
            self?.screensAsleep = false
            self?.apply()
            self?.reassertDither()
        }
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.screensDidWakeNotification, object: nil, queue: .main) { [weak self] _ in
            gDimOverlay.rebuild()
            gMeshOverlay.rebuild()
            self?.screensAsleep = false
            self?.apply()
            self?.reassertDither()
        }
        // Battery: with the display off there is nothing to keep steady, so stop the timer.
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.screensDidSleepNotification, object: nil, queue: .main) { [weak self] _ in
            self?.screensAsleep = true
            self?.updateTimer()
        }
        // The lock screen is drawn above every app window, overlay included, so with the panel
        // pinned at maximum it would glare at full white. Hand back to stock while locked.
        let dnc = DistributedNotificationCenter.default()
        dnc.addObserver(forName: NSNotification.Name("com.apple.screenIsLocked"), object: nil, queue: .main) { [weak self] _ in
            guard let me = self, !me.screenLocked else { return }
            me.screenLocked = true
            logLine("screen locked: handing the display back")
            restoreEverything()
            me.updateTimer()
        }
        dnc.addObserver(forName: NSNotification.Name("com.apple.screenIsUnlocked"), object: nil, queue: .main) { [weak self] _ in
            guard let me = self, me.screenLocked else { return }
            me.screenLocked = false
            logLine("screen unlocked")
            me.apply()
        }
        NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main) { [weak self] _ in
            // These come in bursts (and SteadyDim's own writes can cause one), so handle a burst once.
            guard let me = self else { return }
            me.screenChangeWork?.cancel()
            let work = DispatchWorkItem { [weak me] in me?.screenParametersChanged() }
            me.screenChangeWork = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4, execute: work)
        }
        // Fast user switching: give the display back while someone else has the screen.
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.sessionDidResignActiveNotification, object: nil, queue: .main) { [weak self] _ in
            guard let me = self else { return }
            me.sessionActive = false
            logLine("session resigned: handing the display back")
            restoreEverything()
            me.updateTimer()
        }
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.sessionDidBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
            guard let me = self else { return }
            me.sessionActive = true
            me.lutTarget = -1.0
            logLine("session active again")
            me.apply()
        }
        refreshLogin()
    }

    /// Auto-brightness can be switched on in System Settings at any time; re-check when the panel opens.
    func refreshAutoBrightness() {
        if let auto = autoBrightnessEnabled() {
            if autoBrightnessOn != auto { autoBrightnessOn = auto }
            return
        }
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let model = readSystemBrightnessModel()
            DispatchQueue.main.async {
                guard let me = self, let auto = model.autoBrightness else { return }
                if me.autoBrightnessOn != auto { me.autoBrightnessOn = auto }
            }
        }
    }

    /// The "TURN OFF" button next to the auto-brightness warning.
    func turnOffAutoBrightness() {
        UserDefaults.standard.set(true, forKey: "autoBrightnessStock")   // hand it back on pause and quit
        let ok = setAutoBrightness(false)
        if ok { gAutoTurnedOff = true }
        logLine("auto-brightness off requested -> \(ok ? "done" : "not accepted")")
        if ok {
            autoBrightnessOn = false
        } else if let url = URL(string: "x-apple.systempreferences:com.apple.Displays-Settings.extension") {
            NSWorkspace.shared.open(url)     // let the user flip it by hand
        }
        apply()
    }

    // MARK: battery

    /// One timer, as slow as it can be. The brightness callback catches hardware changes at once,
    /// so the timer is only a safety net: slow when callbacks work, faster when they do not,
    /// slower still while paused, and stopped while the display sleeps or the screen is locked.
    func updateTimer() {
        let wanted: TimeInterval
        if screensAsleep || screenLocked || !sessionActive {
            wanted = 0
        } else if testOpen {
            wanted = 0.5                                     // the test window shows live readings
        } else if !active {
            wanted = 10.0
        } else {
            wanted = brightnessEventsDisplay != 0 ? 10.0 : 1.0   // changes arrive as callbacks; this is a safety net
        }
        if wanted == timerInterval, (timer != nil) == (wanted > 0) { return }
        timer?.invalidate()
        timer = nil
        timerInterval = wanted
        guard wanted > 0 else { return }
        let t = Timer(timeInterval: wanted, repeats: true) { [weak self] _ in self?.tick() }
        t.tolerance = wanted * 0.25                          // lets macOS batch the wake-ups
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    func watchBrightness(_ display: CGDirectDisplayID) {
        guard display != 0, display != brightnessEventsDisplay else { return }
        if registerBrightnessChanges(display) {
            brightnessEventsDisplay = display
            logLine("brightness change callbacks on: polling slowly")
        } else {
            logLine("brightness change callbacks unavailable: polling every second")
        }
        updateTimer()
    }

    /// Called on the main thread when the hardware level moves. Puts it straight back to maximum
    /// while SteadyDim is in charge, so the PWM never gets more than a moment.
    func hardwareChanged(to value: Double?) {
        if aboveHandoff, gDisplay != 0, Date().timeIntervalSince(handoffSetAt) > 1.5 {
            // Control Center or similar moved the stock slider: follow it, and go back to steady
            // dimming if it went below the hand-off level.
            let now = value ?? Double(hardwareBrightness(gDisplay) ?? Float(level))
            if abs(now - level) > 0.01 {
                DispatchQueue.main.async { [weak self] in self?.setLevel(now) }
            }
            return
        }
        guard steadyMode, gDisplay != 0 else { return }
        if Date().timeIntervalSince(hardwareChangedAt) < 3.0 { return }   // the test is ramping on purpose
        let now = value ?? Double(hardwareBrightness(gDisplay) ?? 1.0)
        if now < 0.995 {
            logLine(String(format: "hardware moved to %.4f: back to maximum", now))
            setHardwareBrightness(gDisplay, 1.0)
            if autoBrightnessOn == false, autoBrightnessEnabled() == true { autoBrightnessOn = true }
        }
        let atMax = now > 0.999
        if atMax != hardwareAtMax { hardwareAtMax = atMax }
    }

    /// The built-in panel can go away (lid closed with an external display) and come back.
    func ensureDisplay() -> Bool {
        if gDisplay != 0 && CGDisplayIsActive(gDisplay) != 0 {
            if !displayPresent { displayPresent = true }
            return true
        }
        if let display = builtinDisplay() {
            gDisplay = display
            watchBrightness(display)
            lutTarget = -1.0
            if !displayPresent { displayPresent = true }
            logLine("built-in display is active")
            return true
        }
        if displayPresent {
            displayPresent = false
            logLine("built-in display went away")
        }
        gDisplay = 0
        return false
    }

    // MARK: display response

    func loadCalibration() {
        var points = builtInCalibration
        let url = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/SteadyDim/calibration.json")
        if let data = try? Data(contentsOf: url),
           let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
           let raw = root["points"] as? [[Double]] {
            let fromFile = raw.filter { $0.count == 2 }.map { (fraction: $0[0], scale: $0[1]) }
            if fromFile.count >= 2 { points = fromFile }
        }
        // Keep only points that make sense: inside (0, 1) and rising together.
        var scales: [Double] = []
        var fractions: [Double] = []
        for point in points.sorted(by: { $0.fraction < $1.fraction }) {
            guard point.fraction > 0.0, point.fraction < 1.0, point.scale > 0.0, point.scale < 1.0 else { continue }
            if let lastScale = scales.last, let lastFraction = fractions.last,
               point.scale <= lastScale || point.fraction <= lastFraction { continue }
            scales.append(point.scale)
            fractions.append(point.fraction)
        }
        if scales.count >= 2 {
            calScales = scales + [1.0]
            calFractions = fractions + [1.0]
            calibrated = true
            logLine("calibration: \(scales.count) measured points in use")
        } else {
            calScales = []
            calFractions = []
            calibrated = false
            logLine("calibration: none, using the sRGB curve")
        }
        lutTarget = -1.0
    }

    /// Straight lines between the measured points on log-log axes. The end segments are extended outward.
    func interpolate(_ x: Double, _ xs: [Double], _ ys: [Double]) -> Double {
        var i = 0
        while i < xs.count - 2 && x > xs[i + 1] { i += 1 }
        let x0 = log(xs[i])
        let x1 = log(xs[i + 1])
        let y0 = log(ys[i])
        let y1 = log(ys[i + 1])
        let slope = (y1 - y0) / (x1 - x0)
        return min(1.0, exp(y0 + (log(x) - x0) * slope))
    }

    /// Share of maximum white that a colour table value gives, with the panel at maximum.
    func lightForScale(_ value: Double) -> Double {
        if value <= 0.0 { return 0.0 }
        if value >= 1.0 { return 1.0 }
        if calScales.count < 3 { return signalToLight(value) }
        return interpolate(value, calScales, calFractions)
    }

    /// The reverse: the colour table value that gives this share of maximum white.
    func scaleForLight(_ fraction: Double) -> Double {
        if fraction <= 0.0 { return 0.0 }
        if fraction >= 1.0 { return 1.0 }
        if calScales.count < 3 { return lightToSignal(fraction) }
        return interpolate(fraction, calFractions, calScales)
    }

    // The display signal is not a plain power curve: like sRGB it has a straight section near
    // black. Scaling the signal with a single exponent leaves dark levels far too bright, which
    // is why low settings did not match stock. Instead, build a lookup table that converts each
    // signal value to light, scales the light by the wanted fraction, and converts back.
    func signalToLight(_ v: Double) -> Double {
        return v <= 0.04045 ? v / 12.92 : pow((v + 0.055) / 1.055, 2.4)
    }
    func lightToSignal(_ l: Double) -> Double {
        return l <= 0.0031308 ? l * 12.92 : 1.055 * pow(l, 1.0 / 2.4) - 0.055
    }

    var lutTarget: Double = -1.0
    var lut: [CGGammaValue] = []

    func setGamma() {
        if edrCheck {
            // The EDR patch must reach the panel untouched: a custom transfer table could clamp
            // values above SDR white. Hand the colour pipeline back to the display's own profile
            // and load no table while the check is on.
            if !lut.isEmpty || lutTarget >= 0 {
                if gDisplay != 0 { CGDisplayRestoreColorSyncSettings() }
                lut = []
                lutTarget = -1.0
            }
            return
        }
        if let scale = scaleOverride {
            // Calibration: a plain straight-line table at exactly this value.
            let capacity = Int(CGDisplayGammaTableCapacity(gDisplay))
            let size = capacity >= 2 ? min(capacity, 4096) : 256
            var table = [CGGammaValue](repeating: 0, count: size)
            for i in 0..<size { table[i] = CGGammaValue(scale * Double(i) / Double(size - 1)) }
            lut = table
            lutTarget = -1.0          // rebuild from the model once the override is lifted
            let err = CGSetDisplayTransferByTable(gDisplay, UInt32(lut.count), lut, lut, lut)
            if err != .success { logLine("gamma table call failed: \(err.rawValue)") }
            return
        }
        let target = outputNits
        var rebuilt = false
        if target != lutTarget || lut.isEmpty {
            rebuilt = true
            let capacity = Int(CGDisplayGammaTableCapacity(gDisplay))
            let size = capacity >= 2 ? min(capacity, 4096) : 256
            let fraction = max(0.0, min(1.0, target / maxNits))
            var table = [CGGammaValue](repeating: 0, count: size)
            if fraction > 0.0 {
                // "exact" scales the light of every tone by the same fraction. That is correct on
                // paper, but with the panel at full drive it pushes dark tones into the last few
                // signal steps, where they collapse to black and the picture turns harsh.
                // "plain" scales the signal instead: same white, shadows kept further up the range.
                // shadowDetail mixes the two.
                let white = scaleForLight(fraction)
                let mix = shadowDetail
                for i in 0..<size {
                    let v = Double(i) / Double(size - 1)
                    let exact = scaleForLight(fraction * lightForScale(v))
                    let plain = white * v
                    table[i] = CGGammaValue((1.0 - mix) * exact + mix * plain)
                }
            }
            lut = table
            lutTarget = target
        }
        // Power: re-sending an unchanged table every tick makes the display pipeline reload it.
        // Reading it back is cheap, so only send when it changed or macOS reset it.
        if !rebuilt {
            if loadedTableMatches() { return }
            logLine("colour table was reset by macOS: sent again")
        }
        let err = CGSetDisplayTransferByTable(gDisplay, UInt32(lut.count), lut, lut, lut)
        if err != .success { logLine("gamma table call failed: \(err.rawValue)") }
    }

    /// True if the display's current table is the one SteadyDim last built (checked at a few points).
    func loadedTableMatches() -> Bool {
        let capacity = CGDisplayGammaTableCapacity(gDisplay)
        guard capacity > 0, !lut.isEmpty else { return false }
        var r = [CGGammaValue](repeating: 0, count: Int(capacity)), g = r, b = r
        var count: UInt32 = 0
        guard CGGetDisplayTransferByTable(gDisplay, capacity, &r, &g, &b, &count) == .success,
              Int(count) == lut.count else { return false }
        for i in [1, lut.count / 4, lut.count / 2, lut.count - 1] {
            let want = lut[i]
            if abs(r[i] - want) > 0.002 || abs(g[i] - want) > 0.002 || abs(b[i] - want) > 0.002 { return false }
        }
        return true
    }

    func pinHardware() {
        // The panel takes a second or two to ramp after a change. Asking again during the ramp
        // (the first calibration recording suggests) only drags it out, so wait it out.
        if Date().timeIntervalSince(hardwareChangedAt) < 3.0 { return }
        if let hw = hardwareBrightness(gDisplay) {
            if hw < 0.995 {
                logLine(String(format: "pin: hardware read %.4f, setting back to maximum", hw))
                setHardwareBrightness(gDisplay, 1.0)
            }
        } else {
            setHardwareBrightness(gDisplay, 1.0)
        }
    }

    var steadyMode: Bool { return inUse && (active || testOpen) && !(testOpen && testHardware) && !aboveHandoff }

    // Power: at 100% hardware the panel runs its supply higher, so lit pixels cost more than under
    // stock dimming at the same brightness (measured on M5 Pro, white screen: +0.95 W at 30 nits,
    // +1.45 W at 160 nits; black screen: about +0.02 W). Above handoffAbove SteadyDim lets the
    // stock hardware dimming do the work at the same slider position, keeping the keys, pop-up and
    // dial; below it the panel goes back to its steady state.
    var aboveHandoff: Bool { return inUse && active && !testOpen && handoffAbove < 0.999 && level > handoffAbove + 0.0001 }
    var handoffSetAt = Date.distantPast
    var handoffEngaged = false

    /// Stock dimming at the slider position: identity colour table, no overlay, hardware at level.
    /// The hardware is moved first and the table released a moment later, so the switch dips
    /// briefly darker instead of flashing brighter.
    func applyHandoff() {
        gDimOverlay.set(opacity: 0, shown: false)
        gMeshOverlay.hide()
        let target = Float(min(1.0, max(lowestStep, level)))
        if let hw = hardwareBrightness(gDisplay), abs(hw - target) < 0.002 {
            // already there
        } else {
            handoffSetAt = Date()
            setHardwareBrightness(gDisplay, target)
        }
        if !handoffEngaged {
            handoffEngaged = true
            logLine(String(format: "above %.0f%%: stock dimming at %.4f (saves power)", handoffAbove * 100.0, target))
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
                guard let me = self, me.aboveHandoff else { return }
                me.releaseTable()
            }
        } else {
            releaseTable()
        }
    }

    func releaseTable() {
        if lutTarget >= 0 || !lut.isEmpty {
            if gDisplay != 0 { CGDisplayRestoreColorSyncSettings() }
            lut = []
            lutTarget = -1.0
        }
    }

    func setHandoffAbove(_ value: Double) {
        handoffAbove = min(1.0, max(0.25, value))
        UserDefaults.standard.set(handoffAbove, forKey: "handoffAbove")
        apply()
    }

    // The overlay is the everyday dimming method. The flicker test still uses the gamma table
    // (the overlay would sit on top of the test window), which is fine: both hold the hardware at
    // maximum, so the test measures the same PWM behaviour either way.
    var usingOverlay: Bool { return active && !testOpen }

    /// How dark the overlay must be to match the white level gamma mode would reach. The overlay
    /// lets through (1 - opacity) of the picture; gamma mode's white signal is scaleForLight(fraction).
    var overlayOpacity: Double {
        let fraction = max(0.0, min(1.0, outputNits / maxNits))
        return max(0.0, 1.0 - scaleForLight(fraction))
    }

    /// Applies whichever dimming mode is active. Overlay mode darkens with the black window and
    /// keeps the colour table at identity; gamma mode uses the transfer table and hides the overlay.
    /// The two never stack: when the overlay takes over, any dimming table still loaded is released.
    func refreshDimming() {
        if usingOverlay && dimCursor && !meshDimming && gDisplay != 0 {
            // The pointer is drawn on its own hardware plane above every window, so the overlay
            // cannot darken it and it glares at full white. The colour table is applied after
            // that plane is blended in, so dimming the built-in panel there dims the pointer too.
            // With shadowDetail at 1 the table is white * v, the same scaling the overlay gives.
            // Other screens keep the overlay. Re-sent on every tick, which also repairs the table
            // if macOS resets it (display reconfiguration, ColorSync).
            gMeshOverlay.hide()
            setGamma()
            gDimOverlay.set(opacity: CGFloat(overlayOpacity), shown: true, builtinOpacity: 0)
            return
        }
        if usingOverlay {
            if lutTarget >= 0 || !lut.isEmpty {
                if gDisplay != 0 { CGDisplayRestoreColorSyncSettings() }
                lut = []
                lutTarget = -1.0
            }
            // Mesh dimming, built-in panel only: the mesh carries most of the dimming and the
            // ordinary overlay adds what is left between two mesh steps. Other screens are
            // dimmed the ordinary way.
            var meshed = false
            let fraction = max(0.0, min(1.0, outputNits / maxNits))
            if meshDimming, gDisplay != 0, let screen = exactScreen(gDisplay) {
                let fits = meshFits(screen)
                if meshUnavailable != !fits { meshUnavailable = !fits }
                if fits, let step = MeshOverlay.step(for: fraction) {
                    let residual = min(1.0, fraction / MeshOverlay.densities[step])
                    gMeshOverlay.set(step: step, screen: screen)
                    gDimOverlay.set(opacity: CGFloat(overlayOpacity), shown: true,
                                    builtinOpacity: CGFloat(max(0.0, 1.0 - scaleForLight(residual))))
                    meshed = true
                }
            }
            if !meshed {
                gMeshOverlay.hide()
                gDimOverlay.set(opacity: CGFloat(overlayOpacity), shown: true)
            }
        } else {
            gMeshOverlay.hide()
            gDimOverlay.set(opacity: 0, shown: false)
            setGamma()
        }
    }

    /// The mesh has to land one to one on physical pixels, which only holds at the panel's native
    /// resolution. At a scaled resolution macOS resamples the picture and the mesh would smear
    /// into ordinary dimming, so it is skipped there. If the native size cannot be read, assume it fits.
    func meshFits(_ screen: NSScreen) -> Bool {
        if !panelPixelsRead {
            panelPixels = panelPixelSize()
            panelPixelsRead = true
        }
        guard let native = panelPixels else { return true }
        let scale = screen.backingScaleFactor
        let w = Int((screen.frame.width * scale).rounded())
        let h = Int((screen.frame.height * scale).rounded())
        return w == native.width && h == native.height
    }

    /// Dim the pointer with the picture (colour table on the built-in panel). Saved across launches.
    func setDimCursor(_ on: Bool) {
        dimCursor = on
        UserDefaults.standard.set(on, forKey: "dimCursor")
        logLine("dim cursor: \(on ? "on" : "off")")
        apply()
    }

    /// Which brightness pop-up the keys show. Saved across launches.
    func setPopupStyle(_ style: Int) {
        popupStyle = min(2, max(0, style))
        UserDefaults.standard.set(popupStyle, forKey: "popupStyle")
        onKeyStep?()                                   // preview the chosen style
    }

    /// Apple logo: follow SteadyDim's level, or a level set by hand. Saved across launches.
    func setLogoManual(_ on: Bool) {
        logoManual = on
        UserDefaults.standard.set(on, forKey: "logoManual")
        logLine("logo: \(on ? "manual" : "follows the screen")")
        apply()
    }

    func setLogoLevel(_ value: Double) {
        logoLevel = min(1.0, max(0.0, value))
        UserDefaults.standard.set(logoLevel, forKey: "logoLevel")
        apply()
    }

    /// Mesh dimming on the built-in panel (see MeshOverlay). Saved across launches.
    func setMeshDimming(_ on: Bool) {
        meshDimming = on
        UserDefaults.standard.set(on, forKey: "meshDimming")
        if !on && meshUnavailable { meshUnavailable = false }
        logLine("mesh dimming: \(on ? "on" : "off")")
        apply()
    }

    func apply() {
        if inUse && (active || testOpen) {
            gEngaged = true
            gRestoreHardware = Float(min(1.0, max(lowestStep, level)))
        }
        if aboveHandoff && ensureDisplay() {
            applyHandoff()
        } else if steadyMode && ensureDisplay() {
            if handoffEngaged {
                handoffEngaged = false
                logLine("back below the hand-off level: steady dimming")
            }
            refreshDimming()
            pinHardware()
        } else {
            gDimOverlay.set(opacity: 0, shown: false)
            gMeshOverlay.hide()
        }
        if !useTap { setKeyRemap(inUse && (active || testOpen)) }
        if ditherDisabled && wantDitherOff != gDitherOff { applyDither() }
        else if !ditherDisabled && gDitherOff { applyDither() }
        syncAutoBrightness()
        // The logo: a manual level holds even while paused; following only while SteadyDim dims.
        if inUse && logoManual { LidLogo.manual(logoLevel) }
        else if steadyMode && displayPresent { LidLogo.follow(screenNits: nits) }
        else { LidLogo.restore() }
        updateTimer()
        onChange?()
    }

    func tick() {
        if useTap, gTap == nil, installTap() {
            logLine("key capture permission granted, key tap installed")
            keysIntercepted = true
        }
        guard inUse, !screensAsleep else { return }
        guard ensureDisplay() else {
            if hardwareAtMax { hardwareAtMax = false }
            return
        }
        if steadyMode {
            gMeshOverlay.rotateIfDue()
            refreshDimming()
            pinHardware()
        }
        // Safety: a fully dark screen is only allowed while the brightness keys can bring it back.
        if level < minLevel && !keysIntercepted && active && !testOpen { setLevel(minLevel) }
        let atMax = (hardwareBrightness(gDisplay) ?? 1.0) > 0.999
        if atMax != hardwareAtMax { hardwareAtMax = atMax }
        // While the panel sits at maximum, the driver's level divided by the HDR headroom is the
        // real white level. Adopt it once three readings in a row agree, so the table scales from
        // the true maximum on this machine and in this light.
        let whiteSettled = whiteCandidateCount >= 3 && Date().timeIntervalSince(lastWhiteCheck) < 30.0
        if steadyMode && atMax && !whiteSettled, let lvl = panelNits(), let screen = builtinScreen(gDisplay) {
            lastWhiteCheck = Date()
            let h = Double(screen.maximumExtendedDynamicRangeColorComponentValue)
            let white = h >= 1.0 ? lvl / h : 0.0
            if white > 200.0 && white < 1200.0 {
                if abs(white - whiteCandidate) < 0.01 * white {
                    whiteCandidateCount += 1
                } else {
                    whiteCandidate = white
                    whiteCandidateCount = 1
                }
                if whiteCandidateCount >= 3 && abs(white - maxNits) > 2.0 {
                    logLine(String(format: "white level at maximum is %.1f nits (was using %.1f)", white, maxNits))
                    maxNits = white
                    lutTarget = -1.0
                    if testOpen { testNits = nitsFor(testPosition) }
                    refreshDimming()
                    onChange?()
                }
            }
        }
        if testOpen {
            if let n = panelNits(), abs(n - panelLevel) > 0.05 { panelLevel = n }
            if let screen = builtinScreen(gDisplay) {
                let h = Double(screen.maximumExtendedDynamicRangeColorComponentValue)
                if abs(h - headroomNow) > 0.005 { headroomNow = h }
            }
        }
    }

    func setLevel(_ newLevel: Double) {
        let floor = keysIntercepted ? 0.0 : minLevel
        level = min(1.0, max(floor, newLevel))
        UserDefaults.standard.set(max(minLevel, level), forKey: "position")
        apply()
    }

    /// The gauge stops one step above off; only the keys go all the way to off, as in stock macOS.
    func setLevelFromGauge(_ newLevel: Double) {
        setLevel(max(minLevel, newLevel))
    }

    func setShadowDetail(_ newValue: Double) {
        shadowDetail = min(1.0, max(0.0, newValue))
        UserDefaults.standard.set(shadowDetail, forKey: "shadowDetail")
        lutTarget = -1.0
        if steadyMode { refreshDimming() }
        onChange?()
    }

    /// A remapped brightness key (see setKeyRemap): 1 up, 2 down, 3 and 4 the same with Option+Shift.
    func hotKey(_ id: UInt32) {
        guard active || testOpen, displayPresent else { return }
        let direction = (id == 1 || id == 3) ? 1.0 : -1.0
        let fine = id >= 3
        logLine("key: \(direction > 0 ? "up" : "down")\(fine ? " (fine)" : "")\(testOpen ? " [test]" : "")")
        if testOpen { testKeyStep(direction: direction, fine: fine) } else { keyStep(direction: direction, fine: fine) }
    }

    /// 16 full steps like the stock keys, quarter steps with Option+Shift. Snaps to the step grid.
    func keyStep(direction: Double, fine: Bool) {
        let grid = keySteps * 4.0
        let current = (level * grid).rounded()
        // Below stock step 1 every press is a quarter step, so the extra-dim levels are reachable.
        let big = (direction < 0 ? current <= 4.0 : current < 4.0) ? 1.0 : 4.0
        var next = current + direction * (fine ? 1.0 : big)
        if direction > 0 && next > 4.0 && current < 4.0 { next = 4.0 }
        setLevel(next / grid)
        onKeyStep?()
    }

    func togglePause() {
        if active {
            active = false
            logLine(String(format: "paused: handing back to stock at slider position %.4f", gRestoreHardware))
            restoreEverything()          // stock takes over at the matching slider position
        } else {
            logLine("resumed")
            // Resume from wherever the stock slider was left while paused.
            if gDisplay != 0, let hw = hardwareBrightness(gDisplay), hw > 0.001 {
                level = min(1.0, max(lowestStep, Double(hw)))
                UserDefaults.standard.set(level, forKey: "position")
            }
            active = true
        }
        apply()
    }

    func requestAccess() {
        let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
        _ = AXIsProcessTrustedWithOptions(options)
        if !CGPreflightListenEventAccess() { _ = CGRequestListenEventAccess() }
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
    }

    // MARK: flicker test

    func beginTest() {
        guard !testOpen else { return }      // the window is already open
        // Started while paused: note where the stock slider is, so closing the test puts it back.
        if !active, gDisplay != 0, let hw = hardwareBrightness(gDisplay), hw > 0.001 {
            level = min(1.0, max(lowestStep, Double(hw)))
        }
        testNits = nitsFor(testPosition)     // both sides use the same point on the same curve
        testSide = 1
        testOpen = true
        apply()
    }

    func setTestSide(_ side: Int) {
        guard testOpen else { return }
        testSide = side == 0 ? 0 : 1
        logLine("test: side \(testSide == 0 ? "A stock" : "B steadydim") at position \(String(format: "%.3f", testPosition))")
        hardwareChangedAt = Date()
        if testSide == 1 {
            setGamma()
            setHardwareBrightness(gDisplay, 1.0)
        } else {
            // Lower the hardware first, then release the software dimming, to avoid a bright flash.
            setHardwareBrightness(gDisplay, Float(testPosition))
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { [weak self] in
                guard let me = self, me.testOpen, me.testHardware else { return }
                CGDisplayRestoreColorSyncSettings()
            }
        }
        onChange?()
    }

    /// Automatic sequence for filming: A, B, A, B at the current test level, four seconds each,
    /// with the white field black in between. The gaps are three seconds long because the panel
    /// needs a second or two to ramp to a new hardware level; they also let tools/flicker_clip.py
    /// cut the recording into its four segments.
    func startProof() {
        guard testOpen, !proofRunning, !calRunning else { return }
        proofGeneration += 1
        let run = proofGeneration
        proofRunning = true
        proofBlank = true
        logLine("proof sequence started at position \(String(format: "%.3f", testPosition))")
        let hold = 4.0
        let gap = 3.0
        var showAt = gap
        for side in [0, 1, 0, 1] {
            DispatchQueue.main.asyncAfter(deadline: .now() + showAt - gap + 0.2) { [weak self] in
                guard let me = self, me.proofGeneration == run, me.testOpen else { return }
                me.setTestSide(side)
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + showAt) { [weak self] in
                guard let me = self, me.proofGeneration == run, me.testOpen else { return }
                me.proofBlank = false
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + showAt + hold) { [weak self] in
                guard let me = self, me.proofGeneration == run, me.testOpen else { return }
                me.proofBlank = true
            }
            showAt += hold + gap
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + showAt - gap + 1.0) { [weak self] in
            guard let me = self, me.proofGeneration == run else { return }
            me.proofBlank = false
            me.proofRunning = false
            logLine("proof sequence finished")
        }
    }

    func stopProof() {
        proofGeneration += 1
        if proofRunning { logLine("proof sequence stopped") }
        if calRunning {
            logLine("calibration sequence stopped")
            calRunning = false
            calLabel = ""
            scaleOverride = nil
            lutTarget = -1.0
            if testOpen { setTestSide(1) }
        }
        proofRunning = false
        proofBlank = false
    }

    // Shape of the calibration sequence. tools/calibrate_clip.py reads the recording by this
    // shape (long gaps between stock steps, short blinks between ladder rungs), not by the clock.
    let calRungCount = 12
    let calSettle = 3.0          // black, while the panel ramps to the next stock step
    let calStockHold = 1.6
    let calLadderSettle = 4.0    // black, while the panel ramps back to maximum
    let calRungHold = 0.6
    let calBlink = 0.2

    /// Brightness calibration for filming with a long shutter (1/48 s at 24 fps), so that the
    /// stock pulsing averages out. First each stock step in turn, dimmest first, with a long
    /// black gap before each. Then SteadyDim at twelve table values from `low` to `high`, evenly
    /// spaced in ratio, dimmest first, with a short black blink between them. The script finds,
    /// for each stock step, the table value of equal brightness.
    func startCalibration(steps: [Int], low: Double, high: Double) {
        guard testOpen, !proofRunning, !calRunning, !steps.isEmpty, low > 0.0, high > low else { return }
        proofGeneration += 1
        let run = proofGeneration
        calRunning = true
        calLabel = "STARTING"
        proofBlank = true
        let ratio = pow(high / low, 1.0 / Double(calRungCount - 1))
        let rungs = (0..<calRungCount).map { min(1.0, low * pow(ratio, Double($0))) }
        logLine("calibration sequence started, steps \(steps), table values \(String(format: "%.5f", low)) to \(String(format: "%.5f", high)), maximum white \(String(format: "%.1f", maxNits))")

        var at = 0.3
        for step in steps {
            let position = Double(step) / keySteps
            let stockNits = nitsFor(position)
            DispatchQueue.main.asyncAfter(deadline: .now() + at) { [weak self] in
                guard let me = self, me.proofGeneration == run, me.testOpen else { return }
                me.scaleOverride = nil
                me.testPosition = position
                me.testNits = stockNits
                me.calLabel = "A  STOCK  STEP \(step)"
                me.setTestSide(0)
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + at + calSettle) { [weak self] in
                guard let me = self, me.proofGeneration == run, me.testOpen else { return }
                me.proofBlank = false
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + at + calSettle + calStockHold) { [weak self] in
                guard let me = self, me.proofGeneration == run, me.testOpen else { return }
                me.proofBlank = true
            }
            at += calSettle + calStockHold + 0.3
        }
        // Back to maximum behind a long black gap, then the ladder.
        DispatchQueue.main.asyncAfter(deadline: .now() + at) { [weak self] in
            guard let me = self, me.proofGeneration == run, me.testOpen else { return }
            me.scaleOverride = rungs[0]
            me.calLabel = "B  TABLE LADDER"
            me.setTestSide(1)
        }
        let ladderAt = at + calLadderSettle
        for (j, rung) in rungs.enumerated() {
            let start = ladderAt + Double(j) * (calRungHold + calBlink)
            DispatchQueue.main.asyncAfter(deadline: .now() + start) { [weak self] in
                guard let me = self, me.proofGeneration == run, me.testOpen else { return }
                me.scaleOverride = rung
                me.setGamma()
                me.proofBlank = false
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + start + calRungHold) { [weak self] in
                guard let me = self, me.proofGeneration == run, me.testOpen else { return }
                me.proofBlank = true
            }
        }
        let finish = ladderAt + Double(rungs.count) * (calRungHold + calBlink) + 1.5
        DispatchQueue.main.asyncAfter(deadline: .now() + finish) { [weak self] in
            guard let me = self, me.proofGeneration == run else { return }
            logLine("calibration sequence finished")
            me.calRunning = false
            me.calLabel = ""
            me.scaleOverride = nil
            me.lutTarget = -1.0
            me.proofBlank = false
            if me.testOpen { me.setTestSide(1) }
        }
    }

    /// Sets the level both sides of the test run at. Never off, so the window stays visible.
    func setTestPosition(_ newPosition: Double) {
        guard testOpen, !calRunning else { return }
        testPosition = min(1.0, max(lowestStep, newPosition))
        testNits = nitsFor(testPosition)
        if testHardware {
            setHardwareBrightness(gDisplay, Float(testPosition))
        } else {
            setGamma()
        }
        onChange?()
    }

    func testKeyStep(direction: Double, fine: Bool) {
        let grid = keySteps * 4.0
        let current = (testPosition * grid).rounded()
        setTestPosition((current + direction * (fine ? 1.0 : 4.0)) / grid)
    }

    func endTest() {
        guard testOpen else { return }
        stopProof()
        edrCheck = false
        testSide = 1
        testOpen = false
        if active {
            apply()
        } else {
            restoreEverything()
            onChange?()
        }
    }

    /// EDR CHECK: hold the hardware at maximum (side B), drop all software dimming (outputNits
    /// becomes maxNits, so the gamma table is identity), and let the test field show SDR white
    /// beside an EDR peak patch. Renders bright pixels only; nothing is written to any driver.
    func setEDRCheck(_ on: Bool) {
        guard on != edrCheck else { return }
        edrCheck = on
        if on && testSide != 1 { testSide = 1 }   // the check is only meaningful at 100% hardware
        lutTarget = -1.0
        apply()
        onChange?()
        logLine("edr check: \(on ? "on (SDR white vs EDR peak, no dimming)" : "off")")
    }

    // MARK: launch at login

    var agentURL: URL {
        return FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/LaunchAgents/local.steadydim.plist")
    }
    var isBundled: Bool { return Bundle.main.bundlePath.hasSuffix(".app") }

    func refreshLogin() {
        var on = FileManager.default.fileExists(atPath: agentURL.path)
        if SMAppService.mainApp.status == .enabled { on = true }
        if on != launchAtLogin { launchAtLogin = on }
    }

    /// Temporal dithering control. Writes enableDither on the built-in panel through the Dither
    /// enum above, and logs whether the write was accepted so the result is visible in the log.
    /// Dithering is off only while SteadyDim is dimming; paused, it is stock (on).
    var wantDitherOff: Bool { return ditherDisabled && active && inUse }

    var screenChangeWork: DispatchWorkItem?

    /// Screen added, removed or rearranged: rebuild once per burst of notifications.
    func screenParametersChanged() {
        lutTarget = -1.0
        gDimOverlay.rebuild()
        gMeshOverlay.rebuild()
        apply()
        reassertDither()
    }

    /// Wake and display changes can turn dithering back on. Write only if it really is on:
    /// every write makes macOS announce a display change, which used to loop back here.
    func reassertDither() {
        guard wantDitherOff, Dither.anyEnabled() else { return }
        applyDither()
    }

    func applyDither() {
        let off = wantDitherOff
        let r = Dither.setEnabled(!off)
        gDitherOff = off && r.ok
        logLine("dither: \(off ? "OFF requested" : "ON (stock)") -> \(r.ok ? "wrote ok, \(r.detail)" : "no write, \(r.detail)")")
    }

    /// Auto-brightness fights the pinned panel, so it is off while SteadyDim dims, and back on
    /// when it hands over, if it was on before SteadyDim first turned it off.
    func syncAutoBrightness() {
        guard UserDefaults.standard.bool(forKey: "autoBrightnessStock") else { return }
        let want = active && inUse
        if want && !gAutoTurnedOff {
            if setAutoBrightness(false) { gAutoTurnedOff = true; autoBrightnessOn = false }
        } else if !want && gAutoTurnedOff {
            _ = setAutoBrightness(true)
            gAutoTurnedOff = false
            logLine("auto-brightness: back on (stock)")
        }
    }

    func setDitherDisabled(_ disabled: Bool) {
        ditherDisabled = disabled
        UserDefaults.standard.set(disabled, forKey: "ditherDisabled")
        applyDither()
        onChange?()
    }

    func setLaunchAtLogin(_ on: Bool) {
        loginNote = ""
        guard isBundled else {
            loginNote = "Install the app first."
            return
        }
        if on {
            do {
                try SMAppService.mainApp.register()
            } catch {
                // Fallback: a plain per-user launch agent that opens the app at login.
                let agent: NSDictionary = [
                    "Label": "local.steadydim",
                    "ProgramArguments": ["/usr/bin/open", "-g", "-a", Bundle.main.bundlePath],
                    "RunAtLoad": true
                ]
                let dir = agentURL.deletingLastPathComponent()
                try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                if !agent.write(to: agentURL, atomically: true) {
                    loginNote = "Could not register: \(error.localizedDescription)"
                }
            }
        } else {
            try? SMAppService.mainApp.unregister()
            try? FileManager.default.removeItem(at: agentURL)
        }
        refreshLogin()
    }
}

// MARK: - Look

enum Theme {
    static let bg = Color(red: 0.035, green: 0.039, blue: 0.043)
    static let line = Color(red: 0.17, green: 0.18, blue: 0.19)
    static let fg = Color(red: 0.92, green: 0.925, blue: 0.93)
    static let dim = Color(red: 0.48, green: 0.50, blue: 0.52)
    static let ok = Color(red: 0.60, green: 0.88, blue: 0.56)
    static let warn = Color(red: 0.96, green: 0.72, blue: 0.26)
    static let accent = Color(red: 0.36, green: 0.86, blue: 0.74)   // mint, for the brightness dial
    static func mono(_ size: CGFloat, _ weight: Font.Weight = .regular) -> Font {
        return Font.system(size: size, weight: weight, design: .monospaced)
    }
}

func tagText(_ s: String) -> Text {
    return Text(s).font(Theme.mono(9, .medium)).tracking(1.6).foregroundColor(Theme.dim)
}

struct Hairline: View {
    var body: some View { Rectangle().fill(Theme.line).frame(height: 1) }
}

struct LineButton: ButtonStyle {
    var filled: Bool = false
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(Theme.mono(10, .semibold))
            .foregroundColor(filled ? Theme.bg : Theme.fg)
            .frame(maxWidth: .infinity)
            .padding(.vertical, 9)
            .background(filled ? Theme.fg : Color.clear)
            .overlay(Rectangle().stroke(filled ? Theme.fg : Theme.line, lineWidth: 1))
            .opacity(configuration.isPressed ? 0.6 : 1.0)
            .contentShape(Rectangle())
    }
}

struct SegmentGauge: View {
    @Binding var value: Double
    let segments = 28
    var body: some View {
        GeometryReader { geo in
            HStack(spacing: 2) {
                ForEach(0..<segments, id: \.self) { i in
                    Rectangle().fill(i < litCount ? Theme.fg : Theme.line)
                }
            }
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0).onChanged { g in
                let x = Double(g.location.x / max(1, geo.size.width))
                value = min(1.0, max(0.0, x))
            })
        }
        .frame(height: 24)
    }
    var litCount: Int { return Int((value * Double(segments)).rounded()) }
}

/// Circular brightness control. A 270-degree ring open at the bottom shows the level; the nits
/// value reads in the centre. Drag anywhere on the ring to set brightness, the same path the
/// brightness keys drive. The arc runs from about 7:30 (level 0) clockwise to 4:30 (level 1).
struct BrightnessDial: View {
    @ObservedObject var model: Dimmer
    private let size: CGFloat = 178
    private let lineW: CGFloat = 13

    private var level: Double { model.level }

    private var knobOffset: CGSize {
        let r = (size - lineW) / 2.0
        let a = (135.0 + 270.0 * level) * .pi / 180.0
        return CGSize(width: r * cos(a), height: r * sin(a))
    }

    private var valueStyle: AngularGradient {
        AngularGradient(gradient: Gradient(colors: [Theme.ok, Theme.accent]),
                        center: .center,
                        startAngle: .degrees(135), endAngle: .degrees(405))
    }

    var body: some View {
        ZStack {
            Circle().trim(from: 0, to: 0.75).rotation(.degrees(135))
                .stroke(Theme.line, style: StrokeStyle(lineWidth: lineW, lineCap: .round))
            Circle().trim(from: 0, to: 0.75 * level).rotation(.degrees(135))
                .stroke(valueStyle, style: StrokeStyle(lineWidth: lineW, lineCap: .round))
            Circle().fill(Theme.fg)
                .frame(width: lineW + 7, height: lineW + 7)
                .overlay(Circle().stroke(Theme.bg, lineWidth: 3))
                .offset(knobOffset)
            VStack(spacing: 1) {
                Text(model.nitsLabel).font(Theme.mono(42, .thin)).foregroundColor(Theme.fg)
                Text("NITS").font(Theme.mono(9, .medium)).tracking(2.0).foregroundColor(Theme.dim)
                Text("\(model.percent)%").font(Theme.mono(12, .medium)).foregroundColor(Theme.ok)
                    .padding(.top, 5)
            }
        }
        .frame(width: size, height: size)
        .contentShape(Rectangle())
        .gesture(
            DragGesture(minimumDistance: 0).onChanged { g in
                let c = Double(size) / 2.0
                let dx = Double(g.location.x) - c
                let dy = Double(g.location.y) - c
                if dx * dx + dy * dy < 500 { return }   // ignore the dead centre
                var deg = atan2(dy, dx) * 180.0 / .pi
                if deg < 0 { deg += 360 }
                // The gap at the bottom (45 to 135 degrees) is past either end of the ring: snap to
                // the nearer end instead of wrapping, so overshooting the minimum never jumps to max.
                var lvl: Double
                if deg > 45 && deg < 135 {
                    lvl = deg >= 90 ? 0.0 : 1.0
                } else {
                    if deg < 135 { deg += 360 }         // arc spans 135 to 405
                    lvl = min(1.0, max(0.0, (deg - 135.0) / 270.0))
                }
                // A drag never leaps across the ring in one move: a big jump means the finger
                // went round the gap, so stay pinned at the end it was nearest.
                let firstTouch = abs(g.translation.width) + abs(g.translation.height) < 1.0
                if !firstTouch && abs(lvl - model.level) > 0.5 { lvl = model.level < 0.5 ? 0.0 : 1.0 }
                model.setLevelFromGauge(lvl)
            }
        )
    }
}

struct StatusRow: View {
    let title: String
    let value: String
    let color: Color
    var body: some View {
        HStack(spacing: 6) {
            tagText(title)
            Spacer()
            Circle().fill(color).frame(width: 6, height: 6)
            Text(value).font(Theme.mono(10, .semibold)).foregroundColor(Theme.fg)
        }
    }
}

// MARK: - Menu bar panel

struct PanelView: View {
    @ObservedObject var model: Dimmer
    @State private var showHelp = false
    @State private var showMeshHelp = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if showHelp {
                helpView
            } else if showMeshHelp {
                meshHelpView
            } else {
                header
                Hairline()
                output
                Hairline()
                status
                Hairline()
                controls
            }
        }
        .frame(width: 304)
        .background(Theme.bg)
    }

    var header: some View {
        HStack(spacing: 8) {
            Text("STEADYDIM").font(Theme.mono(12, .bold)).tracking(3.2).foregroundColor(Theme.fg)
            Spacer()
            Button(action: { showHelp = true }) {
                Text("?").font(Theme.mono(11, .bold)).foregroundColor(Theme.dim)
                    .frame(width: 18, height: 18)
                    .overlay(Circle().stroke(Theme.line, lineWidth: 1))
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            Text(model.active ? "ACTIVE" : "PAUSED")
                .font(Theme.mono(9, .semibold)).tracking(1.6)
                .foregroundColor(model.active ? Theme.bg : Theme.dim)
                .padding(.horizontal, 7).padding(.vertical, 3)
                .background(model.active ? Theme.ok : Color.clear)
                .overlay(Rectangle().stroke(model.active ? Theme.ok : Theme.line, lineWidth: 1))
        }
        .padding(.horizontal, 16).padding(.vertical, 14)
    }

    func helpBlock(_ title: String, _ body: String) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(title).font(Theme.mono(10, .bold)).tracking(1.6).foregroundColor(Theme.ok)
            Text(body).font(Theme.mono(11)).foregroundColor(Theme.fg)
                .lineSpacing(3).fixedSize(horizontal: false, vertical: true)
        }
    }

    var helpView: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("ABOUT STEADYDIM").font(Theme.mono(12, .bold)).tracking(2.4).foregroundColor(Theme.fg)
                Spacer()
                Button(action: { showHelp = false }) {
                    Text("DONE").font(Theme.mono(10, .semibold)).foregroundColor(Theme.ok)
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal, 16).padding(.vertical, 14)
            Hairline()
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    helpBlock("THE PROBLEM",
                        "Your MacBook's PROLED (tandem OLED) display dims by pulsing its own light on and off, about 240 times a second. This is called PWM. Below full brightness the pulsing runs deep, and many people feel it as eye strain, headaches or fatigue even when they can't consciously see a flicker. At 100% brightness the panel runs steady, with no pulsing.")
                    helpBlock("HOW STEADYDIM FIXES IT",
                        "SteadyDim keeps the hardware brightness pinned at 100%, the one setting where the panel doesn't pulse, and dims the picture with a light layer on top instead. You get a darker screen with none of the pulsing. The brightness keys still work; they move the software dimming, not the panel.")
                    helpBlock("MADE FOR PROLED",
                        "This is built for the PROLED XDR MacBook Pro, where the flicker lives. It also runs on any other Mac display, so if a different screen bothers you, you can use it there too, though most non-OLED panels pulse far less, or not at all.")
                    helpBlock("SAFE BY DESIGN",
                        "Nothing is written to the display hardware and nothing is permanent. Pause or quit SteadyDim, or restart the Mac, and everything returns to stock. Holding the panel at 100% while dimming the picture actually puts less total light through it than normal bright use, so there is no added wear.")
                }
                .padding(16)
            }
            .frame(maxHeight: 440)
        }
    }

    var meshHelpView: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("MESH DIMMING").font(Theme.mono(12, .bold)).tracking(2.4).foregroundColor(Theme.fg)
                Spacer()
                Button(action: { showMeshHelp = false }) {
                    Text("DONE").font(Theme.mono(10, .semibold)).foregroundColor(Theme.ok)
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal, 16).padding(.vertical, 14)
            Hairline()
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    helpBlock("WHAT IT DOES",
                        "Normal dimming darkens every pixel. Mesh dimming switches some pixels fully off in a fine pattern and leaves the rest at full strength. Your eye blends the pattern into a dimmer picture. At half brightness every second pixel is lit, like a checkerboard too fine to pick out from a normal distance.")
                    helpBlock("WHY IT MIGHT HELP",
                        "On this panel, brightly driven pixels appear to give steadier light than dimly driven ones. With the mesh, every pixel that is lit is driven hard and the dark ones give no light at all, so less of the picture sits in the dim range where the pulsing runs deepest. This comes from camera tests, not a lab measurement, so treat it as an experiment.")
                    helpBlock("HOW IT STEPS",
                        "The mesh has four densities: three in four pixels lit, one in two, one in four and one in eight. Between those, SteadyDim adds a little normal dimming so the brightness keys still move in even steps. Above about three quarters brightness no mesh is used.")
                    helpBlock("WHAT IT COSTS",
                        "Text loses some sharpness, most at the lowest levels, and you may see a fine texture up close. It works best with light themes: a dark window is made of dim pixels with or without the mesh. Switch it off for photo, video or colour work.")
                    helpBlock("GOOD TO KNOW",
                        "It applies to the built-in display at its default resolution. The pattern moves by one pixel every minute so all pixels share the work; wear is no more than running the screen at full brightness. Screenshots and screen sharing do not show the mesh. Nothing is written to the display hardware.")
                }
                .padding(16)
            }
            .frame(maxHeight: 440)
        }
    }

    var output: some View {
        VStack(spacing: 12) {
            BrightnessDial(model: model)
            tagText("DRAG THE RING OR USE THE BRIGHTNESS KEYS")
        }
        .frame(maxWidth: .infinity)
        .padding(.horizontal, 16).padding(.top, 20).padding(.bottom, 16)
        .opacity(model.active ? 1.0 : 0.35)
        .disabled(!model.active)
    }

    var status: some View {
        VStack(spacing: 9) {
            StatusRow(title: "PANEL DRIVE",
                      value: model.active ? (model.hardwareAtMax ? "HELD AT MAX" : "RAISING") : "STOCK DIMMING",
                      color: model.active && model.hardwareAtMax ? Theme.ok : Theme.warn)
            if !model.displayPresent {
                StatusRow(title: "BUILT-IN DISPLAY", value: "NOT ACTIVE", color: Theme.warn)
            }
            if model.autoBrightnessOn && model.active {
                HStack(spacing: 6) {
                    tagText("AUTO BRIGHTNESS ON")
                    Spacer()
                    Button(action: { model.turnOffAutoBrightness() }) {
                        Text("TURN OFF").font(Theme.mono(10, .semibold)).foregroundColor(Theme.warn)
                    }
                    .buttonStyle(.plain)
                }
            }
            if model.keysIntercepted {
                StatusRow(title: "KEY CAPTURE", value: "ON", color: Theme.ok)
            } else {
                HStack(spacing: 6) {
                    tagText("KEY CAPTURE")
                    Spacer()
                    Button(action: { model.requestAccess() }) {
                        Text("GRANT ACCESS").font(Theme.mono(10, .semibold)).foregroundColor(Theme.warn)
                    }
                    .buttonStyle(.plain)
                }
            }
        }
        .padding(.horizontal, 16).padding(.vertical, 12)
    }

    var controls: some View {
        VStack(alignment: .leading, spacing: 10) {
            Button(action: { model.setLaunchAtLogin(!model.launchAtLogin) }) {
                HStack(spacing: 8) {
                    ZStack {
                        Rectangle().stroke(Theme.dim, lineWidth: 1).frame(width: 12, height: 12)
                        if model.launchAtLogin { Rectangle().fill(Theme.fg).frame(width: 6, height: 6) }
                    }
                    tagText("LAUNCH AT LOGIN")
                    Spacer()
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if !model.loginNote.isEmpty {
                Text(model.loginNote).font(Theme.mono(9)).foregroundColor(Theme.warn)
            }

            Button(action: { model.setDitherDisabled(!model.ditherDisabled) }) {
                HStack(spacing: 8) {
                    ZStack {
                        Rectangle().stroke(Theme.dim, lineWidth: 1).frame(width: 12, height: 12)
                        if model.ditherDisabled { Rectangle().fill(Theme.fg).frame(width: 6, height: 6) }
                    }
                    tagText("DISABLE DITHERING")
                    Spacer()
                    Text("EXPERIMENTAL").font(Theme.mono(8)).foregroundColor(Theme.dim)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            Button(action: { model.setDimCursor(!model.dimCursor) }) {
                HStack(spacing: 8) {
                    ZStack {
                        Rectangle().stroke(Theme.dim, lineWidth: 1).frame(width: 12, height: 12)
                        if model.dimCursor { Rectangle().fill(Theme.fg).frame(width: 6, height: 6) }
                    }
                    tagText("DIM CURSOR TOO")
                    Spacer()
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    tagText("FLICKER-FREE UP TO")
                    Spacer()
                    Button(action: { model.setHandoffAbove(0.5) }) { Text("50%") }
                        .buttonStyle(LineButton(filled: abs(model.handoffAbove - 0.5) < 0.01))
                    Button(action: { model.setHandoffAbove(0.75) }) { Text("75%") }
                        .buttonStyle(LineButton(filled: abs(model.handoffAbove - 0.75) < 0.01))
                    Button(action: { model.setHandoffAbove(1.0) }) { Text("100%") }
                        .buttonStyle(LineButton(filled: model.handoffAbove >= 0.999))
                }
                if model.aboveHandoff {
                    Text("ABOVE THIS: STOCK DIMMING, SAVES POWER")
                        .font(Theme.mono(8)).foregroundColor(Theme.dim)
                }
            }

            HStack(spacing: 6) {
                tagText("POP-UP")
                Spacer()
                Button(action: { model.setPopupStyle(0) }) { Text("MACOS") }
                    .buttonStyle(LineButton(filled: model.popupStyle == 0))
                Button(action: { model.setPopupStyle(1) }) { Text("PILL") }
                    .buttonStyle(LineButton(filled: model.popupStyle == 1))
                Button(action: { model.setPopupStyle(2) }) { Text("ORIGINAL") }
                    .buttonStyle(LineButton(filled: model.popupStyle == 2))
            }

            if LidLogo.available {
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 8) {
                        tagText("APPLE LOGO")
                        Spacer()
                        Button(action: { model.setLogoManual(false) }) { Text("FOLLOW SCREEN") }
                            .buttonStyle(LineButton(filled: !model.logoManual))
                        Button(action: { model.setLogoManual(true) }) { Text("MANUAL") }
                            .buttonStyle(LineButton(filled: model.logoManual))
                    }
                    if model.logoManual {
                        HStack {
                            tagText("LOGO BRIGHTNESS")
                            Spacer()
                            Text(model.logoLevel <= 0.001 ? "OFF" : String(format: "%.0f%%", model.logoLevel * 100.0))
                                .font(Theme.mono(10, .semibold)).foregroundColor(Theme.fg)
                        }
                        SegmentGauge(value: Binding(get: { model.logoLevel }, set: { model.setLogoLevel($0) }))
                    }
                }
            }

            HStack(spacing: 8) {
                Button(action: { model.setMeshDimming(!model.meshDimming) }) {
                    HStack(spacing: 8) {
                        ZStack {
                            Rectangle().stroke(Theme.dim, lineWidth: 1).frame(width: 12, height: 12)
                            if model.meshDimming { Rectangle().fill(Theme.fg).frame(width: 6, height: 6) }
                        }
                        tagText("MESH DIMMING")
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                Button(action: { showMeshHelp = true }) {
                    Text("?").font(Theme.mono(9, .bold)).foregroundColor(Theme.dim)
                        .frame(width: 14, height: 14)
                        .overlay(Circle().stroke(Theme.line, lineWidth: 1))
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                Spacer()
                Text("EXPERIMENTAL").font(Theme.mono(8)).foregroundColor(Theme.dim)
            }

            if model.meshDimming && model.meshUnavailable {
                Text("Mesh needs the built-in display at its default resolution. Using normal dimming for now.")
                    .font(Theme.mono(9)).foregroundColor(Theme.warn)
                    .fixedSize(horizontal: false, vertical: true)
            }

            HStack(spacing: 10) {
                Button(action: { model.togglePause() }) { Text(model.active ? "PAUSE" : "RESUME") }
                    .buttonStyle(LineButton(filled: !model.active))
                Button(action: { NSApp.terminate(nil) }) { Text("QUIT") }
                    .buttonStyle(LineButton())
            }
        }
        .padding(16)
    }
}

// MARK: - Flicker test window

// MARK: - EDR peak patch

/// A Metal-backed view that fills itself with a solid colour whose value may exceed 1.0, using the
/// display's extended dynamic range. value == 1.0 is SDR reference white; value == the current HDR
/// headroom targets the panel's peak. The system's automatic brightness limiter may hold a large
/// bright area below the absolute peak, which is normal and protects the panel. Used by the flicker
/// test's EDR CHECK to place a peak patch next to ordinary SDR white.
final class EDRPatch: NSView {
    private let device = MTLCreateSystemDefaultDevice()
    private var queue: MTLCommandQueue?
    var value: CGFloat = 1.0 { didSet { if value != oldValue { render() } } }

    override func makeBackingLayer() -> CALayer {
        let l = CAMetalLayer()
        l.device = device
        l.pixelFormat = .rgba16Float                               // float framebuffer carries values > 1.0
        l.framebufferOnly = true
        l.wantsExtendedDynamicRangeContent = true
        l.colorspace = CGColorSpace(name: CGColorSpace.extendedLinearSRGB)
        l.isOpaque = true
        return l
    }
    private var metalLayer: CAMetalLayer? { layer as? CAMetalLayer }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        queue = device?.makeCommandQueue()
    }
    required init?(coder: NSCoder) {
        super.init(coder: coder)
        wantsLayer = true
        queue = device?.makeCommandQueue()
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        updateSize()
    }
    override func layout() {
        super.layout()
        updateSize()
    }

    private func updateSize() {
        guard let metalLayer = metalLayer else { return }
        let scale = window?.backingScaleFactor ?? 2.0
        metalLayer.contentsScale = scale
        let size = CGSize(width: max(1, bounds.width * scale), height: max(1, bounds.height * scale))
        if metalLayer.drawableSize != size { metalLayer.drawableSize = size }
        render()
    }

    func render() {
        guard let metalLayer = metalLayer, let queue = queue,
              metalLayer.drawableSize.width >= 1, metalLayer.drawableSize.height >= 1,
              let drawable = metalLayer.nextDrawable(),
              let cmd = queue.makeCommandBuffer() else { return }
        let v = Double(max(0.0, value))
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = drawable.texture
        pass.colorAttachments[0].loadAction = .clear
        pass.colorAttachments[0].storeAction = .store
        pass.colorAttachments[0].clearColor = MTLClearColor(red: v, green: v, blue: v, alpha: 1.0)
        if let enc = cmd.makeRenderCommandEncoder(descriptor: pass) { enc.endEncoding() }
        cmd.present(drawable)
        cmd.commit()
    }
}

struct EDRPatchView: NSViewRepresentable {
    var value: CGFloat
    func makeNSView(context: Context) -> EDRPatch {
        let v = EDRPatch(frame: .zero)
        v.value = value
        return v
    }
    func updateNSView(_ nsView: EDRPatch, context: Context) {
        if abs(nsView.value - value) > 0.0001 { nsView.value = value }
    }
}

struct TestView: View {
    @ObservedObject var model: Dimmer

    func step(_ number: String, _ text: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Text(number).font(Theme.mono(10, .semibold)).foregroundColor(Theme.dim)
            Text(text).font(Theme.mono(11)).foregroundColor(Theme.fg)
        }
    }

    func calButton(_ title: String, _ steps: [Int], _ low: Double, _ high: Double) -> some View {
        Button(action: { if model.calRunning { model.stopProof() } else { model.startCalibration(steps: steps, low: low, high: high) } }) {
            Text(model.calRunning ? "STOP" : title)
        }
        .buttonStyle(LineButton(filled: model.calRunning))
        .disabled(model.proofRunning || model.edrCheck)
    }

    var caption: String {
        switch model.testSide {
        case 0: return "A: macOS dims the panel itself to this level."
        default: return "B: panel held at maximum, picture dimmed to the same level by lookup table."
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 14) {
                HStack {
                    Text("FLICKER TEST").font(Theme.mono(13, .bold)).tracking(3.0).foregroundColor(Theme.fg)
                    Spacer()
                    tagText("BOTH SIDES AT ABOUT \(model.nitsText(model.testNits)) NITS")
                }
                VStack(alignment: .leading, spacing: 5) {
                    step("01", "Use a camera app with manual control. Shutter 1/2000 s, fixed ISO, 25 or 50 fps.")
                    step("02", "Prop the phone still, the white area filling the frame, bright but not clipped.")
                    step("03", "Set the test level, start recording, then run the A/B sequence below. For MATCH BRIGHTNESS use 1/48 s at 24 fps.")
                    step("04", "Dark rolling bars mean the light is pulsing. tools/flicker_clip.py measures how much.")
                }
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        tagText("TEST LEVEL")
                        Spacer()
                        Text(String(format: "STEP %.2g OF 16", model.testPosition * 16.0))
                            .font(Theme.mono(10, .semibold)).foregroundColor(Theme.fg)
                        tagText("DRAG OR USE BRIGHTNESS KEYS")
                    }
                    SegmentGauge(value: Binding(get: { model.testPosition }, set: { model.setTestPosition($0) }))
                }
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        tagText("SHADOW DETAIL, SIDE B AND EVERYDAY USE")
                        Spacer()
                        Text(String(format: "%.0f%%", model.shadowDetail * 100.0))
                            .font(Theme.mono(10, .semibold)).foregroundColor(Theme.fg)
                        tagText("0 = EXACT LIGHT   100 = MOST DETAIL")
                    }
                    SegmentGauge(value: Binding(get: { model.shadowDetail }, set: { model.setShadowDetail($0) }))
                }
                HStack(spacing: 10) {
                    Button(action: { model.setTestSide(0) }) { Text("A  STOCK DIMMING") }
                        .buttonStyle(LineButton(filled: model.testSide == 0))
                        .disabled(model.proofRunning || model.calRunning || model.edrCheck)
                    Button(action: { model.setTestSide(1) }) { Text("B  STEADYDIM") }
                        .buttonStyle(LineButton(filled: model.testSide == 1))
                        .disabled(model.proofRunning || model.calRunning || model.edrCheck)
                    Button(action: { if model.proofRunning { model.stopProof() } else { model.startProof() } }) {
                        Text(model.proofRunning ? "STOP SEQUENCE" : "RUN A/B SEQUENCE, 29 S")
                    }
                    .buttonStyle(LineButton(filled: model.proofRunning))
                    .disabled(model.calRunning || model.edrCheck)
                    Button(action: { NSApp.keyWindow?.performClose(nil) }) { Text("DONE") }
                        .buttonStyle(LineButton())
                        .frame(width: 110)
                }
                HStack(spacing: 10) {
                    tagText(model.calibrated ? "MATCH BRIGHTNESS, 36 S EACH  (MEASURED CURVE IN USE)" : "MATCH BRIGHTNESS, 36 S EACH  (NOT MEASURED YET)")
                        .frame(width: 330, alignment: .leading)
                    calButton("STEPS 1 TO 4", [1, 2, 3, 4], 0.0008, 0.06)
                    calButton("STEPS 5 TO 8", [5, 6, 7, 8], 0.015, 0.75)
                    calButton("STEPS 9 TO 12", [9, 10, 11, 12], 0.15, 1.0)
                    Button(action: { model.fieldGrey.toggle() }) { Text(model.fieldGrey ? "FIELD: GREY" : "FIELD: WHITE") }
                        .buttonStyle(LineButton(filled: model.fieldGrey))
                        .disabled(model.proofRunning || model.calRunning || model.edrCheck)
                        .frame(width: 130)
                }
                HStack(spacing: 10) {
                    tagText("STEADY-REGIME CHECK")
                    Button(action: { model.setEDRCheck(!model.edrCheck) }) {
                        Text(model.edrCheck ? "EDR CHECK: ON" : "EDR CHECK: SDR vs PEAK")
                    }
                    .buttonStyle(LineButton(filled: model.edrCheck))
                    .disabled(model.proofRunning || model.calRunning)
                    .frame(width: 230)
                    Text("Film the split at 1/2000 s. If both halves band the same, SDR white at 100% is already steady.")
                        .font(Theme.mono(10)).foregroundColor(Theme.dim)
                    Spacer()
                }
                HStack(spacing: 12) {
                    tagText("NOW SHOWING")
                    Text(model.proofBlank ? "SWITCHING" : (model.calRunning ? model.calLabel : (model.testSide == 0 ? "A  STOCK DIMMING" : "B  STEADYDIM")))
                        .font(Theme.mono(20, .bold))
                        .foregroundColor(model.proofBlank ? Theme.dim : (model.testSide == 0 ? Theme.warn : Theme.ok))
                    Spacer()
                }
                HStack(spacing: 6) {
                    Circle().fill(model.testSide == 1 ? Theme.ok : Theme.warn).frame(width: 6, height: 6)
                    Text(caption).font(Theme.mono(11, .medium)).foregroundColor(Theme.fg)
                }
                HStack(spacing: 18) {
                    HStack(spacing: 6) {
                        tagText("PANEL DRIVE LEVEL")
                        Text(String(format: "%.0f NITS", model.panelLevel)).font(Theme.mono(11, .semibold)).foregroundColor(Theme.fg)
                    }
                    HStack(spacing: 6) {
                        tagText("MAX WHITE")
                        Text(String(format: "%.0f NITS", model.maxNits)).font(Theme.mono(11, .semibold)).foregroundColor(Theme.fg)
                    }
                    HStack(spacing: 6) {
                        tagText("HDR HEADROOM")
                        Text(String(format: "%.2fx", model.headroomNow)).font(Theme.mono(11, .semibold)).foregroundColor(Theme.fg)
                    }
                    Spacer()
                }
            }
            .padding(20)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Theme.bg)

            if model.edrCheck {
                // SDR reference white on the left, an EDR patch at the panel's peak on the right.
                HStack(spacing: 0) {
                    ZStack(alignment: .bottomLeading) {
                        Color.white
                        Text("SDR WHITE  1.00x").font(Theme.mono(11, .semibold)).foregroundColor(.black).padding(10)
                    }
                    ZStack(alignment: .bottomLeading) {
                        EDRPatchView(value: CGFloat(model.headroomNow))
                        Text(String(format: "EDR PEAK  %.2fx", model.headroomNow)).font(Theme.mono(11, .semibold)).foregroundColor(.black).padding(10)
                    }
                }
            } else {
                HStack(spacing: 0) {
                    Rectangle().fill(model.proofBlank ? Color.black : (model.fieldGrey ? Color(.sRGB, white: 0.5, opacity: 1.0) : Color.white))   // for the camera
                    ToneChart()                                                       // for the eye
                }
            }
        }
    }
}

/// Grey ramps and colour swatches, so tone and colour can be compared between the sides.
struct ToneChart: View {
    func gray(_ v: Double) -> Color {
        return Color(.sRGB, red: v, green: v, blue: v, opacity: 1.0)
    }

    func ramp(_ values: [Double]) -> some View {
        HStack(spacing: 0) {
            ForEach(values.indices, id: \.self) { i in gray(values[i]) }
        }
    }

    func swatches(_ k: Double) -> some View {
        HStack(spacing: 0) {
            Color(.sRGB, red: k, green: 0, blue: 0, opacity: 1.0)
            Color(.sRGB, red: 0, green: k, blue: 0, opacity: 1.0)
            Color(.sRGB, red: 0, green: 0, blue: k, opacity: 1.0)
            Color(.sRGB, red: k, green: k, blue: 0, opacity: 1.0)
            Color(.sRGB, red: 0, green: k, blue: k, opacity: 1.0)
            Color(.sRGB, red: k, green: 0, blue: k, opacity: 1.0)
            Color(.sRGB, red: k, green: k * 0.72, blue: k * 0.60, opacity: 1.0)
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            ramp((0...16).map { Double($0) / 16.0 })       // black to white
            ramp((0...16).map { Double($0) / 100.0 })      // near black: 0 to 16 percent
            swatches(1.0)
            swatches(0.6)
            swatches(0.35)
            swatches(0.18)
            LinearGradient(gradient: Gradient(colors: [gray(0.0), gray(1.0)]), startPoint: .leading, endPoint: .trailing)
        }
        .background(Color.black)
    }
}

// MARK: - Brightness overlay

/// macOS never sees the brightness keys while SteadyDim is active, so its own overlay does not
/// appear. This is a small stand-in shown under the menu bar for a moment after each key press.
struct HUDView: View {
    let level: Double
    let label: String
    var body: some View {
        HStack(spacing: 12) {
            Image(nsImage: gaugeImage(level: level, active: true))
                .renderingMode(.template)
                .foregroundColor(Theme.fg)
            HStack(spacing: 2) {
                ForEach(0..<16, id: \.self) { i in
                    Rectangle().fill(Double(i) < level * 16.0 - 0.01 ? Theme.fg : Theme.line).frame(width: 8, height: 10)
                }
            }
            Text(label).font(Theme.mono(11, .semibold)).foregroundColor(Theme.fg).frame(width: 76, alignment: .trailing)
        }
        .padding(.horizontal, 16).padding(.vertical, 12)
        .background(Theme.bg)
        .overlay(Rectangle().stroke(Theme.line, lineWidth: 1))
    }
}

final class HUD {
    var panel: NSPanel?
    var generation = 0

    func show(level: Double, label: String, on screen: NSScreen?) {
        generation += 1
        let shown = generation
        let view = NSHostingView(rootView: HUDView(level: level, label: label))
        let size = view.fittingSize
        if panel == nil {
            let p = NSPanel(contentRect: NSRect(origin: .zero, size: size), styleMask: [.borderless, .nonactivatingPanel],
                            backing: .buffered, defer: false)
            p.isOpaque = false
            p.backgroundColor = NSColor.clear
            p.hasShadow = true
            p.level = .statusBar
            p.ignoresMouseEvents = true
            p.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle, .fullScreenAuxiliary]
            p.isReleasedWhenClosed = false
            panel = p
        }
        guard let p = panel else { return }
        p.contentView = view
        let area = (screen ?? NSScreen.main)?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        p.setFrame(NSRect(x: area.midX - size.width / 2, y: area.maxY - size.height - 10, width: size.width, height: size.height),
                   display: true)
        p.alphaValue = 1.0
        p.orderFrontRegardless()
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.3) { [weak self] in
            guard let me = self, me.generation == shown, let panel = me.panel else { return }
            NSAnimationContext.runAnimationGroup({ context in
                context.duration = 0.25
                panel.animator().alphaValue = 0.0
            }, completionHandler: {
                if me.generation == shown { panel.orderOut(nil) }
            })
        }
    }
}

// MARK: - Island pill pop-up
//
// A black capsule that grows out of the camera housing at the top of the built-in display,
// shows the level for a moment and shrinks back into it. It is drawn by SteadyDim (macOS does
// not let apps use the real island pop-up), so it only looks like part of the island.

final class PillState: ObservableObject {
    @Published var level: Double = 0.5
    @Published var open = false
}

struct PillView: View {
    @ObservedObject var state: PillState
    static let openSize = CGSize(width: 176, height: 32)
    static let closedSize = CGSize(width: 60, height: 32)
    var body: some View {
        let size = state.open ? PillView.openSize : PillView.closedSize
        ZStack {
            Capsule().fill(Color.black)
            HStack(spacing: 8) {
                Image(systemName: "sun.max.fill").font(.system(size: 11, weight: .semibold)).foregroundColor(.white)
                GeometryReader { g in
                    ZStack(alignment: .leading) {
                        Capsule().fill(Color.white.opacity(0.22))
                        Capsule().fill(Color.white).frame(width: max(0, g.size.width * CGFloat(state.level)))
                    }
                }
                .frame(height: 4)
                Text(String(format: "%.0f", state.level * 100.0))
                    .font(.system(size: 10, weight: .semibold).monospacedDigit()).foregroundColor(.white)
                    .frame(width: 20, alignment: .trailing)
            }
            .padding(.horizontal, 12)
            .opacity(state.open ? 1 : 0)
        }
        .frame(width: size.width, height: size.height)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .opacity(state.open ? 1 : 0)
        .animation(.spring(response: 0.32, dampingFraction: 0.78), value: state.open)
        .animation(.easeOut(duration: 0.12), value: state.level)
    }
}

final class PillHUD {
    var panel: NSPanel?
    let state = PillState()
    var generation = 0

    func show(level: Double, on screen: NSScreen?) {
        generation += 1
        let shown = generation
        guard let scr = screen ?? NSScreen.main else { return }
        let w = PillView.openSize.width + 40, h = PillView.openSize.height + 10
        if panel == nil {
            let p = NSPanel(contentRect: NSRect(x: 0, y: 0, width: w, height: h), styleMask: [.borderless, .nonactivatingPanel],
                            backing: .buffered, defer: false)
            p.isOpaque = false
            p.backgroundColor = .clear
            p.hasShadow = false
            p.level = NSWindow.Level(rawValue: Int(CGShieldingWindowLevel()) - 1)   // above the menu bar
            p.ignoresMouseEvents = true
            p.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle, .fullScreenAuxiliary]
            p.isReleasedWhenClosed = false
            p.contentView = NSHostingView(rootView: PillView(state: state))
            panel = p
        }
        guard let p = panel else { return }
        let f = scr.frame
        // Gap from the top edge of the screen; tweak with `defaults write local.steadydim pillTop -float N`.
        let d = UserDefaults.standard
        let top = d.object(forKey: "pillTop") != nil ? CGFloat(d.double(forKey: "pillTop")) : 43
        p.setFrame(NSRect(x: f.midX - w / 2, y: f.maxY - h - top, width: w, height: h), display: false)
        p.orderFrontRegardless()
        state.level = level
        state.open = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.4) { [weak self] in
            guard let me = self, me.generation == shown else { return }
            me.state.open = false
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.45) {
                if me.generation == shown { me.panel?.orderOut(nil) }
            }
        }
    }
}

// MARK: - Native brightness pop-up
//
// macOS never sees the brightness keys while SteadyDim is in charge, so its own pop-up (the
// one that appears in the Dynamic Island) would not appear. SteadyDim asks the system's
// on-screen display service for that same pop-up, so it looks and fades exactly like stock.
// OSDManager is private (external-display brightness tools use it too); if it is missing,
// the small stand-in HUD above is used instead.

@objc protocol OSDManagerShape {
    func showImage(_ image: Int64, onDisplayID display: CGDirectDisplayID, priority: UInt32,
                   msecUntilFade: UInt32, filledChiclets: UInt32, totalChiclets: UInt32, locked: Bool)
}

enum NativeOSD {
    static let manager: AnyObject? = {
        guard dlopen("/System/Library/PrivateFrameworks/OSD.framework/OSD", RTLD_NOW) != nil,
              let cls = NSClassFromString("OSDManager") as? NSObject.Type,
              cls.responds(to: NSSelectorFromString("sharedManager")) else { return nil }
        return cls.perform(NSSelectorFromString("sharedManager"))?.takeUnretainedValue()
    }()

    /// Show the stock brightness pop-up with `level` (0...1) as 16 segments. Returns false if unavailable.
    static func showBrightness(_ level: Double, display: CGDirectDisplayID) -> Bool {
        guard let m = manager,
              m.responds(to: NSSelectorFromString("showImage:onDisplayID:priority:msecUntilFade:filledChiclets:totalChiclets:locked:"))
        else { return false }
        // The extra-dim levels below stock's first step still show one segment, so "on" never looks "off".
        let filled = level <= 0.0005 ? 0 : max(1, Int((level * 16.0).rounded()))
        unsafeBitCast(m, to: OSDManagerShape.self).showImage(1, onDisplayID: display, priority: 0x1f4, msecUntilFade: 1000,
                                                             filledChiclets: UInt32(filled), totalChiclets: 16, locked: false)
        return true
    }
}

// MARK: - Icons

func gaugeImage(level: Double, active: Bool) -> NSImage {
    let image = NSImage(size: NSSize(width: 18, height: 18), flipped: false) { rect in
        let ring = rect.insetBy(dx: 2.0, dy: 2.0)
        NSColor.black.setStroke()
        NSColor.black.setFill()
        if active {
            let inner = ring.insetBy(dx: 2.25, dy: 2.25)
            NSGraphicsContext.saveGraphicsState()
            NSBezierPath(ovalIn: inner).addClip()
            let h = inner.height * CGFloat(min(1.0, max(0.08, level)))
            NSBezierPath(rect: NSRect(x: inner.minX, y: inner.minY, width: inner.width, height: h)).fill()
            NSGraphicsContext.restoreGraphicsState()
        } else {
            let slash = NSBezierPath()
            slash.move(to: NSPoint(x: ring.minX + 3.5, y: ring.minY + 3.5))
            slash.line(to: NSPoint(x: ring.maxX - 3.5, y: ring.maxY - 3.5))
            slash.lineWidth = 1.4
            slash.stroke()
        }
        let circle = NSBezierPath(ovalIn: ring)
        circle.lineWidth = 1.4
        circle.stroke()
        return true
    }
    image.isTemplate = true
    return image
}

func drawAppIcon(in rect: NSRect) {
    let s = rect.width
    let plate = rect.insetBy(dx: s * 0.098, dy: s * 0.098)
    let platePath = NSBezierPath(roundedRect: plate, xRadius: s * 0.18, yRadius: s * 0.18)
    let top = NSColor(calibratedRed: 0.10, green: 0.11, blue: 0.12, alpha: 1)
    let bottom = NSColor(calibratedRed: 0.02, green: 0.022, blue: 0.026, alpha: 1)
    NSGradient(starting: bottom, ending: top)?.draw(in: platePath, angle: 90)
    NSColor(calibratedWhite: 1.0, alpha: 0.14).setStroke()
    platePath.lineWidth = max(1, s * 0.006)
    platePath.stroke()

    let light = NSColor(calibratedRed: 0.93, green: 0.935, blue: 0.94, alpha: 1)
    let d = s * 0.40
    let ring = NSRect(x: rect.midX - d / 2, y: rect.midY - d / 2 + s * 0.055, width: d, height: d)
    let inner = ring.insetBy(dx: s * 0.045, dy: s * 0.045)
    NSGraphicsContext.saveGraphicsState()
    NSBezierPath(ovalIn: inner).addClip()
    light.setFill()
    NSBezierPath(rect: NSRect(x: inner.minX, y: inner.minY, width: inner.width, height: inner.height * 0.62)).fill()
    NSGraphicsContext.restoreGraphicsState()
    let circle = NSBezierPath(ovalIn: ring)
    circle.lineWidth = s * 0.026
    light.setStroke()
    circle.stroke()

    // segment scale under the ring, echoing the gauge in the panel
    let count = 14
    let total = s * 0.46
    let gap = s * 0.010
    let w = (total - gap * CGFloat(count - 1)) / CGFloat(count)
    let y = ring.minY - s * 0.115
    for i in 0..<count {
        let x = rect.midX - total / 2 + CGFloat(i) * (w + gap)
        (i < 9 ? light : NSColor(calibratedWhite: 1.0, alpha: 0.20)).setFill()
        NSBezierPath(rect: NSRect(x: x, y: y, width: w, height: s * 0.038)).fill()
    }
}

func iconPNG(pixels: Int) -> Data? {
    guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: pixels, pixelsHigh: pixels,
                                     bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                     colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0) else { return nil }
    rep.size = NSSize(width: pixels, height: pixels)
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    drawAppIcon(in: NSRect(x: 0, y: 0, width: pixels, height: pixels))
    NSGraphicsContext.restoreGraphicsState()
    return rep.representation(using: .png, properties: [:])
}

func renderIconSet(to directory: String) -> Bool {
    let dir = URL(fileURLWithPath: directory)
    do { try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true) } catch { return false }
    let entries: [(String, Int)] = [
        ("icon_16x16.png", 16), ("icon_16x16@2x.png", 32),
        ("icon_32x32.png", 32), ("icon_32x32@2x.png", 64),
        ("icon_128x128.png", 128), ("icon_128x128@2x.png", 256),
        ("icon_256x256.png", 256), ("icon_256x256@2x.png", 512),
        ("icon_512x512.png", 512), ("icon_512x512@2x.png", 1024)
    ]
    for (name, px) in entries {
        guard let data = iconPNG(pixels: px) else { return false }
        do { try data.write(to: dir.appendingPathComponent(name)) } catch { return false }
    }
    return true
}

// MARK: - App delegate

final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate {
    let model = Dimmer.shared
    var statusItem: NSStatusItem!
    let popover = NSPopover()
    var hosting: NSHostingController<PanelView>!
    var testWindow: NSWindow?
    let hud = HUD()
    let pill = PillHUD()

    func applicationDidFinishLaunching(_ notification: Notification) {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        if let button = statusItem.button {
            button.target = self
            button.action = #selector(togglePopover(_:))
        }
        hosting = NSHostingController(rootView: PanelView(model: model))
        hosting.sizingOptions = [.preferredContentSize]      // rows come and go; let the popover follow
        popover.behavior = .transient
        popover.appearance = NSAppearance(named: .darkAqua)
        popover.contentViewController = hosting

        model.onChange = { [weak self] in self?.updateIcon() }
        model.onOpenTest = { [weak self] in self?.openTest() }
        model.onKeyStep = { [weak self] in
            guard let me = self else { return }
            let screen = gDisplay != 0 ? builtinScreen(gDisplay) : nil
            if me.model.popupStyle == 1 { me.pill.show(level: me.model.level, on: screen); return }
            if me.model.popupStyle == 0,
               NativeOSD.showBrightness(me.model.level, display: gDisplay != 0 ? gDisplay : CGMainDisplayID()) { return }
            let text = me.model.nits <= 0.0 ? "OFF" : "\(me.model.nitsLabel) NITS"
            me.hud.show(level: me.model.level, label: text, on: gDisplay != 0 ? builtinScreen(gDisplay) : nil)
        }
        model.start()
        updateIcon()
    }

    func applicationWillTerminate(_ notification: Notification) {
        restoreEverything()
    }

    func updateIcon() {
        statusItem.button?.image = gaugeImage(level: model.level, active: model.active)
        statusItem.button?.toolTip = model.active
            ? "SteadyDim: \(model.nitsLabel) nits (\(model.percent)%)"
            : "SteadyDim: paused"
    }

    @objc func togglePopover(_ sender: Any?) {
        if popover.isShown {
            popover.performClose(sender)
            return
        }
        guard let button = statusItem.button else { return }
        model.refreshLogin()
        model.refreshAutoBrightness()
        popover.contentSize = hosting.view.fittingSize
        popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
        NSApp.activate(ignoringOtherApps: true)
    }

    func openTest() {
        popover.performClose(nil)
        if testWindow == nil {
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1160, height: 860),
                                  styleMask: [.titled, .closable, .miniaturizable, .resizable],
                                  backing: .buffered, defer: false)
            window.title = "SteadyDim Flicker Test"
            window.isReleasedWhenClosed = false
            window.delegate = self
            window.appearance = NSAppearance(named: .darkAqua)
            window.contentView = NSHostingView(rootView: TestView(model: model))
            window.center()
            testWindow = window
        }
        model.beginTest()
        testWindow?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    func windowWillClose(_ notification: Notification) {
        model.endTest()
    }
}

// MARK: - Entry point

if CommandLine.arguments.count > 2 && CommandLine.arguments[1] == "--render-icon" {
    exit(renderIconSet(to: CommandLine.arguments[2]) ? 0 : 1)
}

if let bundleID = Bundle.main.bundleIdentifier,
   NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).count > 1 {
    exit(0)      // already running
}

// Ctrl-C and `pkill` (the build script uses it) arrive as signals. Handle them on the main
// queue, where it is safe to talk to the display, and hand back to stock before exiting.
signal(SIGINT, SIG_IGN)
signal(SIGTERM, SIG_IGN)
let interruptSource = DispatchSource.makeSignalSource(signal: SIGINT, queue: .main)
interruptSource.setEventHandler { restoreEverything(); exit(0) }
interruptSource.resume()
let terminateSource = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
terminateSource.setEventHandler { restoreEverything(); exit(0) }
terminateSource.resume()

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
