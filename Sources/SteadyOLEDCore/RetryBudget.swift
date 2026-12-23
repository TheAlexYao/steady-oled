import Foundation

/// Caps how often the app reasserts a setting that something else keeps changing, so it reports a
/// conflict instead of fighting macOS or another app in a loop.
public struct RetryBudget: Sendable {
    public let limit: Int
    public let window: TimeInterval
    private var attempts: [TimeInterval] = []

    public init(limit: Int, window: TimeInterval) {
        self.limit = limit
        self.window = window
    }

    /// Returns false once `limit` attempts have been spent inside the window.
    public mutating func consume(at now: TimeInterval) -> Bool {
        attempts.removeAll { now - $0 >= window }
        guard attempts.count < limit else { return false }
        attempts.append(now)
        return true
    }

    public mutating func reset() { attempts = [] }
}
