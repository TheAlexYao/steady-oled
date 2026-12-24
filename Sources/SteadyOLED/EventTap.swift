import AppKit
import ApplicationServices
import SteadyOLEDCore

@MainActor
protocol BrightnessKeyCapture: AnyObject {
    /// Called on the main queue, outside the tap callback.
    var onStep: ((_ direction: Int, _ fine: Bool) -> Void)? { get set }
    /// Keys are only taken while the panel is being held. Otherwise macOS keeps them.
    var capturing: Bool { get set }
    var isInstalled: Bool { get }
    /// Follows the Accessibility permission without ever prompting for it.
    func syncWithPermission()
    /// Only called from the GRANT ACCESS button.
    func requestPermission()
    func remove()
}

/// Intercepts the brightness keys so they move the software dimming instead of the panel.
@MainActor
final class EventTap: BrightnessKeyCapture {
    var onStep: ((_ direction: Int, _ fine: Bool) -> Void)?
    var capturing = false

    private var port: CFMachPort?
    private var source: CFRunLoopSource?

    var isInstalled: Bool { port != nil }

    func syncWithPermission() {
        if AXIsProcessTrusted() { install() } else { remove() }
    }

    func requestPermission() {
        // The value of kAXTrustedCheckOptionPrompt, which is not concurrency-safe to reference.
        _ = AXIsProcessTrustedWithOptions(["AXTrustedCheckOptionPrompt": true] as CFDictionary)
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
    }

    private func install() {
        guard port == nil else { return }
        let systemDefined = CGEventMask(1) << CGEventMask(NSEvent.EventType.systemDefined.rawValue)
        guard let tap = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap, options: .defaultTap,
                                          eventsOfInterest: systemDefined, callback: tapCallback,
                                          userInfo: Unmanaged.passUnretained(self).toOpaque()) else { return }
        let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)
        port = tap
        self.source = source
    }

    func remove() {
        guard let port else { return }
        CGEvent.tapEnable(tap: port, enable: false)
        if let source { CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes) }
        CFMachPortInvalidate(port)
        self.port = nil
        source = nil
    }

    /// Decides whether to swallow the event. Everything slow is handed to the main queue: macOS
    /// disables a tap that takes too long.
    fileprivate func handle(type: CGEventType, event: CGEvent) -> Bool {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if let port { CGEvent.tapEnable(tap: port, enable: true) }
            return false
        }
        // Control plus a brightness key is the stock shortcut for an external display.
        guard capturing, !event.flags.contains(.maskControl),
              type.rawValue == UInt32(NSEvent.EventType.systemDefined.rawValue),
              let systemEvent = NSEvent(cgEvent: event), systemEvent.subtype.rawValue == 8,   // NX_SUBTYPE_AUX_CONTROL_BUTTONS
              let key = BrightnessKey(data1: systemEvent.data1) else { return false }
        if key.isDown {
            let fine = event.flags.contains(.maskShift) && event.flags.contains(.maskAlternate)
            DispatchQueue.main.async { [weak self] in self?.onStep?(key.direction, fine) }
        }
        return true
    }
}

private func tapCallback(proxy: CGEventTapProxy, type: CGEventType, event: CGEvent,
                         context: UnsafeMutableRawPointer?) -> Unmanaged<CGEvent>? {
    guard let context else { return Unmanaged.passUnretained(event) }
    // The tap's source is on the main run loop, so this always runs on the main thread and neither
    // value leaves it.
    nonisolated(unsafe) let owner = context
    nonisolated(unsafe) let received = event
    let swallow = MainActor.assumeIsolated {
        Unmanaged<EventTap>.fromOpaque(owner).takeUnretainedValue().handle(type: type, event: received)
    }
    return swallow ? nil : Unmanaged.passUnretained(event)
}
