import Foundation
import SteadyOLEDCore

/// Protects an activation against the app dying before it can restore the display.
@MainActor
protocol RecoveryGuarding: AnyObject {
    /// Records the snapshot and starts the helper. Must finish before any display setting changes.
    /// False means nothing would restore the display, so the caller must not engage.
    func arm(_ snapshot: RecoverySnapshot) async -> Bool
    /// Rewrites the journal after the snapshot gained another original value or the color table changed.
    func update(_ snapshot: RecoverySnapshot) -> Bool
    /// The display is back to its original state: dismiss the helper and delete the journal.
    func disarm(_ id: UUID)
    /// The app is quitting without a complete restore: leave it to the helper and the journal.
    func abandon()
    /// Whether the helper process for the current activation is still there.
    var helperIsRunning: Bool { get }
    /// What an earlier run left behind. The lock must be held until the journal has been dealt with.
    func claimStaleSnapshot() -> StaleClaim
}

enum StaleClaim {
    case none
    /// The helper is restoring right now. Ask again shortly.
    case busy
    case found(RecoverySnapshot, lock: FileLock)
}

/// Parent side: owns the journal and the `--watchdog` child.
@MainActor
final class RecoveryGuard: RecoveryGuarding {
    private let journal: RecoveryJournal
    private var child: (process: Process, input: FileHandle, id: UUID)?

    init(journal: RecoveryJournal = .standard) {
        self.journal = journal
    }

    var helperIsRunning: Bool { child?.process.isRunning ?? false }

    func arm(_ snapshot: RecoverySnapshot) async -> Bool {
        let journaled = (try? journal.write(snapshot)) != nil
        if let child, child.id == snapshot.id, child.process.isRunning { return true }
        dismissChild(clean: false)
        let helped = await spawnChild(for: snapshot)
        return journaled || helped
    }

    func update(_ snapshot: RecoverySnapshot) -> Bool {
        (try? journal.write(snapshot)) != nil
    }

    func disarm(_ id: UUID) {
        dismissChild(clean: true)
        journal.remove(ifOwnedBy: id)
    }

    func abandon() { dismissChild(clean: false) }

    func claimStaleSnapshot() -> StaleClaim {
        guard journal.load() != .none else { return .none }
        guard let lock = journal.lock() else { return .busy }
        // Read again under the lock: the helper may have just finished.
        switch journal.load() {
        case .none:
            return .none
        case .unreadable:
            journal.quarantineUnreadable()
            return .none
        case .snapshot(let snapshot):
            return .found(snapshot, lock: lock)
        }
    }

    /// Closing the pipe without "CLEAN" makes the helper restore the display.
    private func dismissChild(clean: Bool) {
        guard let child else { return }
        self.child = nil
        if clean { Self.write(Data("CLEAN\n".utf8), to: child.input.fileDescriptor) }
        try? child.input.close()
    }

    private func spawnChild(for snapshot: RecoverySnapshot) async -> Bool {
        guard let executable = Bundle.main.executableURL, var line = try? snapshot.encoded() else { return false }
        line.append(0x0A)

        let process = Process()
        process.executableURL = executable
        process.arguments = [Watchdog.argument]
        let input = Pipe(), output = Pipe()
        process.standardInput = input
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        // If another child inherited the write end, the helper would never see end of file.
        _ = fcntl(input.fileHandleForWriting.fileDescriptor, F_SETFD, FD_CLOEXEC)
        guard (try? process.run()) != nil else { return false }

        let handle = input.fileHandleForWriting
        child = (process, handle, snapshot.id)

        // Duplicates keep the background write valid if the activation is dismissed meanwhile.
        let writeEnd = fcntl(handle.fileDescriptor, F_DUPFD_CLOEXEC, 0)
        let readEnd = fcntl(output.fileHandleForReading.fileDescriptor, F_DUPFD_CLOEXEC, 0)
        let payload = line
        let ready = await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
            DispatchQueue.global(qos: .userInitiated).async {
                let confirmed = Self.handshake(sending: payload, to: writeEnd, confirmedOn: readEnd, timeout: 2)
                close(writeEnd)
                close(readEnd)
                continuation.resume(returning: confirmed)
            }
        }
        if !ready, child?.id == snapshot.id {
            // It never confirmed, so do not leave it around to act on a half-received snapshot.
            process.terminate()
            kill(process.processIdentifier, SIGKILL)
            child = nil
        }
        return ready
    }

    /// Sends the snapshot and waits for the ready byte, both within one deadline. The snapshot can be
    /// larger than the pipe buffer, so a helper that never reads would otherwise block the write for good.
    ///
    /// The pipe stays non-blocking afterwards, so a stuck helper cannot hang the "CLEAN" write either.
    nonisolated static func handshake(sending payload: Data, to writeEnd: Int32, confirmedOn readEnd: Int32,
                                      timeout: TimeInterval) -> Bool {
        let deadline = ProcessInfo.processInfo.systemUptime + timeout
        func wait(for events: Int32, on descriptor: Int32) -> Bool {
            while true {
                let left = deadline - ProcessInfo.processInfo.systemUptime
                guard left > 0 else { return false }
                var request = pollfd(fd: descriptor, events: Int16(events), revents: 0)
                let result = poll(&request, 1, Int32((left * 1000).rounded(.up)))
                if result > 0 { return true }
                if result < 0 && errno != EINTR { return false }
            }
        }

        let flags = fcntl(writeEnd, F_GETFL)
        guard flags >= 0, fcntl(writeEnd, F_SETFL, flags | O_NONBLOCK) >= 0 else { return false }
        let sent = payload.withUnsafeBytes { buffer in
            var offset = 0
            while offset < buffer.count {
                guard wait(for: POLLOUT, on: writeEnd) else { return false }
                let written = Darwin.write(writeEnd, buffer.baseAddress! + offset, buffer.count - offset)
                if written < 0 && (errno == EINTR || errno == EAGAIN) { continue }
                guard written > 0 else { return false }
                offset += written
            }
            return true
        }
        var byte: UInt8 = 0
        return sent && wait(for: POLLIN, on: readEnd) && read(readEnd, &byte, 1) == 1 && byte == Watchdog.readyByte
    }

    @discardableResult
    nonisolated private static func write(_ data: Data, to descriptor: Int32) -> Bool {
        data.withUnsafeBytes { buffer in
            var offset = 0
            while offset < buffer.count {
                let written = Darwin.write(descriptor, buffer.baseAddress! + offset, buffer.count - offset)
                if written < 0 && errno == EINTR { continue }
                guard written > 0 else { return false }
                offset += written
            }
            return true
        }
    }
}

// MARK: - Child process

/// Runs as `SteadyOLED --watchdog`. Reads one snapshot line from stdin, then waits.
/// "CLEAN" means the app already restored the display. End of file without it means the app died.
enum Watchdog {
    static let argument = "--watchdog"
    static let readyByte = UInt8(ascii: "R")

    static func run() -> Int32 {
        // Outlive a Ctrl-C or `pkill` aimed at the app: that is exactly when the helper is needed.
        [SIGINT, SIGTERM, SIGHUP, SIGPIPE].forEach { signal($0, SIG_IGN) }
        _ = setsid()
        return watch(hardware: DisplayBridge(), journal: .standard,
                     nextLine: { readLine(strippingNewline: true) },
                     confirmReady: { FileHandle.standardOutput.write(Data([readyByte])) })
    }

    static func watch(hardware: BuiltinPanel, journal: RecoveryJournal,
                      nextLine: () -> String?, confirmReady: () -> Void) -> Int32 {
        guard let line = nextLine(),
              let received = try? RecoverySnapshot.decoded(from: Data(line.utf8)) else { return 1 }

        // The app writes the journal first. This covers the case where that failed.
        if journal.load() == .none { try? journal.write(received) }
        // By id, because the app keeps updating the journal while it runs.
        var wasJournaled = false
        if case .snapshot(let current) = journal.load() { wasJournaled = current.id == received.id }
        confirmReady()

        while let command = nextLine() {
            if command == "CLEAN" {
                journal.remove(ifOwnedBy: received.id)
                return 0
            }
        }
        return recover(received, wasJournaled: wasJournaled, hardware: hardware, journal: journal)
    }

    private static func recover(_ received: RecoverySnapshot, wasJournaled: Bool,
                                hardware: BuiltinPanel, journal: RecoveryJournal) -> Int32 {
        // With the lid closed there is nothing to restore yet. Wait a while for the panel to come
        // back, then leave the journal for the next launch.
        let deadline = Date().addingTimeInterval(600)
        var failures = 0
        while Date() < deadline && failures < 5 {
            if case .ready(let display) = hardware.status(), let lock = journal.lock() {
                let snapshot: RecoverySnapshot
                switch journal.load() {
                case .snapshot(let current) where current.id == received.id: snapshot = current
                case .snapshot: return 0                      // a newer activation owns the display
                case .none where wasJournaled: return 0       // a relaunched app already recovered
                case .none, .unreadable: snapshot = received
                }
                let outcome = PanelRestorer.restore(hardware, display: display, snapshot: snapshot, sameBoot: true)
                if outcome.isComplete {
                    journal.remove(ifOwnedBy: snapshot.id)
                    return 0
                }
                failures += 1
                withExtendedLifetime(lock) {}
            }
            // Runs the loop so CoreGraphics hears about display changes. It returns at once when it
            // has no sources, so sleep in that case.
            if CFRunLoopRunInMode(.defaultMode, 1, false) == .finished { Thread.sleep(forTimeInterval: 1) }
        }
        return 1
    }
}
