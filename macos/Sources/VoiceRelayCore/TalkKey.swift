import Foundation

/// Push-to-talk state machine: hold to talk, double-tap to latch the line
/// open, tap again to close it. Pure logic; the app feeds it key events and
/// calls `tick(at:)` from a timer so a lone tap can end after the window.
public struct TalkKey: Sendable {
    public enum State: Sendable, Equatable { case idle, holding, latched }
    public enum Action: Sendable, Equatable { case startTalking, stopTalking, none }

    public private(set) var state: State = .idle

    private let doubleTapWindow: Duration
    /// When the current press began. The double-tap window is measured from here.
    private var pressStart: ContinuousClock.Instant?
    /// A short press was released and is waiting to see if a second press follows.
    private var tapPending = false
    /// The press that will close a latched line is down.
    private var stopArmed = false

    public init(doubleTapWindow: Duration = .milliseconds(350)) {
        self.doubleTapWindow = doubleTapWindow
    }

    public mutating func press(at now: ContinuousClock.Instant) -> Action {
        switch state {
        case .idle:
            state = .holding
            pressStart = now
            tapPending = false
            return .startTalking
        case .holding:
            guard tapPending, let start = pressStart else { return .none }
            tapPending = false
            if now < start.advanced(by: doubleTapWindow) {
                state = .latched
                stopArmed = false
            } else {
                // Window already over: a fresh hold. The line is still open.
                pressStart = now
            }
            return .none
        case .latched:
            stopArmed = true
            return .none
        }
    }

    public mutating func release(at now: ContinuousClock.Instant) -> Action {
        switch state {
        case .idle:
            return .none
        case .holding:
            guard !tapPending, let start = pressStart else { return .none }
            if now < start.advanced(by: doubleTapWindow) {
                tapPending = true
                return .none
            }
            return reset()
        case .latched:
            guard stopArmed else { return .none }
            return reset()
        }
    }

    /// Call periodically. Ends a lone tap once its window has passed.
    public mutating func tick(at now: ContinuousClock.Instant) -> Action {
        guard state == .holding, tapPending, let start = pressStart,
              now >= start.advanced(by: doubleTapWindow)
        else { return .none }
        return reset()
    }

    private mutating func reset() -> Action {
        state = .idle
        pressStart = nil
        tapPending = false
        stopArmed = false
        return .stopTalking
    }
}
