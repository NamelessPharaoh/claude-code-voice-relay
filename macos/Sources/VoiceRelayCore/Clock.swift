import Foundation

/// A source of time that tests can drive by hand.
public protocol Clock: Sendable {
    var now: ContinuousClock.Instant { get }
}

public struct SystemClock: Clock {
    public init() {}
    public var now: ContinuousClock.Instant { ContinuousClock.now }
}

/// A clock that only moves when told to. For tests.
public final class ManualClock: Clock, @unchecked Sendable {
    private let lock = NSLock()
    private var current = ContinuousClock.now

    public init() {}

    public var now: ContinuousClock.Instant {
        lock.lock(); defer { lock.unlock() }
        return current
    }

    public func advance(by duration: Duration) {
        lock.lock(); defer { lock.unlock() }
        current = current.advanced(by: duration)
    }
}
