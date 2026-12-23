import XCTest
@testable import SteadyOLEDCore

final class RecoverySnapshotTests: XCTestCase {
    private var directory: URL!

    override func setUp() {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("steadyoled-\(UUID().uuidString)")
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: directory)
    }

    private func make(autoBrightness: Bool? = true, dither: Bool? = nil) -> RecoverySnapshot {
        let v = (0..<1024).map { Float($0) / 1023 }
        return RecoverySnapshot(bootSession: "boot", displayID: 1, originalHardwareBrightness: 0.48677728,
                                originalGamma: GammaTables(red: v, green: v.map { $0 * 0.97 }, blue: v.map { pow($0, 1.07) })!,
                                originalAutoBrightness: autoBrightness, originalDither: dither)!
    }

    func testRoundTripIsBitExactAndOneLine() throws {
        for snapshot in [make(), make(autoBrightness: nil, dither: true), make(autoBrightness: false, dither: false)] {
            let data = try snapshot.encoded()
            XCTAssertFalse(data.contains(0x0A), "the watchdog reads one line per snapshot")
            XCTAssertEqual(try RecoverySnapshot.decoded(from: data), snapshot)
        }
    }

    func testRecordingNeverReplacesAnOriginal() {
        let first = make(autoBrightness: nil)
        let recorded = first.recording(autoBrightness: true)
        XCTAssertEqual(recorded.originalAutoBrightness, true)
        XCTAssertEqual(recorded.id, first.id)
        XCTAssertEqual(recorded.recording(autoBrightness: false, dither: true).originalAutoBrightness, true)
        XCTAssertEqual(recorded.originalHardwareBrightness, first.originalHardwareBrightness)
        XCTAssertEqual(recorded.originalGamma, first.originalGamma)
    }

    func testAppliedTableIsFollowedAndSurvivesOtherChanges() throws {
        let applied = GammaMath.compose(baseline: make().originalGamma, fraction: 0.2, shadowDetail: 1)
        let snapshot = make(autoBrightness: nil).applying(gamma: applied)
        XCTAssertEqual(snapshot.recording(autoBrightness: true).appliedGamma, applied)
        XCTAssertEqual(try RecoverySnapshot.decoded(from: snapshot.encoded()), snapshot)
        XCTAssertNil(snapshot.applying(gamma: nil).appliedGamma)
        XCTAssertEqual(snapshot.applying(gamma: nil).originalGamma, snapshot.originalGamma)
    }

    func testReadsJournalsWrittenBeforeTheAppliedTableWasTracked() throws {
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: make().encoded()) as? [String: Any])
        json["appliedGamma"] = nil
        let decoded = try RecoverySnapshot.decoded(from: JSONSerialization.data(withJSONObject: json))
        XCTAssertNil(decoded.appliedGamma)
        XCTAssertEqual(decoded.originalHardwareBrightness, 0.48677728)
    }

    func testRejectsInvalidSnapshots() throws {
        let gamma = GammaTables.identity(sampleCount: 16)!
        XCTAssertNil(RecoverySnapshot(bootSession: "b", displayID: 0, originalHardwareBrightness: 0.5, originalGamma: gamma))
        XCTAssertNil(RecoverySnapshot(bootSession: "b", displayID: 1, originalHardwareBrightness: .nan, originalGamma: gamma))

        func tampered(_ change: (inout [String: Any]) -> Void) throws -> Data {
            var json = try XCTUnwrap(JSONSerialization.jsonObject(with: make().encoded()) as? [String: Any])
            change(&json)
            return try JSONSerialization.data(withJSONObject: json)
        }
        XCTAssertThrowsError(try RecoverySnapshot.decoded(from: tampered { $0["version"] = 99 }))
        XCTAssertThrowsError(try RecoverySnapshot.decoded(from: tampered { $0["originalHardwareBrightness"] = 4 }))
        XCTAssertThrowsError(try RecoverySnapshot.decoded(from: tampered { $0["displayID"] = 0 }))
        XCTAssertThrowsError(try RecoverySnapshot.decoded(from: tampered { $0["originalGamma"] = ["red": [0, 1], "green": [0], "blue": [0, 1]] }))
        XCTAssertThrowsError(try RecoverySnapshot.decoded(from: make().encoded().prefix(400)))
    }

    func testJournalOwnership() throws {
        let journal = RecoveryJournal(directory: directory)
        XCTAssertEqual(journal.load(), .none)
        let old = make(), new = make()
        try journal.write(old)
        XCTAssertEqual(journal.load(), .snapshot(old))
        try journal.write(new)
        journal.remove(ifOwnedBy: old.id)
        XCTAssertEqual(journal.load(), .snapshot(new), "a late helper must not delete a newer journal")
        journal.remove(ifOwnedBy: new.id)
        XCTAssertEqual(journal.load(), .none)
    }

    func testUnreadableJournalIsKeptAside() throws {
        let journal = RecoveryJournal(directory: directory)
        try journal.write(make())
        try Data("{".utf8).write(to: journal.fileURL)
        XCTAssertEqual(journal.load(), .unreadable)
        journal.quarantineUnreadable()
        XCTAssertEqual(journal.load(), .none)
        XCTAssertTrue(FileManager.default.fileExists(atPath: directory.appendingPathComponent("recovery.unreadable.json").path))
    }

    func testLockIsExclusiveAndReleased() {
        let journal = RecoveryJournal(directory: directory)
        var held = journal.lock()
        XCTAssertNotNil(held)
        XCTAssertNil(journal.lock())
        held = nil
        XCTAssertNotNil(journal.lock())
        _ = held
    }
}
