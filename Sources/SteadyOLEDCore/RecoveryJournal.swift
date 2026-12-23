import Foundation

/// The on-disk copy of the active snapshot, used when the app dies without restoring the display.
public struct RecoveryJournal: Sendable {
    public enum Content: Equatable, Sendable {
        case none
        case snapshot(RecoverySnapshot)
        case unreadable
    }

    public let directory: URL
    public var fileURL: URL { directory.appendingPathComponent("recovery.json") }
    private var lockURL: URL { directory.appendingPathComponent("recovery.lock") }

    public init(directory: URL) {
        self.directory = directory
    }

    public static var standard: RecoveryJournal {
        RecoveryJournal(directory: FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/SteadyOLED"))
    }

    public func write(_ snapshot: RecoverySnapshot) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try snapshot.encoded().write(to: fileURL, options: .atomic)
    }

    public func load() -> Content {
        guard FileManager.default.fileExists(atPath: fileURL.path) else { return .none }
        guard let data = try? Data(contentsOf: fileURL),
              let snapshot = try? RecoverySnapshot.decoded(from: data) else { return .unreadable }
        return .snapshot(snapshot)
    }

    /// Removes the journal only if it still belongs to `id`, so a watchdog that finishes late cannot
    /// delete the journal of a newer activation.
    public func remove(ifOwnedBy id: UUID) {
        guard case .snapshot(let current) = load(), current.id == id else { return }
        try? FileManager.default.removeItem(at: fileURL)
    }

    /// Moves a journal that cannot be decoded out of the way instead of deleting the evidence.
    public func quarantineUnreadable() {
        guard case .unreadable = load() else { return }
        let destination = directory.appendingPathComponent("recovery.unreadable.json")
        try? FileManager.default.removeItem(at: destination)
        try? FileManager.default.moveItem(at: fileURL, to: destination)
    }

    /// Only one process may restore from the journal at a time.
    public func lock() -> FileLock? {
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return FileLock(url: lockURL)
    }
}

/// An exclusive `flock`. The kernel drops it when the process dies, however it dies.
public final class FileLock {
    private let descriptor: Int32

    /// Returns nil when another process holds the lock.
    public init?(url: URL) {
        // O_CLOEXEC: a child process must not inherit the lock and outlive us with it.
        let opened = open(url.path, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
        guard opened >= 0 else { return nil }
        guard flock(opened, LOCK_EX | LOCK_NB) == 0 else {
            close(opened)
            return nil
        }
        descriptor = opened
    }

    deinit { close(descriptor) }
}
