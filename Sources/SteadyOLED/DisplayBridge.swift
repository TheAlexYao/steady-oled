import AppKit
import CoreGraphics
import IOKit
import SteadyOLEDCore

/// Whether the built-in panel can be driven right now.
enum BuiltinStatus: Equatable {
    case ready(CGDirectDisplayID)
    /// Part of a mirror set. Pinning and overlays would leak onto the other display.
    case mirrored(CGDirectDisplayID)
    case asleep(CGDirectDisplayID)
    /// Lid closed, or there is no built-in display.
    case absent
}

/// Everything the controller needs to know about the display, on top of the settings it changes.
protocol BuiltinPanel: PanelHardware {
    func status() -> BuiltinStatus
    /// Luminance the display driver reports for the built-in panel.
    func panelNits() -> Double?
}

/// Talks to the real hardware. Every write first checks that its target is the built-in display.
final class DisplayBridge: BuiltinPanel {
    private let services = DisplayServices()

    // MARK: Lookup

    func status() -> BuiltinStatus {
        // The online list also holds mirrored displays, which the active list leaves out.
        var ids = [CGDirectDisplayID](repeating: 0, count: 32)
        var count: UInt32 = 0
        guard CGGetOnlineDisplayList(UInt32(ids.count), &ids, &count) == .success,
              let id = ids.prefix(Int(count)).first(where: { CGDisplayIsBuiltin($0) != 0 }) else { return .absent }
        if CGDisplayIsInMirrorSet(id) != 0 { return .mirrored(id) }
        if CGDisplayIsAsleep(id) != 0 { return .asleep(id) }
        return CGDisplayIsActive(id) != 0 ? .ready(id) : .absent
    }

    private func isBuiltin(_ display: UInt32) -> Bool {
        display != 0 && CGDisplayIsBuiltin(display) != 0
    }

    // MARK: Hardware brightness

    func brightness(of display: UInt32) -> Float? {
        guard isBuiltin(display), let read = services.getBrightness else { return nil }
        var value: Float = -1
        guard read(display, &value) == 0, value.isFinite, (0...1).contains(value) else { return nil }
        return value
    }

    func setBrightness(_ value: Float, of display: UInt32) -> Bool {
        guard isBuiltin(display), value.isFinite, let write = services.setBrightness else { return false }
        return write(display, min(1, max(0, value))) == 0
    }

    // MARK: Auto-Brightness

    func autoBrightness(of display: UInt32) -> Bool? {
        guard isBuiltin(display), let supported = services.hasAutoBrightness, supported(display),
              let read = services.autoBrightnessEnabled else { return nil }
        var enabled = false
        return read(display, &enabled) == 0 ? enabled : nil
    }

    func setAutoBrightness(_ enabled: Bool, of display: UInt32) -> Bool {
        guard autoBrightness(of: display) != nil, let write = services.enableAutoBrightness,
              write(display, enabled) == 0 else { return false }
        return autoBrightness(of: display) == enabled
    }

    // MARK: Transfer tables

    func gammaTables(of display: UInt32) -> GammaTables? {
        guard isBuiltin(display) else { return nil }
        let capacity = CGDisplayGammaTableCapacity(display)
        guard GammaTables.sampleRange.contains(Int(capacity)) else { return nil }
        var red = [CGGammaValue](repeating: 0, count: Int(capacity))
        var green = red, blue = red
        var count: UInt32 = 0
        guard CGGetDisplayTransferByTable(display, capacity, &red, &green, &blue, &count) == .success,
              count <= capacity else { return nil }
        let used = Int(count)
        return GammaTables(red: Array(red.prefix(used)), green: Array(green.prefix(used)), blue: Array(blue.prefix(used)))
    }

    func setGammaTables(_ tables: GammaTables, of display: UInt32) -> Bool {
        guard isBuiltin(display) else { return false }
        return CGSetDisplayTransferByTable(display, UInt32(tables.sampleCount),
                                           tables.red, tables.green, tables.blue) == .success
    }

    // MARK: Display driver (IOMobileFramebuffer)

    /// Runs `body` on the built-in panel's framebuffer. Externals are "dispext0", "dispext1" and so
    /// on. Anything other than exactly one "disp0" match is ambiguous, so nothing is touched.
    private func withBuiltinFramebuffer<T>(_ body: (io_registry_entry_t) -> T?) -> T? {
        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("IOMobileFramebufferAP"),
                                           &iterator) == KERN_SUCCESS else { return nil }
        defer { IOObjectRelease(iterator) }

        var matches: [io_registry_entry_t] = []
        defer { matches.forEach { IOObjectRelease($0) } }
        while case let service = IOIteratorNext(iterator), service != 0 {
            let name = property(service, "IONameMatched") as? String ?? ""
            let external = property(service, "external") as? Bool ?? false
            if name.hasPrefix("disp0") && !external { matches.append(service) } else { IOObjectRelease(service) }
        }
        guard matches.count == 1 else { return nil }
        return body(matches[0])
    }

    private func property(_ entry: io_registry_entry_t, _ key: String) -> Any? {
        IORegistryEntryCreateCFProperty(entry, key as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue()
    }

    func dither() -> Bool? {
        withBuiltinFramebuffer { property($0, "enableDither") as? Bool }
    }

    func setDither(_ enabled: Bool) -> Bool {
        withBuiltinFramebuffer { node -> Bool? in
            guard property(node, "enableDither") is Bool,
                  IORegistryEntrySetCFProperty(node, "enableDither" as CFString,
                                               enabled ? kCFBooleanTrue : kCFBooleanFalse) == KERN_SUCCESS
            else { return false }
            return property(node, "enableDither") as? Bool == enabled
        } ?? false
    }

    func panelNits() -> Double? {
        withBuiltinFramebuffer { node in
            // 16.16 fixed point.
            (property(node, "IOMFBBrightnessLevel") as? NSNumber).map { $0.doubleValue / 65536 }
        }
    }

    func panelPixelSize() -> PixelSize? {
        withBuiltinFramebuffer { node in
            guard let width = (property(node, "DisplayWidth") as? NSNumber)?.intValue,
                  let height = (property(node, "DisplayHeight") as? NSNumber)?.intValue,
                  width > 0, height > 0 else { return nil }
            return PixelSize(width: width, height: height)
        }
    }
}

// MARK: - Private framework

/// DisplayServices.framework, looked up at runtime. A missing symbol disables that feature.
private struct DisplayServices {
    typealias GetBrightness = @convention(c) (CGDirectDisplayID, UnsafeMutablePointer<Float>) -> Int32
    typealias SetBrightness = @convention(c) (CGDirectDisplayID, Float) -> Int32
    typealias HasAutoBrightness = @convention(c) (CGDirectDisplayID) -> Bool
    typealias AutoBrightnessEnabled = @convention(c) (CGDirectDisplayID, UnsafeMutablePointer<Bool>) -> Int32
    typealias EnableAutoBrightness = @convention(c) (CGDirectDisplayID, Bool) -> Int32

    let getBrightness: GetBrightness?
    let setBrightness: SetBrightness?
    let hasAutoBrightness: HasAutoBrightness?
    let autoBrightnessEnabled: AutoBrightnessEnabled?
    let enableAutoBrightness: EnableAutoBrightness?

    init() {
        let handle = dlopen("/System/Library/PrivateFrameworks/DisplayServices.framework/DisplayServices", RTLD_NOW)
        func symbol<T>(_ name: String, _ type: T.Type) -> T? {
            guard let handle, let address = dlsym(handle, name) else { return nil }
            return unsafeBitCast(address, to: type)
        }
        getBrightness = symbol("DisplayServicesGetBrightness", GetBrightness.self)
        setBrightness = symbol("DisplayServicesSetBrightness", SetBrightness.self)
        hasAutoBrightness = symbol("DisplayServicesHasAmbientLightCompensation", HasAutoBrightness.self)
        autoBrightnessEnabled = symbol("DisplayServicesAmbientLightCompensationEnabled", AutoBrightnessEnabled.self)
        enableAutoBrightness = symbol("DisplayServicesEnableAmbientLightCompensation", EnableAutoBrightness.self)
    }
}

// MARK: - Screen lookup

@MainActor
enum BuiltinScreen {
    /// The NSScreen that is exactly this built-in display. There is no fallback to another screen.
    static func exact(_ id: CGDirectDisplayID) -> NSScreen? {
        guard id != 0, CGDisplayIsBuiltin(id) != 0 else { return nil }
        return NSScreen.screens.first {
            ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value == id
        }
    }
}

// MARK: - Display sleep

enum DisplaySleep {
    /// Turns all displays off in the background. Needs no special rights. The Mac itself keeps running.
    static func request() {
        DispatchQueue.global(qos: .userInitiated).async {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/pmset")
            process.arguments = ["displaysleepnow"]
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            do {
                try process.run()
                process.waitUntilExit()
                if process.terminationStatus != 0 { NSLog("pmset displaysleepnow failed: \(process.terminationStatus)") }
            } catch {
                NSLog("pmset could not be started: \(error.localizedDescription)")
            }
        }
    }
}

// MARK: - CoreBrightness diagnostics

enum BrightnessDiagnostics {
    /// Reads the panel's own brightness curve in the background. Nil if the tool is missing, slow or
    /// reports something implausible.
    static func readCurve() async -> BrightnessCurve? {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .utility).async { continuation.resume(returning: readCurveBlocking()) }
        }
    }

    private static func readCurveBlocking() -> BrightnessCurve? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/libexec/corebrightnessdiag")
        process.arguments = ["status-info"]
        let output = Pipe()
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        guard (try? process.run()) != nil else { return nil }

        let pid = process.processIdentifier
        let timeout = DispatchWorkItem { kill(pid, SIGKILL) }
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 5, execute: timeout)
        let data = output.fileHandleForReading.readDataToEndOfFile()
        timeout.cancel()
        process.waitUntilExit()
        return process.terminationStatus == 0 ? BrightnessCurve(diagnosticsPlist: data) : nil
    }
}

/// Changes on every boot. Tells whether a recovery journal is from before a restart.
enum BootSession {
    static let current: String = {
        var size = 0
        guard sysctlbyname("kern.bootsessionuuid", nil, &size, nil, 0) == 0, size > 0 else { return "unknown" }
        var buffer = [UInt8](repeating: 0, count: size)
        guard sysctlbyname("kern.bootsessionuuid", &buffer, &size, nil, 0) == 0 else { return "unknown" }
        return String(decoding: buffer.prefix { $0 != 0 }, as: UTF8.self)
    }()
}
