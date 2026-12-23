import XCTest
@testable import SteadyOLED
@testable import SteadyOLEDCore

final class WatchdogTests: XCTestCase {
    private let panel = FakePanel()
    private var journal: RecoveryJournal!
    private var snapshot: RecoverySnapshot!

    override func setUp() {
        journal = RecoveryJournal(directory: FileManager.default.temporaryDirectory
            .appendingPathComponent("steadyoled-\(UUID().uuidString)"))
        // The state an engaged app leaves behind when it is killed.
        panel.level = 1
        panel.auto = false
        panel.ditherOn = false
        panel.tables = GammaMath.compose(baseline: panel.baseline, fraction: 0.1, shadowDetail: 1)
        snapshot = make()
    }

    override func tearDown() { try? FileManager.default.removeItem(at: journal.directory) }

    private func make() -> RecoverySnapshot {
        RecoverySnapshot(bootSession: BootSession.current, displayID: 1, originalHardwareBrightness: 0.4,
                         originalGamma: panel.baseline, originalAutoBrightness: true, originalDither: true,
                         appliedGamma: panel.tables)!
    }

    /// Feeds `lines`, then end of file. `afterReady` runs once the helper has confirmed.
    private func watch(_ lines: [String], afterReady: @escaping () -> Void = {}) -> Int32 {
        var remaining = lines
        return Watchdog.watch(hardware: panel, journal: journal,
                              nextLine: { remaining.isEmpty ? nil : remaining.removeFirst() }, confirmReady: afterReady)
    }

    private func line(_ snapshot: RecoverySnapshot) throws -> String {
        String(decoding: try snapshot.encoded(), as: UTF8.self)
    }

    func testEndOfFileWithoutCleanRestoresInOrder() throws {
        try journal.write(snapshot)
        XCTAssertEqual(watch([try line(snapshot)]), 0)
        XCTAssertEqual(panel.log, ["panel 0.4", "gamma baseline", "auto true", "dither true"])
        XCTAssertEqual(journal.load(), .none)
    }

    func testCleanTouchesNothing() throws {
        try journal.write(snapshot)
        XCTAssertEqual(watch([try line(snapshot), "CLEAN"]), 0)
        XCTAssertEqual(panel.log, [])
        XCTAssertEqual(journal.load(), .none)
    }

    func testWritesTheJournalWhenTheAppCouldNot() throws {
        var seen = RecoveryJournal.Content.none
        XCTAssertEqual(watch([try line(snapshot), "CLEAN"], afterReady: { seen = self.journal.load() }), 0)
        XCTAssertEqual(seen, .snapshot(snapshot))
    }

    func testUsesOriginalsRecordedAfterActivation() throws {
        let early = RecoverySnapshot(id: snapshot.id, createdAt: snapshot.createdAt, bootSession: snapshot.bootSession,
                                     displayID: 1, originalHardwareBrightness: 0.4, originalGamma: panel.baseline)!
        try journal.write(early)
        XCTAssertEqual(watch([try line(early)], afterReady: {
            try? self.journal.write(early.recording(autoBrightness: true, dither: true))
        }), 0)
        XCTAssertEqual(panel.auto, true)
        XCTAssertEqual(panel.ditherOn, true)
    }

    func testLeavesTheDisplayToANewerRunOfTheApp() throws {
        try journal.write(snapshot)
        let newer = make()
        XCTAssertEqual(watch([try line(snapshot)], afterReady: { try? self.journal.write(newer) }), 0)
        XCTAssertEqual(panel.log, [])
        XCTAssertEqual(journal.load(), .snapshot(newer))

        // Already recovered by the relaunched app: the journal is gone.
        try journal.write(snapshot)
        XCTAssertEqual(watch([try line(snapshot)], afterReady: { self.journal.remove(ifOwnedBy: self.snapshot.id) }), 0)
        XCTAssertEqual(panel.log, [])
    }

    func testRecognisesItsJournalAfterTheAppUpdatedIt() throws {
        try journal.write(snapshot.applying(gamma: nil))   // the dial moved while the helper was starting
        XCTAssertEqual(watch([try line(snapshot)], afterReady: { self.journal.remove(ifOwnedBy: self.snapshot.id) }), 0)
        XCTAssertEqual(panel.log, [], "a relaunched app already recovered")
    }

    func testLeavesAColorTableThatIsNotOurs() throws {
        let foreign = GammaMath.compose(baseline: panel.baseline, fraction: 0.7, shadowDetail: 1)
        for recorded in [nil, snapshot.appliedGamma] {     // never wrote one, or it was replaced
            panel.level = 1
            panel.tables = foreign
            let current = snapshot.applying(gamma: recorded)
            try journal.write(current)
            XCTAssertEqual(watch([try line(current)]), 0)
            XCTAssertEqual(panel.tables, foreign)
            XCTAssertEqual(panel.level, 0.4)
        }
    }

    // MARK: Handshake

    /// Far larger than any pipe buffer, so an unread write has to block.
    private let largePayload = Data(repeating: 0x20, count: 1 << 20)

    func testHandshakeGivesUpOnAHelperThatNeverReads() {
        let input = Pipe(), output = Pipe()
        let started = ProcessInfo.processInfo.systemUptime
        XCTAssertFalse(RecoveryGuard.handshake(sending: largePayload, to: input.fileHandleForWriting.fileDescriptor,
                                               confirmedOn: output.fileHandleForReading.fileDescriptor, timeout: 0.3))
        XCTAssertLessThan(ProcessInfo.processInfo.systemUptime - started, 2)
        withExtendedLifetime((input, output)) {}
    }

    func testHandshakeSendsEverythingAndWaitsForTheReadyByte() {
        let input = Pipe(), output = Pipe(), expected = largePayload
        let received = expectation(description: "helper got the whole snapshot")
        DispatchQueue.global().async {
            var data = Data()
            while data.count < expected.count {
                let chunk = input.fileHandleForReading.availableData
                if chunk.isEmpty { break }
                data.append(chunk)
            }
            if data == expected { received.fulfill() }
            output.fileHandleForWriting.write(Data([Watchdog.readyByte]))
        }
        XCTAssertTrue(RecoveryGuard.handshake(sending: expected, to: input.fileHandleForWriting.fileDescriptor,
                                              confirmedOn: output.fileHandleForReading.fileDescriptor, timeout: 5))
        wait(for: [received], timeout: 5)
    }

    func testIgnoresGarbage() {
        XCTAssertEqual(watch(["{\"version\":1"]), 1)
        XCTAssertEqual(watch([]), 1)
        XCTAssertEqual(panel.log, [])
    }
}
