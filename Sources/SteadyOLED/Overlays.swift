import AppKit
import SteadyOLEDCore
import SwiftUI

/// The software dimming windows. They only ever exist on the built-in screen.
@MainActor
protocol BuiltinSurfaces: AnyObject {
    /// Shows the black overlay. False if the built-in screen cannot be found.
    func showOverlay(_ target: DimTarget, on display: UInt32) -> Bool
    /// Shows the mesh plus whatever dimming is left over. False if the screen is not at its native
    /// resolution, or that cannot be confirmed.
    func showMesh(_ target: DimTarget, on display: UInt32) -> Bool
    func hideAll()
    /// Moves the mesh on by one phase once a minute.
    func rotateMeshIfDue()
}

@MainActor
final class ScreenSurfaces: BuiltinSurfaces {
    private let overlay = DimOverlay()
    private let mesh = MeshOverlay()
    private let panelPixelSize: () -> PixelSize?

    init(panelPixelSize: @escaping () -> PixelSize?) {
        self.panelPixelSize = panelPixelSize
    }

    func showOverlay(_ target: DimTarget, on display: UInt32) -> Bool {
        guard let screen = BuiltinScreen.exact(display) else { return false }
        overlay.show(opacity: target.overlayOpacity, on: screen)
        mesh.hide()
        return true
    }

    func showMesh(_ target: DimTarget, on display: UInt32) -> Bool {
        guard let screen = BuiltinScreen.exact(display),
              let size = MeshMath.nativeSize(frameWidth: screen.frame.width, frameHeight: screen.frame.height,
                                             backingScale: screen.backingScaleFactor, panel: panelPixelSize())
        else { return false }
        guard let step = MeshMath.step(for: target.fraction) else {
            return showOverlay(target, on: display)      // too bright for even the densest mesh
        }
        guard mesh.show(step: step, size: size, on: screen) else { return false }
        let residual = DimTarget(fraction: MeshMath.residualFraction(for: target.fraction, step: step))
        overlay.show(opacity: residual.overlayOpacity, on: screen)
        return true
    }

    func hideAll() {
        overlay.hide()
        mesh.hide()
    }

    func rotateMeshIfDue() { mesh.rotateIfDue() }
}

@MainActor
private func makeCoverWindow(on screen: NSScreen) -> NSWindow {
    let window = NSWindow(contentRect: screen.frame, styleMask: .borderless, backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    window.isOpaque = false
    window.backgroundColor = .clear
    window.hasShadow = false
    window.ignoresMouseEvents = true
    window.level = .screenSaver
    window.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle, .fullScreenAuxiliary]
    window.sharingType = .none
    window.animationBehavior = .none
    window.hidesOnDeactivate = false
    return window
}

// MARK: - Dim overlay

/// A black, click-through window whose opacity dims the picture.
@MainActor
final class DimOverlay {
    private var window: NSWindow?

    func show(opacity: Double, on screen: NSScreen) {
        let opacity = min(DimTarget.maximumOverlayOpacity, max(0, opacity))
        let window = window ?? {
            let made = makeCoverWindow(on: screen)
            made.backgroundColor = .black
            made.alphaValue = 0
            return made
        }()
        self.window = window
        if window.frame != screen.frame { window.setFrame(screen.frame, display: false) }
        if abs(window.alphaValue - opacity) > 0.0005 { window.alphaValue = opacity }
        if !window.isVisible { window.orderFrontRegardless() }
    }

    /// Drops the window, so the next one is built for whatever the screen looks like then.
    func hide() {
        window?.orderOut(nil)
        window = nil
    }
}

// MARK: - Mesh overlay

/// A click-through window holding a mask drawn one to one on the panel's physical pixels.
@MainActor
final class MeshOverlay {
    private struct Mask: Equatable {
        let step: Int, phase: Int, size: PixelSize
    }

    private var window: NSWindow?
    private let layer = CALayer()
    private var shown: Mask?
    private var phase = 0
    private var rotatedAt = ProcessInfo.processInfo.systemUptime

    init() {
        layer.contentsGravity = .resize
        layer.magnificationFilter = .nearest
        layer.minificationFilter = .nearest
    }

    func show(step: Int, size: PixelSize, on screen: NSScreen) -> Bool {
        let window = window ?? {
            let made = makeCoverWindow(on: screen)
            let view = NSView(frame: NSRect(origin: .zero, size: screen.frame.size))
            view.layer = layer
            view.wantsLayer = true
            made.contentView = view
            return made
        }()
        self.window = window
        if window.frame != screen.frame { window.setFrame(screen.frame, display: false) }

        let mask = Mask(step: step, phase: phase, size: size)
        if mask != shown {
            guard let image = Self.image(for: mask) else {
                hide()
                return false
            }
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            layer.contentsScale = screen.backingScaleFactor
            layer.frame = NSRect(origin: .zero, size: screen.frame.size)
            layer.contents = image
            CATransaction.commit()
            shown = mask
        }
        if !window.isVisible { window.orderFrontRegardless() }
        return true
    }

    func hide() {
        window?.orderOut(nil)
        window = nil
        layer.contents = nil
        shown = nil
    }

    func rotateIfDue() {
        let now = ProcessInfo.processInfo.systemUptime
        guard let shown, let screen = window?.screen, now - rotatedAt >= MeshMath.rotationInterval else { return }
        rotatedAt = now
        phase = (phase + 1) % MeshMath.phaseCount
        _ = show(step: shown.step, size: shown.size, on: screen)
    }

    private static func image(for mask: Mask) -> CGImage? {
        let bytes = MeshMath.maskRGBA(step: mask.step, phase: mask.phase, size: mask.size)
        guard let provider = CGDataProvider(data: bytes as CFData) else { return nil }
        return CGImage(width: mask.size.width, height: mask.size.height, bitsPerComponent: 8, bitsPerPixel: 32,
                       bytesPerRow: mask.size.width * 4, space: CGColorSpaceCreateDeviceRGB(),
                       bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                       provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)
    }
}

// MARK: - Brightness HUD

/// macOS never sees an intercepted brightness key, so its own indicator does not appear.
@MainActor
final class HUD {
    private var panel: NSPanel?
    private var generation = 0

    func show(level: Double, label: String, on display: UInt32) {
        guard let screen = BuiltinScreen.exact(display) else { return }
        generation += 1
        let current = generation
        let view = NSHostingView(rootView: HUDView(level: level, label: label))
        let size = view.fittingSize
        let panel = panel ?? Self.makePanel()
        self.panel = panel
        panel.contentView = view
        let area = screen.visibleFrame
        panel.setFrame(NSRect(x: (area.midX - size.width / 2).rounded(), y: area.maxY - size.height - 10,
                              width: size.width, height: size.height), display: true)
        panel.alphaValue = 1
        panel.orderFrontRegardless()

        Task { [weak self] in
            try? await Task.sleep(nanoseconds: 1_300_000_000)
            guard let self, self.generation == current else { return }
            await NSAnimationContext.runAnimationGroup { context in
                context.duration = 0.25
                panel.animator().alphaValue = 0
            }
            if self.generation == current { panel.orderOut(nil) }
        }
    }

    private static func makePanel() -> NSPanel {
        let panel = NSPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel],
                            backing: .buffered, defer: false)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.level = .statusBar
        panel.ignoresMouseEvents = true
        panel.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle, .fullScreenAuxiliary]
        panel.isReleasedWhenClosed = false
        return panel
    }
}
