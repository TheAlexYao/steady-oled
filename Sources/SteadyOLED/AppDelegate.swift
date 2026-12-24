import AppKit
import Combine
import SteadyOLEDCore
import SwiftUI

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    let controller: DimmerController
    private let statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
    private let popover = NSPopover()
    private let hud = HUD()
    private var subscriptions: Set<AnyCancellable> = []

    override init() {
        let bridge = DisplayBridge()
        controller = DimmerController(hardware: bridge,
                                      surfaces: ScreenSurfaces(panelPixelSize: { bridge.panelPixelSize() }),
                                      recovery: RecoveryGuard(), keys: EventTap(),
                                      requestDisplaySleep: DisplaySleep.request)
        super.init()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        statusItem.button?.target = self
        statusItem.button?.action = #selector(togglePopover(_:))

        let hosting = NSHostingController(rootView: PanelView(controller: controller))
        hosting.sizingOptions = .preferredContentSize       // rows come and go; let the popover follow
        popover.behavior = .transient
        popover.appearance = NSAppearance(named: .darkAqua)
        popover.contentViewController = hosting

        controller.onKeyStep = { [weak self] in self?.showHUD() }
        controller.onSleepDisplays = { [weak self] in self?.closePopoverNow() }
        // objectWillChange fires before the values change, so read them on the next pass.
        controller.objectWillChange.receive(on: DispatchQueue.main)
            .sink { [weak self] in MainActor.assumeIsolated { self?.updateStatusItem() } }
            .store(in: &subscriptions)
        controller.start()
        updateStatusItem()
    }

    func applicationWillTerminate(_ notification: Notification) {
        controller.shutDown()
    }

    private func updateStatusItem() {
        let isHolding = controller.state == .active || (controller.state == .conflict && controller.panelDrive != .stock)
        statusItem.button?.image = Icons.menuBarGauge(level: controller.level, isHolding: isHolding)
        let detail = isHolding ? "\(Format.level(controller.level)), about \(Format.nits(controller.estimatedNits)) nits"
                               : controller.state.label.lowercased()
        statusItem.button?.toolTip = "SteadyOLED: \(detail)"
        statusItem.button?.setAccessibilityLabel("SteadyOLED: \(detail)")
    }

    private func showHUD() {
        guard let display = controller.engagedDisplay else { return }
        let isOff = controller.level <= BrightnessLevel.off
        hud.show(level: controller.level, label: isOff ? "OFF" : "\(Format.nits(controller.estimatedNits)) NITS", on: display)
    }

    /// Without the fade, which would freeze halfway while the panel is handed back.
    private func closePopoverNow() {
        popover.animates = false
        popover.close()
        popover.animates = true
    }

    @objc private func togglePopover(_ sender: Any?) {
        if popover.isShown { return popover.performClose(sender) }
        guard let button = statusItem.button else { return }
        controller.refreshLoginItem()
        popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
        NSApp.activate(ignoringOtherApps: true)
    }
}
