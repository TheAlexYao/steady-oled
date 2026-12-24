import SteadyOLEDCore
import SwiftUI

// MARK: - Look

enum Theme {
    static let background = Color(red: 0.035, green: 0.039, blue: 0.043)
    static let line = Color(red: 0.17, green: 0.18, blue: 0.19)
    static let text = Color(red: 0.92, green: 0.925, blue: 0.93)
    static let secondary = Color(red: 0.56, green: 0.58, blue: 0.60)
    static let good = Color(red: 0.60, green: 0.88, blue: 0.56)
    static let accent = Color(red: 0.36, green: 0.86, blue: 0.74)
    static let warning = Color(red: 0.96, green: 0.72, blue: 0.26)

    static func mono(_ size: CGFloat, _ weight: Font.Weight = .regular) -> Font {
        .system(size: size, weight: weight, design: .monospaced)
    }
}

enum Format {
    static func percent(_ level: Double) -> String { "\(Int((level * 100).rounded()))%" }
    static func level(_ level: Double) -> String { level <= BrightnessLevel.off ? "OFF" : percent(level) }
    static func nits(_ value: Double) -> String { value <= 0 ? "0" : String(format: value < 10 ? "%.1f" : "%.0f", value) }
}

extension DimmerState {
    var label: String {
        switch self {
        case .active: return "ACTIVE"
        case .paused: return "PAUSED"
        case .waitingForDisplay: return "WAITING"
        case .restoring: return "RESTORING"
        case .conflict: return "CONFLICT"
        case .unavailable: return "UNAVAILABLE"
        }
    }

    var color: Color {
        switch self {
        case .active: return Theme.good
        case .conflict, .unavailable: return Theme.warning
        case .paused, .waitingForDisplay, .restoring: return Theme.secondary
        }
    }
}

private struct Tag: View {
    let text: String
    init(_ text: String) { self.text = text }
    var body: some View {
        Text(text).font(Theme.mono(9, .medium)).tracking(1.4).foregroundColor(Theme.secondary)
    }
}

private struct Hairline: View {
    var body: some View { Rectangle().fill(Theme.line).frame(height: 1) }
}

private struct LineButton: ButtonStyle {
    var filled = false
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(Theme.mono(10, .semibold))
            .foregroundColor(filled ? Theme.background : Theme.text)
            .frame(maxWidth: .infinity)
            .padding(.vertical, 9)
            .background(filled ? Theme.text : .clear)
            .overlay(Rectangle().strokeBorder(filled ? Theme.text : Theme.line, lineWidth: 1))
            .opacity(configuration.isPressed ? 0.6 : 1)
            .contentShape(Rectangle())
    }
}

/// A text button for one-off actions inside a row or notice.
private struct InlineButton: View {
    let title: String
    let action: () -> Void
    var body: some View {
        Button(action: action) {
            Text(title).font(Theme.mono(10, .semibold)).foregroundColor(Theme.warning).underline()
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

private struct SquareCheckbox: ToggleStyle {
    func makeBody(configuration: Configuration) -> some View {
        Button { configuration.isOn.toggle() } label: {
            HStack(spacing: 8) {
                ZStack {
                    Rectangle().strokeBorder(configuration.isOn ? Theme.text : Theme.secondary, lineWidth: 1)
                    if configuration.isOn { Rectangle().fill(Theme.text).padding(3) }
                }
                .frame(width: 12, height: 12)
                configuration.label
                Spacer(minLength: 0)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(configuration.isOn ? .isSelected : [])
        .accessibilityValue(configuration.isOn ? "On" : "Off")
    }
}

// MARK: - Brightness dial

struct BrightnessDial: View {
    let level: Double
    let nits: String
    let isEnabled: Bool
    let onChange: (Double) -> Void

    private let size: CGFloat = 172
    private let stroke: CGFloat = 12
    /// Where the pointer last was on the scale. Nil between drags.
    @State private var dragLevel: Double?

    var body: some View {
        ZStack {
            arc(to: 1).stroke(Theme.line, style: strokeStyle)
            if level > BrightnessLevel.off {
                arc(to: level).stroke(
                    AngularGradient(colors: [Theme.good, Theme.accent], center: .center,
                                    startAngle: .degrees(DialMath.angle(for: 0)), endAngle: .degrees(DialMath.angle(for: 1))),
                    style: strokeStyle)
            }
            Circle().fill(Theme.text)
                .frame(width: stroke + 7, height: stroke + 7)
                .overlay(Circle().stroke(Theme.background, lineWidth: 3))
                .offset(knobOffset)
            VStack(spacing: 2) {
                Text(Format.level(level)).font(Theme.mono(36, .light)).foregroundColor(Theme.text)
                HStack(spacing: 5) {
                    Text(nits).font(Theme.mono(12, .semibold)).foregroundColor(Theme.good)
                    Tag("EST. NITS")
                }
            }
        }
        .frame(width: size, height: size)
        .contentShape(Rectangle())
        .gesture(DragGesture(minimumDistance: 0)
            .onChanged { drag in
                guard let new = DialMath.level(dx: drag.location.x - size / 2, dy: drag.location.y - size / 2,
                                               previous: dragLevel) else { return }
                dragLevel = new
                onChange(new)
            }
            .onEnded { _ in dragLevel = nil })
        .opacity(isEnabled ? 1 : 0.35)
        .disabled(!isEnabled)
        .accessibilityElement()
        .accessibilityLabel("Brightness")
        .accessibilityValue("\(Format.level(level)), about \(nits) nits")
        .accessibilityAdjustableAction { direction in
            onChange(BrightnessLevel.step(from: level, direction: direction == .increment ? 1 : -1, fine: false))
        }
    }

    private var strokeStyle: StrokeStyle { StrokeStyle(lineWidth: stroke, lineCap: .round) }

    private func arc(to level: Double) -> some Shape {
        Circle().inset(by: stroke / 2 + 4)
            .trim(from: 0, to: level * DialMath.sweep / 360)
            .rotation(.degrees(DialMath.startAngle))
    }

    private var knobOffset: CGSize {
        let radius = size / 2 - stroke / 2 - 4
        let angle = DialMath.angle(for: level) * .pi / 180
        return CGSize(width: radius * cos(angle), height: radius * sin(angle))
    }
}

// MARK: - Panel

struct PanelView: View {
    @ObservedObject var controller: DimmerController
    @State private var showsHelp = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if showsHelp {
                HelpView { showsHelp = false }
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
        .background(Theme.background)
        .environment(\.colorScheme, .dark)
    }

    private var isHolding: Bool { controller.panelDrive != .stock }

    // MARK: Header

    private var header: some View {
        HStack(spacing: 8) {
            Text("STEADYOLED").font(Theme.mono(12, .bold)).tracking(3).foregroundColor(Theme.text)
            Spacer()
            Button { showsHelp = true } label: {
                Text("?").font(Theme.mono(11, .bold)).foregroundColor(Theme.secondary)
                    .frame(width: 18, height: 18)
                    .overlay(Circle().strokeBorder(Theme.line, lineWidth: 1))
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Help")
            badge
        }
        .padding(.horizontal, 16).padding(.vertical, 14)
    }

    private var badge: some View {
        let state = controller.state
        let filled = state == .active || state == .conflict || state == .unavailable
        return Text(state.label)
            .font(Theme.mono(9, .semibold)).tracking(1.4)
            .foregroundColor(filled ? Theme.background : state.color)
            .padding(.horizontal, 7).padding(.vertical, 3)
            .background(filled ? state.color : .clear)
            .overlay(Rectangle().strokeBorder(filled ? state.color : Theme.line, lineWidth: 1))
            .accessibilityLabel("Status: \(state.label.lowercased())")
    }

    // MARK: Output

    private var output: some View {
        VStack(spacing: 14) {
            BrightnessDial(level: controller.level, nits: Format.nits(controller.estimatedNits),
                           isEnabled: isHolding, onChange: controller.setLevel)
                .padding(.bottom, -16)       // the dial is open at the bottom
            modePicker
            if controller.mode == .gamma { shadowDetail }
            if controller.mode == .mesh {
                message(controller.meshFellBack
                    ? "Mesh needs the built-in display at its native resolution. Using the overlay for now."
                    : "Experimental. Text loses some sharpness, most at low brightness.",
                        color: controller.meshFellBack ? Theme.warning : Theme.secondary)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.horizontal, 16).padding(.top, 18).padding(.bottom, 16)
    }

    private var modePicker: some View {
        HStack(spacing: 0) {
            ForEach(DimmingMode.allCases, id: \.self) { mode in
                let selected = controller.mode == mode
                Button { controller.setMode(mode) } label: {
                    Text(mode.rawValue.uppercased())
                        .font(Theme.mono(10, .semibold)).tracking(1)
                        .foregroundColor(selected ? Theme.background : Theme.secondary)
                        .frame(maxWidth: .infinity).padding(.vertical, 7)
                        .background(selected ? Theme.text : .clear)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("\(mode.rawValue.capitalized) dimming")
                .accessibilityAddTraits(selected ? .isSelected : [])
            }
        }
        .overlay(Rectangle().strokeBorder(Theme.line, lineWidth: 1))
    }

    private var shadowDetail: some View {
        HStack(spacing: 10) {
            Tag("SHADOW DETAIL").fixedSize()
            Slider(value: Binding(get: { controller.shadowDetail }, set: { controller.setShadowDetail($0) }))
                .controlSize(.mini).tint(Theme.secondary)
                .accessibilityLabel("Shadow detail")
            Text(Format.percent(controller.shadowDetail)).font(Theme.mono(9, .medium)).foregroundColor(Theme.secondary)
                .frame(width: 30, alignment: .trailing)
        }
        .help("Low values keep exact light ratios. High values keep dark tones apart.")
    }

    // MARK: Status

    private var status: some View {
        VStack(alignment: .leading, spacing: 9) {
            row("BUILT-IN PROLED", displayStatus.text, displayStatus.color)
            row("PANEL DRIVE", driveStatus.text, driveStatus.color)
            row("AUTO-BRIGHTNESS", autoBrightnessStatus.text, autoBrightnessStatus.color)
            if controller.keyCapture {
                row("KEY CAPTURE", "ON", Theme.good)
            } else {
                HStack {
                    Tag("KEY CAPTURE")
                    Spacer()
                    InlineButton(title: "GRANT ACCESS", action: controller.requestKeyAccess)
                }
            }
            if let notice = controller.stateNotice {
                noticeView(notice)
            } else if controller.state == .waitingForDisplay {
                Tag("WAITING FOR BUILT-IN DISPLAY")
            }
            if let notice = controller.autoBrightnessNotice { noticeView(notice) }
            if controller.ditherFailed {
                message("Dithering could not be changed on the built-in display.", color: Theme.warning)
            }
            if controller.helperMissing {
                message("The crash helper is not running. After a crash, settings are restored the next time SteadyOLED opens.",
                        color: Theme.warning)
            }
        }
        .padding(.horizontal, 16).padding(.vertical, 12)
    }

    private func row(_ title: String, _ value: String, _ color: Color) -> some View {
        HStack(spacing: 6) {
            Tag(title)
            Spacer()
            Circle().fill(color).frame(width: 6, height: 6)
            Text(value).font(Theme.mono(10, .semibold)).foregroundColor(Theme.text)
        }
        .accessibilityElement(children: .combine)
    }

    private func noticeView(_ notice: Notice) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            message(notice.text, color: Theme.warning)
            switch notice.action {
            case .retry: InlineButton(title: "RETRY", action: controller.retry)
            case .openDisplaySettings: InlineButton(title: "OPEN DISPLAY SETTINGS", action: controller.openDisplaySettings)
            case nil: EmptyView()
            }
        }
    }

    private func message(_ text: String, color: Color) -> some View {
        Text(text).font(Theme.mono(10)).foregroundColor(color).lineSpacing(2)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var displayStatus: (text: String, color: Color) {
        switch controller.state {
        case .active: return (controller.panelDrive == .off ? "BLACKOUT" : "DIMMED IN SOFTWARE", Theme.good)
        case .waitingForDisplay: return ("WAITING", Theme.secondary)
        case .restoring: return ("RESTORING", Theme.secondary)
        case .paused: return ("STOCK", Theme.secondary)
        case .conflict: return (isHolding ? "OVERLAY FALLBACK" : "STOCK", Theme.warning)
        case .unavailable: return ("NOT HELD", Theme.warning)
        }
    }

    private var driveStatus: (text: String, color: Color) {
        switch controller.panelDrive {
        case .held: return ("HELD AT 100%", Theme.good)
        case .raising: return ("RAISING", Theme.warning)
        case .off: return ("OFF (0 NITS)", Theme.good)
        case .stock: return ("MACOS CONTROL", Theme.secondary)
        }
    }

    private var autoBrightnessStatus: (text: String, color: Color) {
        switch controller.autoBrightness {
        case .unknown: return ("MACOS CONTROL", Theme.secondary)
        case .unsupported: return ("NOT AVAILABLE", Theme.secondary)
        case .off: return ("OFF", Theme.good)
        case .on: return ("ON", Theme.warning)
        case .suspended: return ("SUSPENDED", Theme.good)
        case .failed: return ("STILL ON", Theme.warning)
        }
    }

    // MARK: Controls

    private var controls: some View {
        VStack(alignment: .leading, spacing: 11) {
            toggle("SUSPEND AUTO-BRIGHTNESS", controller.suspendsAutoBrightness, { controller.setSuspendsAutoBrightness($0) })
                .help("Turned off only while SteadyOLED is active, then put back.")
            toggle("DISABLE DITHERING (BUILT-IN)", controller.disablesDither, { controller.setDisablesDither($0) }, note: "ADVANCED")
                .help("Stops the display pipeline alternating between nearby shades. May add banding.")
            toggle("LAUNCH AT LOGIN", controller.launchAtLogin, { controller.setLaunchAtLogin($0) })
            if let note = controller.loginNote { message(note, color: Theme.warning) }
            Button("SLEEP DISPLAYS", action: controller.sleepDisplays)
                .buttonStyle(LineButton())
                .help("Turns all displays off. On AC power the Mac stays awake and keeps working, "
                    + "unless your energy settings say otherwise. Move the mouse or press a key to wake them.")
                .padding(.top, 3)
            HStack(spacing: 10) {
                Button(controller.wantsActive ? "PAUSE" : "RESUME", action: controller.togglePause)
                    .buttonStyle(LineButton(filled: !controller.wantsActive))
                Button("QUIT & RESTORE") { NSApp.terminate(nil) }
                    .buttonStyle(LineButton())
            }
        }
        .padding(16)
    }

    private func toggle(_ title: String, _ isOn: Bool, _ change: @escaping @MainActor @Sendable (Bool) -> Void,
                        note: String? = nil) -> some View {
        Toggle(isOn: Binding(get: { isOn }, set: change)) {
            HStack {
                Tag(title).fixedSize()
                if let note {
                    Spacer(minLength: 4)
                    Text(note).font(Theme.mono(8)).foregroundColor(Theme.secondary)
                }
            }
        }
        .toggleStyle(SquareCheckbox())
    }
}

// MARK: - Help

struct HelpView: View {
    let onDone: () -> Void

    private let sections: [(String, String)] = [
        ("THE PROBLEM",
         "Below 100% brightness, Apple's PROLED XDR panel dims by pulsing its light. Notebookcheck measured about 240 Hz with roughly 56% modulation. Some people get eye strain or headaches from it."),
        ("WHAT STEADYOLED DOES",
         "It holds the built-in panel at 100% brightness, where white measured steady, and darkens the picture in software. External displays are left alone."),
        ("WHAT IT CANNOT PROMISE",
         "This reduces PWM flicker. It does not remove all of it. Community tests report some modulation on dark pixels even at 100%. If your eyes still hurt, trust them."),
        ("GAMMA",
         "Dims through the display's color table. Screenshots and recordings keep normal brightness. Dark gradients can show banding."),
        ("OVERLAY",
         "Dims with a black window over the built-in screen. Use it if another app fights over the color table. Some capture tools may record it."),
        ("MESH (EXPERIMENTAL)",
         "Switches some pixels fully off in a fine pattern so the rest stay driven hard. It needs the native resolution. Whether it helps has not been measured."),
        ("GETTING BACK TO NORMAL",
         "Pause, Quit and sleep put back your original brightness, color table, Auto-Brightness and dithering. If the app crashes, a small helper does the same."),
        ("CREDIT",
         "Built on ideas and code from SteadyDim by pjc-dev (github.com/pjc-dev/steadydim), used under the MIT License.")
    ]

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("ABOUT STEADYOLED").font(Theme.mono(12, .bold)).tracking(2).foregroundColor(Theme.text)
                Spacer()
                Button(action: onDone) {
                    Text("DONE").font(Theme.mono(10, .semibold)).foregroundColor(Theme.good).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .keyboardShortcut(.cancelAction)
            }
            .padding(.horizontal, 16).padding(.vertical, 14)
            Hairline()
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    ForEach(sections, id: \.0) { title, text in
                        VStack(alignment: .leading, spacing: 5) {
                            Text(title).font(Theme.mono(10, .bold)).tracking(1.4).foregroundColor(Theme.good)
                            Text(text).font(Theme.mono(11)).foregroundColor(Theme.text).lineSpacing(3)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }
                .padding(16)
            }
            .frame(height: 440)
        }
    }
}

// MARK: - Key press indicator

struct HUDView: View {
    let level: Double
    let label: String

    var body: some View {
        HStack(spacing: 12) {
            HStack(spacing: 2) {
                ForEach(0..<16, id: \.self) { step in
                    Rectangle().fill(Double(step) < level * 16 - 0.01 ? Theme.text : Theme.line)
                        .frame(width: 8, height: 10)
                }
            }
            Text(label).font(Theme.mono(11, .semibold)).foregroundColor(Theme.text)
                .frame(width: 72, alignment: .trailing)
        }
        .padding(.horizontal, 16).padding(.vertical, 12)
        .background(Theme.background)
        .overlay(Rectangle().strokeBorder(Theme.line, lineWidth: 1))
    }
}
