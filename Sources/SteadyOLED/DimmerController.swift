import AppKit
import ServiceManagement
import SteadyOLEDCore

enum DimmingMode: String, CaseIterable {
    case gamma, overlay, mesh
}

enum DimmerState: Equatable {
    /// Panel held at 100%, software dimming verified. Or held at 0% while the level is off.
    case active
    case paused
    /// The built-in display is closed, asleep, mirrored or belongs to another user session.
    case waitingForDisplay
    /// Handing the display back to macOS.
    case restoring
    /// Something else keeps changing the color table or the panel brightness.
    case conflict
    /// A setting could not be read, written or restored. Nothing is being held.
    case unavailable
}

enum PanelDrive {
    case held, raising, stock
    /// Held at 0%, so the panel gives off no light. The Mac and everything on it keep running.
    case off
}

enum AutoBrightnessStatus { case unknown, unsupported, off, on, suspended, failed }

struct Notice: Equatable, Identifiable {
    enum Action { case retry, openDisplaySettings }
    let text: String
    var action: Action?
    var id: String { text }
}

/// Holds the built-in panel at 100% and dims it in software.
///
/// Two rules shape this class. Originals are captured once, before anything changes, and kept until
/// they are fully restored. And the panel is only ever bright while software dimming is in place:
/// dim first and raise second, lower first and release second.
///
/// The one exception to 100% is `BrightnessLevel.off`, which only the brightness keys can reach. It
/// lasts only while the display is held and the keys are captured, so there is always a way back.
///
/// Transitions are async. Each one takes a new `epoch`; when a later event starts another, the older
/// one stops at its next suspension point. Sleep, logout and signals use the blocking `releaseNow()`.
@MainActor
final class DimmerController: ObservableObject {
    // Settings
    @Published private(set) var level: Double
    @Published private(set) var mode: DimmingMode
    @Published private(set) var shadowDetail: Double
    @Published private(set) var suspendsAutoBrightness: Bool
    @Published private(set) var disablesDither: Bool

    // Status
    @Published private(set) var state: DimmerState = .waitingForDisplay
    @Published private(set) var panelDrive: PanelDrive = .stock
    @Published private(set) var autoBrightness: AutoBrightnessStatus = .unknown
    @Published private(set) var stateNotice: Notice?
    @Published private(set) var meshFellBack = false
    @Published private(set) var ditherFailed = false
    @Published private(set) var helperMissing = false
    @Published private(set) var keyCapture = false
    @Published private(set) var launchAtLogin = false
    @Published private(set) var loginNote: String?
    @Published private(set) var maxNits = 600.0
    @Published private(set) var wantsActive = true

    var onKeyStep: (() -> Void)?
    /// Runs before the displays go off, so the open panel is not still there when they come back.
    var onSleepDisplays: (() -> Void)?
    /// How long to stay released while macOS turns the displays off. If they never go off, holding
    /// starts again after this.
    var displaySleepGrace: TimeInterval = 2

    // Collaborators
    private let hardware: BuiltinPanel
    private let surfaces: BuiltinSurfaces
    private let recovery: RecoveryGuarding
    private let defaults: UserDefaults
    private let pause: @MainActor (TimeInterval) async -> Void
    private let settle: (TimeInterval) -> Void
    private let keys: BrightnessKeyCapture
    private let requestDisplaySleep: @MainActor () -> Void

    // Activation
    private(set) var snapshot: RecoverySnapshot?
    private(set) var engagedDisplay: UInt32? {
        didSet {
            keys.capturing = engagedDisplay != nil
            // The keys go back to macOS here, so the next activation has to start with a visible picture.
            if engagedDisplay == nil, isOff { level = BrightnessLevel.minimum }
        }
    }
    private var epoch = 0
    private var runningTransition: Int?
    private var restoreAttempts = 0
    /// The panel could not be confirmed down, so a failed release left the software dimming in place.
    private var dimmingKept = false
    /// Set when holding the display failed. Blocks another attempt until the user retries or the Mac wakes.
    private var stopped: (state: DimmerState, notice: Notice)?
    private var hasSavedLevel: Bool

    // Environment
    private var systemAwake = true
    private var sessionActive = true
    private var shuttingDown = false
    /// Set between asking macOS to turn the displays off and hearing that it did.
    private var displaySleepDeadline: TimeInterval?
    private var screenLayout = ""
    private var timer: Timer?
    private var activity: NSObjectProtocol?

    // Dimming
    @Published private var curve = BrightnessCurve.stock
    private var baselineGeneration = 0
    private var gammaKey: GammaCacheKey?
    private var gammaConflict = false
    private var whiteReading = (nits: 0.0, count: 0)

    private var gammaBudget = RetryBudget(limit: 3, window: 300)
    private var pinBudget = RetryBudget(limit: 4, window: 120)
    private var autoBrightnessBudget = RetryBudget(limit: 2, window: .infinity)
    private var helperBudget = RetryBudget(limit: 3, window: 300)

    private static let maximumRestoreAttempts = 5
    private static let heldThreshold: Float = 0.995

    init(hardware: BuiltinPanel, surfaces: BuiltinSurfaces, recovery: RecoveryGuarding,
         keys: BrightnessKeyCapture, defaults: UserDefaults = .standard,
         requestDisplaySleep: @escaping @MainActor () -> Void,
         pause: @escaping @MainActor (TimeInterval) async -> Void = { try? await Task.sleep(nanoseconds: UInt64($0 * 1e9)) },
         settle: @escaping (TimeInterval) -> Void = { Thread.sleep(forTimeInterval: $0) }) {
        self.hardware = hardware
        self.surfaces = surfaces
        self.recovery = recovery
        self.keys = keys
        self.defaults = defaults
        self.requestDisplaySleep = requestDisplaySleep
        self.pause = pause
        self.settle = settle
        hasSavedLevel = defaults.object(forKey: "level") != nil
        level = BrightnessLevel.clamp(hasSavedLevel ? defaults.double(forKey: "level") : 1)
        mode = defaults.string(forKey: "mode").flatMap(DimmingMode.init) ?? .gamma
        shadowDetail = min(1, max(0, defaults.object(forKey: "shadowDetail") as? Double ?? 1))
        suspendsAutoBrightness = defaults.object(forKey: "suspendsAutoBrightness") as? Bool ?? true
        disablesDither = defaults.bool(forKey: "disablesDither")
        keys.onStep = { [weak self] direction, fine in self?.keyStep(direction: direction, fine: fine) }
    }

    // MARK: - Lifecycle

    func start() {
        // Without this, App Nap would stretch the checks below once nothing is on screen.
        activity = ProcessInfo.processInfo.beginActivity(options: .userInitiatedAllowingIdleSystemSleep,
                                                         reason: "Holding the built-in display steady")
        screenLayout = Self.currentScreenLayout()
        observeSystem()
        syncKeyCapture()
        refreshLoginItem()
        reconcile()

        let timer = Timer(timeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer

        Task { [weak self] in
            guard let curve = await BrightnessDiagnostics.readCurve(), let self else { return }
            self.curve = curve
            self.refreshDimming()
        }
    }

    /// Blocking hand-back for quit and signals. Whatever cannot be restored now is left to the helper.
    func shutDown() {
        guard !shuttingDown else { return }
        shuttingDown = true
        timer?.invalidate()
        releaseNow()
        if snapshot != nil { recovery.abandon() }
        keys.remove()
    }

    func observeSystem() {
        let workspace = NSWorkspace.shared.notificationCenter
        // No queue: these must finish before the system carries on, and AppKit posts them on main.
        func on(_ center: NotificationCenter, _ name: Notification.Name,
                _ body: @escaping @MainActor @Sendable (DimmerController) -> Void) {
            center.addObserver(forName: name, object: nil, queue: nil) { [weak self] _ in
                MainActor.assumeIsolated { if let self { body(self) } }
            }
        }
        on(workspace, NSWorkspace.willSleepNotification) { $0.systemWillSleep() }
        on(workspace, NSWorkspace.didWakeNotification) { $0.systemDidWake() }
        // The displays can sleep while the Mac stays awake. The panel must not wake up at 100%.
        on(workspace, NSWorkspace.screensDidSleepNotification) { $0.systemWillSleep() }
        on(workspace, NSWorkspace.screensDidWakeNotification) { $0.systemDidWake() }
        on(workspace, NSWorkspace.sessionDidResignActiveNotification) { $0.sessionDidResign() }
        on(workspace, NSWorkspace.sessionDidBecomeActiveNotification) { $0.sessionDidBecomeActive() }
        on(.default, NSApplication.didChangeScreenParametersNotification) { $0.screensDidChange() }
    }

    /// The Mac or just its displays.
    func systemWillSleep() {
        systemAwake = false
        releaseNow()
    }

    func systemDidWake() {
        systemAwake = true
        resetBudgets()
        // If the release before sleep did not go through, the dimming is still up. Leave it while checking.
        reconcile()
    }

    func sessionDidResign() {
        sessionActive = false
        releaseNow()
    }

    func sessionDidBecomeActive() {
        sessionActive = true
        resetBudgets()
        reconcile()
    }

    /// Also posted when HDR headroom moves, which happens whenever the panel brightness changes.
    func screensDidChange() {
        let layout = Self.currentScreenLayout()
        if layout != screenLayout {
            screenLayout = layout
            gammaBudget.reset()      // a real rearrangement resets the color table; not a conflict
        }
        tick()
    }

    private static func currentScreenLayout() -> String {
        NSScreen.screens.map { "\($0.frame)@\($0.backingScaleFactor)" }.joined(separator: "|")
    }

    private func resetBudgets() {
        gammaBudget.reset()
        pinBudget.reset()
        autoBrightnessBudget.reset()
        helperBudget.reset()
        gammaConflict = false
        restoreAttempts = 0
        stopped = nil
        displaySleepDeadline = nil
    }

    // MARK: - User actions

    func togglePause() {
        wantsActive.toggle()
        resetBudgets()
        reconcile()
    }

    func retry() {
        wantsActive = true
        resetBudgets()
        reconcile()
    }

    /// Turns all displays off and leaves the Mac running. Not a pause: waking them holds the panel again.
    func sleepDisplays() {
        guard !shuttingDown else { return }
        onSleepDisplays?()
        releaseNow()
        // The check once a second must not raise the panel again before the displays are off.
        displaySleepDeadline = now + displaySleepGrace
        requestDisplaySleep()
    }

    /// For the dial. Never turns the panel off, and turns it back on if it was.
    func setLevel(_ newLevel: Double) { apply(BrightnessLevel.clamp(newLevel)) }

    private var isOff: Bool { level <= BrightnessLevel.off }

    private func apply(_ newLevel: Double) {
        guard newLevel != level else { return }
        let wasOff = isOff
        level = newLevel
        hasSavedLevel = true
        defaults.set(max(BrightnessLevel.minimum, newLevel), forKey: "level")     // a launch is never black
        // Coming back from off, the dimming for the new level has to be in place before the panel is.
        guard refreshDimming(), let display = engagedDisplay else { return }
        if isOff { turnPanelOff(display) } else if wasOff { turnPanelOn(display) }
    }

    func setMode(_ newMode: DimmingMode) {
        guard newMode != mode else { return }
        mode = newMode
        defaults.set(newMode.rawValue, forKey: "mode")
        gammaConflict = false
        gammaBudget.reset()
        refreshDimming()
    }

    func setShadowDetail(_ value: Double) {
        shadowDetail = min(1, max(0, value))
        defaults.set(shadowDetail, forKey: "shadowDetail")
        refreshDimming()
    }

    func setSuspendsAutoBrightness(_ enabled: Bool) {
        suspendsAutoBrightness = enabled
        defaults.set(enabled, forKey: "suspendsAutoBrightness")
        autoBrightnessBudget.reset()
        guard let display = engagedDisplay else { return }
        if !enabled, let original = snapshot?.originalAutoBrightness, hardware.autoBrightness(of: display) != original {
            guard hardware.setAutoBrightness(original, of: display) else { return set(\.autoBrightness, .failed) }
        }
        holdAutoBrightness(on: display)
    }

    func setDisablesDither(_ disabled: Bool) {
        disablesDither = disabled
        defaults.set(disabled, forKey: "disablesDither")
        guard engagedDisplay != nil else { return }
        if disabled {
            holdDither()
        } else if let original = snapshot?.originalDither, hardware.dither() != original {
            set(\.ditherFailed, !hardware.setDither(original))
        } else {
            set(\.ditherFailed, false)
        }
    }

    func requestKeyAccess() { keys.requestPermission() }

    func openDisplaySettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.Displays-Settings.extension") {
            NSWorkspace.shared.open(url)
        }
    }

    private func keyStep(direction: Int, fine: Bool) {
        guard engagedDisplay != nil else { return }
        apply(BrightnessLevel.step(from: level, direction: direction, fine: fine, allowOff: keyCapture))
        onKeyStep?()
    }

    /// The software dimming stays at its lowest setting meanwhile, so nothing can light up brightly.
    private func turnPanelOff(_ display: UInt32) {
        guard hardware.setBrightness(0, of: display) else {
            level = BrightnessLevel.minimum      // still held at 100% and dimmed to this level
            return
        }
        set(\.panelDrive, .off)
    }

    /// Only called with the software dimming in place. If the panel needs longer, `monitor` follows up.
    private func turnPanelOn(_ display: UInt32) {
        set(\.panelDrive, .raising)
        guard hardware.setBrightness(1, of: display) else {
            return stopHolding(.unavailable, "macOS refused to change the panel brightness.")
        }
        if let now = hardware.brightness(of: display), now >= Self.heldThreshold { set(\.panelDrive, .held) }
    }

    // MARK: - Transitions

    private var shouldEngage: Bool {
        wantsActive && systemAwake && sessionActive && !shuttingDown && stopped == nil && !isDisplaySleepPending
    }

    private var isDisplaySleepPending: Bool { displaySleepDeadline.map { now < $0 } ?? false }

    private typealias Rest = (state: DimmerState, notice: Notice?)

    /// Where the app belongs while it is not holding the display.
    private var idle: Rest {
        if !wantsActive { return (.paused, nil) }
        if let stopped { return (stopped.state, stopped.notice) }
        return (.waitingForDisplay, nil)
    }

    /// Works out what should be happening now and moves there.
    private func reconcile() {
        guard !shuttingDown else { return }
        epoch += 1
        let ticket = epoch
        runningTransition = ticket
        Task {
            await transition(ticket)
            if runningTransition == ticket { runningTransition = nil }
        }
    }

    private func isCurrent(_ ticket: Int) -> Bool { ticket == epoch && !shuttingDown }

    private func transition(_ ticket: Int) async {
        guard isCurrent(ticket) else { return }
        let status = hardware.status()

        // Leftovers from a crashed run come first. Capturing originals now would record them instead
        // of the user's real settings.
        if snapshot == nil, !recoverStaleJournal(status) { return }

        guard shouldEngage else {
            await release(ticket, then: idle)
            return
        }
        switch status {
        case .ready(let display):
            if engagedDisplay == display { monitor(display) } else { await engage(display, ticket) }
        case .mirrored:
            await release(ticket, then: (.waitingForDisplay, Notice(
                text: "The built-in display is mirrored. SteadyOLED waits until mirroring is off.")))
        case .asleep:
            // Normally released already. If not, try now, and keep the dimming if the panel stays up.
            await release(ticket, then: idle)
        case .absent:
            waitForDisplay()
        }
    }

    /// For a display that is gone: its overlays would end up on another screen. Keeps the snapshot, the
    /// journal and the helper, because the originals still have to be restored once it is back.
    private func waitForDisplay() {
        engagedDisplay = nil
        dimmingKept = false
        surfaces.hideAll()
        rest(in: idle)
    }

    private func rest(in final: Rest) {
        set(\.panelDrive, dimmingKept ? .held : .stock)
        if snapshot == nil { set(\.autoBrightness, .unknown) }
        set(\.meshFellBack, false)
        set(\.stateNotice, final.notice)
        set(\.state, final.state)
    }

    // MARK: Engage

    private func engage(_ display: UInt32, _ ticket: Int) async {
        gammaKey = nil
        gammaConflict = false
        dimmingKept = false
        gammaBudget.reset()
        set(\.stateNotice, nil)
        set(\.panelDrive, .raising)

        if snapshot == nil {
            guard let captured = captureSnapshot(display) else {
                stopped = (.unavailable, Notice(
                    text: "The built-in display's brightness or color table cannot be read, so nothing was changed.",
                    action: .retry))
                return rest(in: idle)
            }
            snapshot = captured
            baselineGeneration += 1
            if !hasSavedLevel { level = BrightnessLevel.clamp(Double(captured.originalHardwareBrightness)) }
        }
        guard let activation = snapshot else { return }

        // Nothing may change until a crash could be undone.
        let armed = await recovery.arm(activation)
        guard canContinue(ticket, on: display) else { return }
        guard armed else {
            return await abandonEngage(ticket, display, .unavailable, "The crash recovery journal could not be written.")
        }
        set(\.helperMissing, !recovery.helperIsRunning)

        holdAutoBrightness(on: display)
        guard applyDimming(on: display) else {
            return await abandonEngage(ticket, display, .unavailable, "Software dimming could not be applied.")
        }
        if mode != .gamma || gammaConflict {
            await pause(0.06)        // give the window server a few frames to put the overlay up
            guard canContinue(ticket, on: display) else { return }
        }
        holdDither()

        // Everything above takes time. Look once more before the one step that can hurt.
        guard canContinue(ticket, on: display) else { return }
        guard hardware.setBrightness(1, of: display) else {
            return await abandonEngage(ticket, display, .unavailable, "macOS refused to change the panel brightness.")
        }
        var held = false
        for _ in 0..<15 {
            if let now = hardware.brightness(of: display), now >= Self.heldThreshold { held = true; break }
            await pause(0.1)
            guard canContinue(ticket, on: display) else { return }
        }
        guard held else {
            return await abandonEngage(ticket, display, .conflict, "The panel did not reach 100% brightness.")
        }
        engagedDisplay = display
        restoreAttempts = 0
        set(\.panelDrive, .held)
        refreshDimming()             // the dial may have moved while the panel was coming up
    }

    /// Checked after every suspension while engaging. The lid may have closed or mirroring started
    /// meanwhile. In that case a new transition undoes what was already changed.
    private func canContinue(_ ticket: Int, on display: UInt32) -> Bool {
        guard isCurrent(ticket) else { return false }
        guard hardware.status() == .ready(display) else {
            reconcile()
            return false
        }
        return true
    }

    private func captureSnapshot(_ display: UInt32) -> RecoverySnapshot? {
        guard let brightness = hardware.brightness(of: display),
              let gamma = hardware.gammaTables(of: display), gamma.isUsableBaseline else { return nil }
        // Only settings that are about to change are recorded. One that is already off stays off.
        let willSuspend = suspendsAutoBrightness && hardware.autoBrightness(of: display) == true
        let willDisableDither = disablesDither && hardware.dither() == true
        return RecoverySnapshot(bootSession: BootSession.current, displayID: display,
                                originalHardwareBrightness: brightness, originalGamma: gamma,
                                originalAutoBrightness: willSuspend ? true : nil,
                                originalDither: willDisableDither ? true : nil)
    }

    private func abandonEngage(_ ticket: Int, _ display: UInt32, _ newState: DimmerState, _ text: String) async {
        // The display going away mid-way is not a fault.
        guard canContinue(ticket, on: display) else { return }
        stopped = (newState, Notice(text: text, action: .retry))
        await release(ticket, then: idle)
    }

    private func publishEngagedState() {
        set(\.stateNotice, gammaConflict ? Notice(
            text: "LUT CONFLICT: another app keeps replacing the display's color table. Dimming with the overlay for now.",
            action: .retry) : nil)
        set(\.state, gammaConflict ? .conflict : .active)
    }

    // MARK: Release

    private func release(_ ticket: Int, then final: Rest) async {
        engagedDisplay = nil
        guard let snapshot, let display = displayForRestore() else {
            surfaces.hideAll()
            return rest(in: final)
        }
        set(\.state, .restoring)
        let lowered = PanelRestorer.lowerPanel(hardware, display: display, snapshot: snapshot)
        if lowered.needsSettling {
            await pause(PanelRestorer.settleTime)
            guard isCurrent(ticket) else { return }
        }
        let outcome = PanelRestorer.releaseSoftware(hardware, display: display, snapshot: snapshot, lowered: lowered,
                                                    sameBoot: true, hideOverlays: { surfaces.hideAll() })
        finishRelease(outcome, then: final)
    }

    /// The same sequence without suspending, for moments when the system will not wait for us.
    private func releaseNow() {
        epoch += 1
        runningTransition = nil
        engagedDisplay = nil
        guard let snapshot, let display = displayForRestore() else {
            surfaces.hideAll()
            return rest(in: idle)
        }
        let outcome = PanelRestorer.restore(hardware, display: display, snapshot: snapshot, sameBoot: true,
                                            settle: settle, hideOverlays: { surfaces.hideAll() })
        finishRelease(outcome, then: idle)
    }

    private func finishRelease(_ outcome: RestoreOutcome, then final: Rest) {
        dimmingKept = !outcome.dimmingReleased
        // It went away while it was being released.
        if dimmingKept, hardware.status() == .absent { return waitForDisplay() }
        guard outcome.isComplete, let done = snapshot else {
            restoreAttempts += 1
            return restoreFailed(outcome)
        }
        recovery.disarm(done.id)
        snapshot = nil
        gammaKey = nil
        restoreAttempts = 0
        set(\.ditherFailed, false)
        set(\.helperMissing, false)
        rest(in: final)
    }

    private func restoreFailed(_ outcome: RestoreOutcome) {
        // `tick()` retries while the state is still .restoring.
        let givingUp = restoreAttempts >= Self.maximumRestoreAttempts
        rest(in: givingUp ? (.unavailable, Notice(
            text: "Could not restore \(outcome.failedSettings.joined(separator: ", ")). Check Displays in System Settings.",
            action: .openDisplaySettings)) : (.restoring, nil))
    }

    private func displayForRestore() -> UInt32? {
        switch hardware.status() {
        case .ready(let id), .mirrored(let id), .asleep(let id): return id
        case .absent: return nil
        }
    }

    /// Returns true when there is nothing left over and a new activation may capture originals.
    private func recoverStaleJournal(_ status: BuiltinStatus) -> Bool {
        let display: UInt32
        switch status {
        case .ready(let id), .mirrored(let id): display = id
        case .asleep, .absent:
            waitForDisplay()
            return false
        }
        switch recovery.claimStaleSnapshot() {
        case .none:
            return true
        case .busy:
            rest(in: (.restoring, nil))
            return false
        case .found(let stale, let lock):
            defer { withExtendedLifetime(lock) {} }
            let outcome = PanelRestorer.restore(hardware, display: display, snapshot: stale,
                                                sameBoot: stale.bootSession == BootSession.current, settle: settle)
            if outcome.isComplete {
                recovery.disarm(stale.id)
                restoreAttempts = 0
                return true
            }
            restoreAttempts += 1
            restoreFailed(outcome)
            return false
        }
    }

    // MARK: - Watching the display

    func tick() {
        syncKeyCapture()
        guard !shuttingDown, runningTransition == nil else { return }

        if let display = engagedDisplay {
            guard hardware.status() == .ready(display) else { return reconcile() }
            monitor(display)
            return
        }
        // Not holding the display. See if something we were waiting for has changed.
        if restoreAttempts >= Self.maximumRestoreAttempts {
            // Given up. If the dimming was kept, take it out as soon as the user has turned the panel down.
            guard dimmingKept, let snapshot, let display = displayForRestore(),
                  PanelRestorer.isLowered(hardware, display: display, snapshot: snapshot) else { return }
        }
        let isReady: Bool, canRestore: Bool
        switch hardware.status() {
        case .ready: (isReady, canRestore) = (true, true)
        case .mirrored: (isReady, canRestore) = (false, true)
        case .asleep, .absent: (isReady, canRestore) = (false, false)
        }
        let canEngage = isReady && shouldEngage && state == .waitingForDisplay
        let canFinishRestoring = canRestore && (snapshot != nil || state == .restoring)
        if canEngage || canFinishRestoring { reconcile() }
    }

    /// Checks that everything is still the way it was left. Drift is corrected a few times, and then
    /// reported instead of fought.
    private func monitor(_ display: UInt32) {
        // Without the keys there would be no obvious way back from a black screen.
        if isOff, !keyCapture { return apply(BrightnessLevel.minimum) }
        holdAutoBrightness(on: display)

        guard let brightness = hardware.brightness(of: display) else {
            return stopHolding(.unavailable, "The panel brightness can no longer be read.")
        }
        let isWhereItBelongs = isOff ? brightness <= PanelRestorer.offThreshold : brightness >= Self.heldThreshold
        if !isWhereItBelongs {
            set(\.panelDrive, isOff ? .off : .raising)
            guard pinBudget.consume(at: now), hardware.setBrightness(isOff ? 0 : 1, of: display) else {
                return stopHolding(.conflict, "The panel brightness keeps being changed. Common causes are Auto-Brightness, "
                    + "the Control Center slider, or brightness keys without key capture.")
            }
        } else if isOff {
            set(\.panelDrive, .off)
        } else {
            set(\.panelDrive, .held)
            measureWhite(display)
        }

        refreshDimming()
        guard engagedDisplay != nil else { return }
        surfaces.rotateMeshIfDue()
        keepHelperAlive()
    }

    private func stopHolding(_ newState: DimmerState, _ text: String) {
        stopped = (newState, Notice(text: text, action: .retry))
        epoch += 1
        let ticket = epoch
        runningTransition = ticket
        Task {
            if isCurrent(ticket) { await release(ticket, then: idle) }
            if runningTransition == ticket { runningTransition = nil }
        }
    }

    private func keepHelperAlive() {
        guard snapshot != nil, !recovery.helperIsRunning else { return set(\.helperMissing, false) }
        set(\.helperMissing, true)
        guard helperBudget.consume(at: now) else { return }
        Task {
            // Read it here: arming with an older copy would undo newer journal entries.
            if let snapshot { _ = await recovery.arm(snapshot) }
        }
    }

    /// With the panel at 100%, the driver's luminance divided by the HDR headroom is SDR white.
    /// Three matching readings in a row are needed, so a ramp is never taken for the maximum.
    private func measureWhite(_ display: UInt32) {
        guard let nits = hardware.panelNits(),
              let headroom = BuiltinScreen.exact(display)?.maximumExtendedDynamicRangeColorComponentValue,
              headroom >= 1 else { return }
        let white = nits / Double(headroom)
        guard (200...1200).contains(white) else { return }
        whiteReading = abs(white - whiteReading.nits) < 0.01 * white
            ? (whiteReading.nits, whiteReading.count + 1) : (white, 1)
        if whiteReading.count >= 3, abs(white - maxNits) > 2 { maxNits = white }
    }

    private var now: TimeInterval { ProcessInfo.processInfo.systemUptime }

    // MARK: - Dimming

    private var target: DimTarget { DimTarget(level: level, curve: curve, maxNits: maxNits) }

    /// White level the current mode really delivers, including the overlay's opacity cap.
    var estimatedNits: Double {
        if isOff { return 0 }
        return (mode == .overlay || meshFellBack || gammaConflict ? target.overlayFraction : target.fraction) * maxNits
    }

    /// True if the display is held and its dimming is in place.
    @discardableResult
    private func refreshDimming() -> Bool {
        guard let display = engagedDisplay else { return false }
        guard applyDimming(on: display) else {
            stopHolding(.unavailable, "Software dimming could not be applied.")
            return false
        }
        publishEngagedState()
        return true
    }

    /// Puts the current mode in place before removing the previous one, so switching never flashes.
    private func applyDimming(on display: UInt32) -> Bool {
        if mode == .gamma, !gammaConflict {
            if writeGamma(on: display) {
                surfaces.hideAll()
                set(\.meshFellBack, false)
                return true
            }
            gammaConflict = true
        }
        if mode == .mesh, surfaces.showMesh(target, on: display) {
            set(\.meshFellBack, false)
        } else {
            guard surfaces.showOverlay(target, on: display) else { return false }
            set(\.meshFellBack, mode == .mesh)
        }
        releaseGamma(on: display)
        return true
    }

    /// True once the table is in place and has been read back. An unchanged table is only compared.
    private func writeGamma(on display: UInt32) -> Bool {
        guard let baseline = snapshot?.originalGamma else { return false }
        let key = GammaCacheKey(fraction: target.fraction, shadowDetail: shadowDetail, baselineGeneration: baselineGeneration)
        let tables: GammaTables
        let previous = snapshot?.appliedGamma
        if key == gammaKey, let written = previous {
            if let current = hardware.gammaTables(of: display), GammaMath.matches(current, written) { return true }
            guard gammaBudget.consume(at: now) else { return false }
            tables = written
        } else {
            tables = GammaMath.compose(baseline: baseline, fraction: key.fraction, shadowDetail: key.shadowDetail)
        }
        // Remember it even if verification fails: the table may be in place and need undoing.
        recordApplied(tables)
        gammaKey = key
        let accepted = hardware.setGammaTables(tables, of: display)
        guard let readback = hardware.gammaTables(of: display) else { return false }
        if accepted, GammaMath.matches(readback, tables) { return true }
        if let previous, GammaMath.matches(readback, previous) {
            // The write did not take, so the table that needs undoing is still the one before it.
            recordApplied(previous)
            gammaKey = nil
        }
        return false
    }

    /// Takes our table out when another mode takes over. If that fails it stays on record, and the
    /// next check tries again.
    private func releaseGamma(on display: UInt32) {
        guard let snapshot, snapshot.appliedGamma != nil,
              PanelRestorer.releaseGamma(hardware, display: display, snapshot: snapshot) else { return }
        recordApplied(nil)
        gammaKey = nil
    }

    /// Unlike the originals, a failed journal write does not stop the change: macOS drops the color
    /// table of an app that dies, so the journal is the second safeguard here.
    private func recordApplied(_ tables: GammaTables?) {
        guard let current = snapshot, current.appliedGamma != tables else { return }
        let updated = current.applying(gamma: tables)
        snapshot = updated
        _ = recovery.update(updated)
    }

    // MARK: - Auto-Brightness and dithering

    var autoBrightnessNotice: Notice? {
        switch autoBrightness {
        case .failed:
            return Notice(text: "Auto-Brightness could not be suspended. Turn it off yourself in Displays.",
                          action: .openDisplaySettings)
        case .unsupported where suspendsAutoBrightness:
            return Notice(text: "Auto-Brightness cannot be controlled from here. If it is on, turn it off in Displays.",
                          action: .openDisplaySettings)
        default:
            return nil
        }
    }

    private func holdAutoBrightness(on display: UInt32) {
        guard let enabled = hardware.autoBrightness(of: display) else { return set(\.autoBrightness, .unsupported) }
        guard suspendsAutoBrightness else { return set(\.autoBrightness, enabled ? .on : .off) }
        guard enabled else {
            return set(\.autoBrightness, snapshot?.originalAutoBrightness == true ? .suspended : .off)
        }
        guard autoBrightnessBudget.consume(at: now), record(autoBrightness: true),
              hardware.setAutoBrightness(false, of: display) else { return set(\.autoBrightness, .failed) }
        set(\.autoBrightness, .suspended)
    }

    private func holdDither() {
        guard disablesDither else { return }
        guard let enabled = hardware.dither() else { return set(\.ditherFailed, true) }
        guard enabled else { return set(\.ditherFailed, false) }
        set(\.ditherFailed, !(record(dither: true) && hardware.setDither(false)))
    }

    /// Adds an original to the snapshot and the journal before that setting is changed.
    private func record(autoBrightness: Bool? = nil, dither: Bool? = nil) -> Bool {
        guard let current = snapshot else { return false }
        let extended = current.recording(autoBrightness: autoBrightness, dither: dither)
        guard extended != current else { return true }
        guard recovery.update(extended) else { return false }
        snapshot = extended
        return true
    }

    // MARK: - Key capture and login item

    private func syncKeyCapture() {
        keys.syncWithPermission()
        set(\.keyCapture, keys.isInstalled)
    }

    func refreshLoginItem() {
        guard Bundle.main.bundleIdentifier != nil else { return }
        let status = SMAppService.mainApp.status
        set(\.launchAtLogin, status == .enabled)
        set(\.loginNote, status == .requiresApproval ? "Allow SteadyOLED under Login Items in System Settings." : nil)
    }

    func setLaunchAtLogin(_ enabled: Bool) {
        do {
            if enabled { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
            refreshLoginItem()
        } catch {
            refreshLoginItem()
            if loginNote == nil { loginNote = "Login item not changed: \(error.localizedDescription)" }
        }
    }

    /// Publishes only real changes, so the checks once a second do not redraw the panel.
    private func set<T: Equatable>(_ path: ReferenceWritableKeyPath<DimmerController, T>, _ value: T) {
        if self[keyPath: path] != value { self[keyPath: path] = value }
    }
}
