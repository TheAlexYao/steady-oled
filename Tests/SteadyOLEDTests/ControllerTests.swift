import XCTest
@testable import SteadyOLED
@testable import SteadyOLEDCore

/// Runs the real controller against a simulated panel. No display setting is touched.
@MainActor
final class ControllerTests: XCTestCase {
    private var world: World!
    private var panel: FakePanel { world.panel }

    override func setUp() async throws { world = World() }
    override func tearDown() async throws { world.cleanUp() }

    /// `start()` would hook into the live system, so tests drive transitions through `retry()`.
    private func engaged() async -> DimmerController {
        let controller = world.makeController()
        controller.retry()
        await wait(for: controller, .active)
        return controller
    }

    private func wait(for controller: DimmerController, _ state: DimmerState,
                      file: StaticString = #filePath, line: UInt = #line) async {
        for _ in 0..<300 where controller.state != state { await Task.yield() }
        XCTAssertEqual(controller.state, state, "\(panel.log)", file: file, line: line)
    }

    private func settleTasks() async { for _ in 0..<100 { await Task.yield() } }

    private func assertRestored(file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(panel.level, 0.4, "\(panel.log)", file: file, line: line)
        XCTAssertEqual(panel.tables, panel.baseline, file: file, line: line)
        XCTAssertEqual(panel.auto, true, file: file, line: line)
        XCTAssertEqual(panel.ditherOn, true, file: file, line: line)
        XCTAssertFalse(panel.overlayShown, file: file, line: line)
        XCTAssertNil(world.recovery.journal, file: file, line: line)
    }

    // MARK: Order

    func testGammaEngageAndReleaseOrder() async {
        world.defaults.set(true, forKey: "disablesDither")
        let controller = await engaged()
        XCTAssertEqual(panel.log, ["armed", "auto false", "journal updated", "gamma dimmed", "dither false", "panel 1.0"])
        XCTAssertEqual(controller.panelDrive, .held)
        XCTAssertEqual(controller.autoBrightness, .suspended)

        panel.log = []
        controller.togglePause()
        await wait(for: controller, .paused)
        XCTAssertEqual(panel.log, ["panel 0.4", "wait 0.35", "gamma baseline", "auto true", "dither true", "disarmed"])
        assertRestored()
    }

    func testOverlayModeNeverWritesTheColorTable() async {
        world.defaults.set("overlay", forKey: "mode")
        let controller = await engaged()
        controller.togglePause()
        await wait(for: controller, .paused)
        XCTAssertFalse(panel.log.contains { $0.hasPrefix("gamma") }, "\(panel.log)")
        assertRestored()
    }

    func testSleepRestoresBeforeReturningAndWakeEngagesAgain() async {
        let controller = await engaged()
        controller.systemWillSleep()
        assertRestored()                                   // no await: it has to be done already
        controller.systemDidWake()
        await wait(for: controller, .active)
        controller.sessionDidResign()
        assertRestored()
        controller.sessionDidBecomeActive()
        await wait(for: controller, .active)
    }

    func testScreensWakingWithoutSystemSleepDoesNotFlash() async {
        world.defaults.set("overlay", forKey: "mode")
        let controller = await engaged()
        panel.log = []
        controller.systemDidWake()
        await settleTasks()
        XCTAssertEqual(controller.state, .active)
        XCTAssertEqual(panel.log, [], "the overlay must stay up while the panel is at 100%")
    }

    func testSleepInTheMiddleOfEngagingRestoresAndStaysDown() async {
        var controller: DimmerController!
        var slept = false
        panel.reachesMaximum = false                       // forces a pause while the panel is coming up
        controller = world.makeController { _ in
            if !slept { slept = true; controller.systemWillSleep() }
            await Task.yield()
        }
        controller.retry()
        await settleTasks()
        XCTAssertTrue(slept)
        assertRestored()
        XCTAssertEqual(controller.state, .waitingForDisplay)
    }

    func testQuitRestores() async {
        let controller = await engaged()
        controller.shutDown()
        assertRestored()
        XCTAssertFalse(world.recovery.abandoned)
    }

    // MARK: Originals

    func testDialNeverReplacesTheOriginalBrightness() async {
        let controller = await engaged()
        for level in [0.9, 0.1, 0.7, 0.3] { controller.setLevel(level) }
        XCTAssertEqual(controller.snapshot?.originalHardwareBrightness, 0.4)
        controller.togglePause()
        await wait(for: controller, .paused)
        assertRestored()
        controller.togglePause()
        await wait(for: controller, .active)
        XCTAssertEqual(controller.level, 0.3)
        XCTAssertEqual(controller.snapshot?.originalHardwareBrightness, 0.4)
    }

    func testMovingTheDialNeverCompoundsTheColorTable() async throws {
        let controller = await engaged()
        controller.setLevel(0.25)
        let direct = panel.tables
        for level in [0.8, 0.1, 0.6, 0.9, 0.25] { controller.setLevel(level) }
        XCTAssertEqual(panel.tables, direct)
        let fraction = DimTarget(level: 0.25, curve: .stock, maxNits: controller.maxNits).fraction
        XCTAssertEqual(direct, GammaMath.compose(baseline: panel.baseline, fraction: fraction, shadowDetail: 1))
    }

    func testLosingTheDisplayKeepsTheOriginals() async {
        let controller = await engaged()
        let id = controller.snapshot?.id
        panel.currentStatus = .absent
        controller.tick()
        await wait(for: controller, .waitingForDisplay)
        XCTAssertNotNil(world.recovery.journal)

        // It comes back still at 100%, with a color table reset by macOS. That is not the original.
        panel.checksForFlash = false
        panel.tables = panel.baseline
        panel.currentStatus = .ready(1)
        controller.tick()
        await wait(for: controller, .active)
        panel.checksForFlash = true
        XCTAssertEqual(controller.snapshot?.id, id)
        XCTAssertEqual(controller.snapshot?.originalHardwareBrightness, 0.4)
        controller.togglePause()
        await wait(for: controller, .paused)
        assertRestored()
    }

    func testPausingWithTheLidClosedRestoresOnceItOpens() async {
        let controller = await engaged()
        panel.currentStatus = .absent
        controller.tick()
        await wait(for: controller, .waitingForDisplay)
        controller.togglePause()
        await wait(for: controller, .paused)
        XCTAssertNotNil(world.recovery.journal)
        panel.currentStatus = .ready(1)
        controller.tick()
        await settleTasks()
        XCTAssertEqual(controller.state, .paused)
        assertRestored()
    }

    func testQuittingWithTheLidClosedLeavesItToTheHelper() async {
        let controller = await engaged()
        panel.currentStatus = .absent
        controller.shutDown()
        XCTAssertTrue(world.recovery.abandoned)
        XCTAssertNotNil(world.recovery.journal)
    }

    func testStaleJournalIsRestoredBeforeNewOriginalsAreCaptured() async {
        // The last run died: panel still pinned, table still dimmed, Auto-Brightness still off.
        world.recovery.stale = RecoverySnapshot(bootSession: BootSession.current, displayID: 1,
                                                originalHardwareBrightness: 0.4, originalGamma: panel.baseline,
                                                originalAutoBrightness: true)
        panel.level = 1
        panel.auto = false
        panel.tables = GammaMath.compose(baseline: panel.baseline, fraction: 0.1, shadowDetail: 1)
        world.recovery.stale = world.recovery.stale?.applying(gamma: panel.tables)
        let controller = await engaged()
        XCTAssertEqual(controller.snapshot?.originalHardwareBrightness, 0.4)
        XCTAssertEqual(controller.snapshot?.originalGamma, panel.baseline)
        XCTAssertEqual(controller.snapshot?.originalAutoBrightness, true)
        XCTAssertNil(world.recovery.stale)
    }

    func testJournalFromAnotherBootLeavesTheColorTableAlone() async {
        world.recovery.stale = RecoverySnapshot(bootSession: "earlier", displayID: 1, originalHardwareBrightness: 0.4,
                                                originalGamma: GammaTables.identity(sampleCount: 64)!, originalDither: false)
        panel.level = 1
        panel.checksForFlash = false
        let controller = await engaged()
        XCTAssertEqual(controller.snapshot?.originalGamma, panel.baseline)
        XCTAssertEqual(panel.ditherOn, true)
    }

    // MARK: Failing closed

    func testUnreadableBrightnessChangesNothing() async {
        panel.level = nil
        let controller = world.makeController()
        controller.retry()
        await wait(for: controller, .unavailable)
        XCTAssertEqual(panel.log, [])
    }

    func testNothingChangesWithoutARecoveryPath() async {
        world.recovery.canArm = false
        let controller = world.makeController()
        controller.retry()
        await wait(for: controller, .unavailable)
        XCTAssertFalse(panel.log.contains("panel 1.0"))
        assertRestored()
    }

    func testMirroredAndAbsentDisplaysAreNotTouched() async {
        for status in [BuiltinStatus.absent, .mirrored(1), .asleep(1)] {
            panel.currentStatus = status
            let controller = world.makeController()
            controller.retry()
            await settleTasks()
            XCTAssertEqual(controller.state, .waitingForDisplay)
            XCTAssertEqual(panel.log, [])
        }
    }

    func testPanelThatNeverReachesMaximumIsNotCalledActive() async {
        panel.reachesMaximum = false
        let controller = world.makeController()
        controller.retry()
        await wait(for: controller, .conflict)
        assertRestored()
        let before = panel.log.count
        for _ in 0..<20 { controller.tick(); await settleTasks() }
        XCTAssertEqual(panel.log.count, before, "it must not keep trying on its own")
    }

    // MARK: A panel that does not come down

    /// The dimming that is in place must survive until the panel really is down.
    private func assertStillProtected(_ controller: DimmerController, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(panel.level, 1, file: file, line: line)
        XCTAssertTrue(panel.isDimmed, "\(panel.log)", file: file, line: line)
        XCTAssertEqual(controller.panelDrive, .held, file: file, line: line)
        XCTAssertNotNil(world.recovery.journal, file: file, line: line)
    }

    func testDimmingStaysUntilThePanelIsConfirmedDown() async {
        for mode in DimmingMode.allCases {
            for refuses in [true, false] {                 // the write fails, or claims to work and does nothing
                world.cleanUp()
                world = World()
                world.defaults.set(mode.rawValue, forKey: "mode")
                let controller = await engaged()
                panel.acceptsBrightness = !refuses
                panel.ignoresBrightness = !refuses
                controller.togglePause()
                await wait(for: controller, .restoring)
                await settleTasks()
                assertStillProtected(controller)
                controller.tick()
                await settleTasks()
                assertStillProtected(controller)

                panel.acceptsBrightness = true
                panel.ignoresBrightness = false
                controller.tick()
                await wait(for: controller, .paused)
                assertRestored()
            }
        }
    }

    func testGivingUpKeepsTheDimmingUntilTheUserTurnsThePanelDown() async {
        let controller = await engaged()
        panel.ignoresBrightness = true
        controller.togglePause()
        for _ in 0..<10 { await settleTasks(); controller.tick() }
        XCTAssertEqual(controller.state, .unavailable)
        XCTAssertEqual(controller.stateNotice?.action, .openDisplaySettings)
        assertStillProtected(controller)

        panel.level = 0.4
        controller.tick()
        await wait(for: controller, .paused)
        assertRestored()
    }

    func testBlockingReleaseKeepsTheDimmingToo() async {
        world.defaults.set("overlay", forKey: "mode")
        let controller = await engaged()
        panel.ignoresBrightness = true
        controller.systemWillSleep()
        assertStillProtected(controller)
        panel.ignoresBrightness = false
        controller.systemDidWake()
        await wait(for: controller, .active)

        panel.ignoresBrightness = true
        controller.shutDown()
        assertStillProtected(controller)
        XCTAssertTrue(world.recovery.abandoned, "the helper has to take over")
    }

    // MARK: Display-only sleep

    func testDisplaySleepAloneReleasesThePanel() async {
        world.defaults.set("overlay", forKey: "mode")
        let controller = await engaged()
        controller.observeSystem()
        // In-process only: this does not put a real display to sleep.
        NSWorkspace.shared.notificationCenter.post(name: NSWorkspace.screensDidSleepNotification, object: nil)
        assertRestored()
        controller.tick()
        await settleTasks()
        XCTAssertEqual(panel.level, 0.4, "it must stay down while the display sleeps")
        NSWorkspace.shared.notificationCenter.post(name: NSWorkspace.screensDidWakeNotification, object: nil)
        await wait(for: controller, .active)
    }

    func testSleepDisplaysReleasesFirstAndWakingEngagesAgain() async {
        let controller = await engaged()
        controller.onSleepDisplays = { [panel] in panel.log.append("popover closed") }
        panel.log = []
        controller.sleepDisplays()
        XCTAssertEqual(panel.log, ["popover closed", "panel 0.4", "wait 0.35", "gamma baseline", "auto true",
                                   "disarmed", "displays sleep"])
        assertRestored()
        XCTAssertTrue(controller.wantsActive, "this is not a pause")

        for _ in 0..<5 { controller.tick(); await settleTasks() }
        XCTAssertEqual(panel.level, 0.4, "it must not come back up before the displays are off")
        XCTAssertEqual(controller.state, .waitingForDisplay)

        controller.systemWillSleep()                       // what the screens notifications call
        controller.systemDidWake()
        await wait(for: controller, .active)
        XCTAssertEqual(panel.level, 1)
        XCTAssertTrue(controller.wantsActive)
    }

    func testSleepDisplaysHoldsAgainIfTheyNeverWentOff() async {
        let controller = await engaged()
        controller.displaySleepGrace = 0
        controller.sleepDisplays()
        assertRestored()
        controller.tick()
        await wait(for: controller, .active)
    }

    func testSleepDisplaysWhilePausedStaysPaused() async {
        let controller = await engaged()
        controller.togglePause()
        await wait(for: controller, .paused)
        panel.log = []
        controller.sleepDisplays()
        XCTAssertEqual(panel.log, ["displays sleep"])
        controller.systemWillSleep()
        controller.systemDidWake()
        await settleTasks()
        XCTAssertEqual(controller.state, .paused)
        assertRestored()
    }

    func testSleepDisplaysWhileOffWakesVisible() async {
        let controller = await turnedOff()
        controller.sleepDisplays()
        XCTAssertEqual(controller.level, BrightnessLevel.minimum)
        assertRestored()
        controller.systemWillSleep()
        controller.systemDidWake()
        await wait(for: controller, .active)
        XCTAssertEqual(controller.level, BrightnessLevel.minimum)
        XCTAssertEqual(panel.level, 1)
    }

    func testSleepingDisplayIsReleasedInOrderOrStaysCovered() async {
        world.defaults.set("overlay", forKey: "mode")
        let controller = await engaged()
        panel.currentStatus = .asleep(1)
        panel.ignoresBrightness = true                     // a sleeping panel may not react
        controller.tick()
        await settleTasks()
        assertStillProtected(controller)

        panel.ignoresBrightness = false
        panel.currentStatus = .ready(1)                    // FakePanel fails the test on a wake flash
        controller.tick()
        await wait(for: controller, .active)

        panel.currentStatus = .asleep(1)
        controller.tick()
        await wait(for: controller, .waitingForDisplay)
        assertRestored()
    }

    // MARK: The display changes while engaging

    func testDisplayChangesWhileEngagingStopBeforeThePanelIsRaised() async {
        world.defaults.set("overlay", forKey: "mode")
        world.defaults.set(true, forKey: "disablesDither")
        for status in [BuiltinStatus.mirrored(1), .asleep(1), .absent] {
            for step in ["arm", "overlay wait", "dither"] {
                world.recovery.onArm = { [panel] in if step == "arm" { panel.currentStatus = status } }
                panel.onDither = { [panel] in if step == "dither" { panel.currentStatus = status } }
                panel.log = []
                let controller = world.makeController { [panel] _ in
                    if step == "overlay wait" { panel.currentStatus = status }
                    await Task.yield()
                }
                controller.retry()
                await wait(for: controller, .waitingForDisplay)
                await settleTasks()
                XCTAssertNil(controller.engagedDisplay)
                XCTAssertFalse(panel.log.contains("panel 1.0"), "\(status) at \(step): \(panel.log)")
                XCTAssertFalse(panel.overlayShown, "\(status) at \(step)")
                XCTAssertEqual(controller.state, .waitingForDisplay)

                // Whatever had been changed goes back once the display allows it.
                world.recovery.onArm = {}
                panel.onDither = {}
                controller.togglePause()
                panel.currentStatus = .ready(1)
                controller.tick()
                await settleTasks()
                assertRestored()
            }
        }
    }

    func testMirroringDuringTheRampHandsThePanelBack() async {
        panel.reachesMaximum = false                       // keeps the ramp loop waiting
        let controller = world.makeController { [panel] _ in
            panel.currentStatus = .mirrored(1)
            await Task.yield()
        }
        controller.retry()
        await settleTasks()
        XCTAssertEqual(controller.state, .waitingForDisplay)
        XCTAssertEqual(controller.stateNotice?.text.contains("mirrored"), true)
        XCTAssertNil(controller.engagedDisplay)
        assertRestored()
    }

    // MARK: Conflicts

    /// Stands in for another app's color table, such as a calibration or night mode tool.
    private var foreign: GammaTables {
        GammaMath.compose(baseline: panel.baseline, fraction: 0.7, shadowDetail: 1)
    }

    func testReleaseLeavesAnotherAppsTableAlone() async {
        for mode in ["overlay", "gamma"] {
            world.defaults.set(mode, forKey: "mode")
            let controller = await engaged()
            panel.tables = foreign
            if mode == "gamma" {                           // fight it until the app yields to the overlay
                for _ in 0..<4 { controller.tick(); panel.tables = foreign }
                XCTAssertEqual(controller.state, .conflict)
            }
            XCTAssertNil(controller.snapshot?.appliedGamma)
            XCTAssertNil(world.recovery.journal?.appliedGamma)
            controller.togglePause()
            await wait(for: controller, .paused)
            XCTAssertEqual(panel.tables, foreign, mode)
            XCTAssertEqual(panel.level, 0.4)
            panel.tables = panel.baseline
        }
    }

    func testReplacedTableIsNotOverwrittenOnRelease() async {
        let controller = await engaged()
        panel.tables = foreign                             // replaced since the last check
        controller.togglePause()
        await wait(for: controller, .paused)
        XCTAssertEqual(panel.tables, foreign)
    }

    func testJournalFollowsTheTableInPlace() async {
        let controller = await engaged()
        XCTAssertEqual(world.recovery.journal?.appliedGamma, panel.tables)
        controller.setLevel(0.25)
        XCTAssertEqual(world.recovery.journal?.appliedGamma, panel.tables)
        controller.setMode(.overlay)
        XCTAssertNil(world.recovery.journal?.appliedGamma)
    }

    func testTableThatCouldNotBeRemovedIsTriedAgain() async {
        let controller = await engaged()
        let applied = panel.tables
        panel.acceptsGamma = false
        controller.setMode(.overlay)
        XCTAssertEqual(controller.snapshot?.appliedGamma, applied)
        panel.acceptsGamma = true
        controller.tick()
        XCTAssertEqual(panel.tables, panel.baseline, "it must not stay stacked under the overlay")
        XCTAssertNil(controller.snapshot?.appliedGamma)
        XCTAssertNil(world.recovery.journal?.appliedGamma)
        XCTAssertTrue(panel.overlayShown)
    }

    func testRefusedDialStepStillRemovesTheEarlierTable() async {
        let controller = await engaged()
        let applied = panel.tables
        panel.acceptsGamma = false
        controller.setLevel(0.2)                           // refused, so the overlay takes over
        XCTAssertEqual(controller.state, .conflict)
        XCTAssertEqual(controller.snapshot?.appliedGamma, applied)
        panel.acceptsGamma = true
        controller.tick()
        XCTAssertEqual(panel.tables, panel.baseline)
        controller.togglePause()
        await wait(for: controller, .paused)
        assertRestored()
    }

    func testRepeatedColorTableWritesFallBackToTheOverlay() async {
        let controller = await engaged()
        for _ in 0..<3 {
            panel.tables = panel.baseline
            controller.tick()
            XCTAssertEqual(controller.state, .active)
        }
        panel.tables = panel.baseline
        controller.tick()
        XCTAssertEqual(controller.state, .conflict)
        XCTAssertTrue(panel.overlayShown)
        XCTAssertEqual(panel.level, 1)

        let before = panel.log.count
        for _ in 0..<10 { controller.tick() }
        XCTAssertEqual(panel.log.count, before)

        controller.retry()
        await wait(for: controller, .active)
        XCTAssertFalse(panel.overlayShown)
        controller.togglePause()
        await wait(for: controller, .paused)
        assertRestored()
    }

    func testUnchangedTableIsNotRewrittenEveryTick() async {
        let controller = await engaged()
        let before = panel.log
        for _ in 0..<50 { controller.tick() }
        XCTAssertEqual(panel.log, before)
    }

    func testRepeatedBrightnessChangesEndInConflictAndRestore() async {
        let controller = await engaged()
        for _ in 0..<4 {
            panel.level = 0.6
            controller.tick()
            XCTAssertEqual(panel.level, 1)
        }
        panel.level = 0.6
        controller.tick()
        await wait(for: controller, .conflict)
        assertRestored()
        XCTAssertEqual(controller.stateNotice?.action, .retry)
    }

    func testFailedAutoBrightnessIsReportedNotFought() async {
        panel.acceptsAutoBrightness = false
        let controller = await engaged()
        XCTAssertEqual(controller.autoBrightness, .failed)
        controller.tick()
        controller.tick()
        XCTAssertEqual(controller.autoBrightness, .failed)
        XCTAssertEqual(controller.state, .active)
    }

    func testUncontrollableAutoBrightnessOffersDisplaySettings() async {
        panel.auto = nil
        let controller = await engaged()
        XCTAssertEqual(controller.autoBrightness, .unsupported)
        XCTAssertEqual(controller.autoBrightnessNotice?.action, .openDisplaySettings)
        controller.setSuspendsAutoBrightness(false)
        XCTAssertNil(controller.autoBrightnessNotice)
    }

    // MARK: Off

    /// Engaged at the lowest step with the brightness keys, then one more press down.
    private func turnedOff(mode: DimmingMode = .gamma) async -> DimmerController {
        world.defaults.set(mode.rawValue, forKey: "mode")
        world.defaults.set(BrightnessLevel.minimum, forKey: "level")
        world.keys.granted = true
        let controller = await engaged()
        controller.tick()                                  // notices the permission
        panel.log = []
        world.keys.press(-1)
        XCTAssertEqual(controller.level, 0)
        XCTAssertEqual(panel.level, 0, "\(panel.log)")
        XCTAssertEqual(controller.panelDrive, .off)
        return controller
    }

    func testKeyTurnsThePanelOffAndNothingRaisesIt() async {
        for mode in DimmingMode.allCases {
            let controller = await turnedOff(mode: mode)
            XCTAssertEqual(panel.log, ["panel 0.0"], "the software dimming has to stay as it is")
            XCTAssertEqual(controller.estimatedNits, 0)
            for _ in 0..<20 { controller.tick() }
            world.keys.press(-1)
            XCTAssertEqual(panel.log, ["panel 0.0"])
            XCTAssertEqual(controller.state, .active)
            XCTAssertEqual(controller.snapshot?.originalHardwareBrightness, 0.4)
            XCTAssertEqual(world.recovery.journal?.originalHardwareBrightness, 0.4)
            controller.togglePause()
            await wait(for: controller, .paused)
            assertRestored()
        }
    }

    func testOffIsOutOfReachWithoutKeyCaptureOrFromTheDial() async {
        world.defaults.set(BrightnessLevel.minimum, forKey: "level")
        let controller = await engaged()
        controller.tick()
        world.keys.onStep?(-1, false)                      // even if a stray key got through
        controller.setLevel(0)
        XCTAssertEqual(controller.level, BrightnessLevel.minimum)
        XCTAssertEqual(panel.level, 1)
    }

    func testOffIsNeverSaved() async {
        let controller = await turnedOff()
        XCTAssertEqual(world.defaults.double(forKey: "level"), BrightnessLevel.minimum)
        XCTAssertEqual(world.makeController().level, BrightnessLevel.minimum)
        world.defaults.set(0.0, forKey: "level")
        XCTAssertEqual(world.makeController().level, BrightnessLevel.minimum)
        controller.shutDown()
        assertRestored()
    }

    func testKeyUpAndDialBringThePanelBackAfterTheDimming() async {
        let controller = await turnedOff()
        panel.log = []
        world.keys.press(1)
        XCTAssertEqual(controller.level, BrightnessLevel.minimum)
        XCTAssertEqual(panel.log, ["panel 1.0"], "the dimming for this level was never taken out")
        XCTAssertTrue(panel.isDimmed)
        XCTAssertEqual(controller.panelDrive, .held)

        world.keys.press(-1)
        panel.log = []
        controller.setLevel(0.5)
        XCTAssertEqual(panel.log, ["journal updated", "gamma dimmed", "panel 1.0"])
        XCTAssertEqual(controller.panelDrive, .held)

        // Another app cleared the color table in the dark. It is dimmed again before the panel comes up.
        for _ in 0..<8 { world.keys.press(-1) }
        XCTAssertEqual(controller.level, 0)
        panel.tables = panel.baseline
        panel.log = []
        world.keys.press(1)
        XCTAssertEqual(panel.log, ["gamma dimmed", "panel 1.0"])
    }

    func testPanelIsNotRaisedIfTheDimmingIsGone() async {
        let controller = await turnedOff(mode: .overlay)
        world.surfaces.screenExists = false
        panel.log = []
        world.keys.press(1)
        await wait(for: controller, .unavailable)
        XCTAssertFalse(panel.log.contains("panel 1.0"), "\(panel.log)")
        assertRestored()
    }

    func testLosingKeyCaptureWhileOffBringsThePictureBack() async {
        let controller = await turnedOff()
        world.keys.granted = false
        controller.tick()
        XCTAssertFalse(controller.keyCapture)
        XCTAssertEqual(controller.level, BrightnessLevel.minimum)
        XCTAssertEqual(panel.level, 1)
        XCTAssertTrue(panel.isDimmed)
        XCTAssertEqual(controller.panelDrive, .held)
    }

    func testEveryHandBackWhileOffEndsVisible() async {
        let controller = await turnedOff()
        controller.systemWillSleep()
        assertRestored()
        controller.systemDidWake()
        await wait(for: controller, .active)
        XCTAssertEqual(controller.level, BrightnessLevel.minimum)
        XCTAssertEqual(panel.level, 1)

        world.keys.press(-1)
        XCTAssertEqual(panel.level, 0)
        panel.currentStatus = .absent
        controller.tick()
        await wait(for: controller, .waitingForDisplay)
        panel.currentStatus = .ready(1)
        controller.tick()
        await wait(for: controller, .active)
        XCTAssertEqual(controller.level, BrightnessLevel.minimum)
        XCTAssertEqual(panel.level, 1)
        XCTAssertEqual(controller.snapshot?.originalHardwareBrightness, 0.4)
    }

    func testPanelLitBySomethingElseGoesDarkAgainAndThenIsHandedBack() async {
        let controller = await turnedOff()
        for _ in 0..<4 {
            panel.level = 0.3
            controller.tick()
            XCTAssertEqual(panel.level, 0)
        }
        panel.level = 0.3
        controller.tick()
        await wait(for: controller, .conflict)
        XCTAssertEqual(controller.level, BrightnessLevel.minimum)
        assertRestored()
    }

    func testRefusedWritesNeverStrandABlackScreen() async {
        world.defaults.set(BrightnessLevel.minimum, forKey: "level")
        world.keys.granted = true
        let controller = await engaged()
        controller.tick()
        panel.acceptsBrightness = false
        world.keys.press(-1)                               // cannot go dark: stays as it was
        XCTAssertEqual(controller.level, BrightnessLevel.minimum)
        XCTAssertEqual(controller.state, .active)
        XCTAssertEqual(controller.panelDrive, .held)

        panel.acceptsBrightness = true
        world.keys.press(-1)
        XCTAssertEqual(panel.level, 0)
        panel.ignoresBrightness = true                     // cannot come back: not called restored
        controller.togglePause()
        await settleTasks()
        XCTAssertEqual(controller.state, .restoring)
        XCTAssertNotNil(world.recovery.journal)
        panel.ignoresBrightness = false
        controller.tick()
        await wait(for: controller, .paused)
        assertRestored()
    }

    // MARK: Modes and toggles

    func testSwitchingModesNeverFlashes() async {
        let controller = await engaged()                   // FakePanel fails the test on any flash
        for mode in [DimmingMode.overlay, .mesh, .gamma, .mesh, .overlay, .gamma] {
            controller.setMode(mode)
            XCTAssertEqual(controller.state, .active)
            XCTAssertTrue(panel.isDimmed)
            XCTAssertEqual(panel.tables == panel.baseline, mode != .gamma)
        }
    }

    func testMeshFallsBackToOverlayWhenNotNative() async {
        world.surfaces.meshFits = false
        let controller = await engaged()
        controller.setMode(.mesh)
        XCTAssertTrue(controller.meshFellBack)
        XCTAssertTrue(panel.overlayShown)
        XCTAssertFalse(world.surfaces.meshShown)
    }

    func testTogglesChangedWhileActiveAreJournaledFirstAndRestored() async {
        world.defaults.set(false, forKey: "suspendsAutoBrightness")
        let controller = await engaged()
        XCTAssertEqual(controller.autoBrightness, .on)
        XCTAssertNil(controller.snapshot?.originalAutoBrightness)
        panel.log = []
        controller.setSuspendsAutoBrightness(true)
        controller.setDisablesDither(true)
        XCTAssertEqual(panel.log, ["journal updated", "auto false", "journal updated", "dither false"])
        controller.setDisablesDither(false)
        XCTAssertEqual(panel.ditherOn, true)
        controller.togglePause()
        await wait(for: controller, .paused)
        assertRestored()
    }

    func testSettingsThatWereAlreadyOffStayOff() async {
        panel.auto = false
        panel.ditherOn = false
        world.defaults.set(true, forKey: "disablesDither")
        let controller = await engaged()
        XCTAssertEqual(controller.autoBrightness, .off)
        controller.togglePause()
        await wait(for: controller, .paused)
        XCTAssertEqual(panel.auto, false)
        XCTAssertEqual(panel.ditherOn, false)
        XCTAssertFalse(panel.log.contains { $0.hasPrefix("auto") || $0.hasPrefix("dither") })
    }

    func testFirstRunStartsAtTheCurrentBrightness() async {
        world.defaults.removeObject(forKey: "level")
        let controller = await engaged()
        XCTAssertEqual(controller.level, 0.4, accuracy: 1e-6)
    }
}
