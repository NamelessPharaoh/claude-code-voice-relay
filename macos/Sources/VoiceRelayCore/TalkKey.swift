import Foundation

/// Push-to-talk state machine: hold to talk, double-tap to latch the line open, tap again to close
/// it. Pure logic; the app feeds it key events and calls `tick(at:)` from a timer.
///
/// Key down starts the microphone (`startTalking`), but the line opens only on `confirmTalking`:
/// once the key is held for `holdToOpen`, or on the second press of a double-tap. A lone tap, or the
/// key pressed together with another key, ends in `cancelTalking`: no line, no turn. A talk or latch
/// that lasts `maxTalk` ends in `cutOff`. Every decision is taken from the timestamps, so a late
/// tick changes nothing.
public struct TalkKey: Sendable {
    public enum State: Sendable, Equatable { case idle, holding, latched }
    public enum Action: Sendable, Equatable {
        /// Key down: capture and buffer the microphone, the line stays as it is.
        case startTalking
        /// A real talk: open the line (or cut off the voice) and send the buffered audio.
        case confirmTalking
        /// Key up after a real talk: commit the turn (confirming it first when no tick did).
        case stopTalking
        /// A lone tap or a chord: drop the audio, commit nothing.
        case cancelTalking
        /// The talk lasted `maxTalk`: drop it and close the line.
        case cutOff
        case none
    }

    public static let defaultHoldToOpen: Duration = .milliseconds(250)
    public static let defaultMaxTalk: Duration = .seconds(120)

    public private(set) var state: State = .idle

    private let doubleTapWindow: Duration
    private let holdToOpen: Duration
    private let maxTalk: Duration
    /// When the current press began. The hold and double-tap windows are measured from here.
    private var pressStart: ContinuousClock.Instant?
    /// When this talk began (its first press). The talk ceiling is measured from here.
    private var talkStart: ContinuousClock.Instant?
    /// A short press was released and is waiting to see if a second press follows.
    private var tapPending = false
    /// `confirmTalking` was returned for this talk.
    private var confirmed = false
    /// The press that will close a latched line is down.
    private var stopArmed = false

    public init(
        doubleTapWindow: Duration = .milliseconds(350), holdToOpen: Duration = defaultHoldToOpen,
        maxTalk: Duration = defaultMaxTalk
    ) {
        self.doubleTapWindow = doubleTapWindow
        self.holdToOpen = holdToOpen
        self.maxTalk = maxTalk
    }

    public mutating func press(at now: ContinuousClock.Instant) -> Action {
        switch state {
        case .idle:
            state = .holding
            pressStart = now
            talkStart = now
            tapPending = false
            confirmed = false
            return .startTalking
        case .holding:
            guard tapPending, let start = pressStart else { return .none }
            tapPending = false
            if now < start.advanced(by: doubleTapWindow) {
                state = .latched
                stopArmed = false
                confirmed = true
                return .confirmTalking
            }
            // The tap's window ended before a tick saw it: this press is a fresh hold.
            pressStart = now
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
            if !confirmed && now < start.advanced(by: holdToOpen) {
                tapPending = true
                return .none
            }
            return reset(.stopTalking)
        case .latched:
            guard stopArmed else { return .none }
            return reset(.stopTalking)
        }
    }

    /// Another key went down. While the talk key is held and the talk not latched, the press is a
    /// shortcut (Fn+arrow, Fn+Delete), not a talk.
    public mutating func chord(at now: ContinuousClock.Instant) -> Action {
        guard state == .holding, !tapPending else { return .none }
        return reset(.cancelTalking)
    }

    /// Call periodically: confirms a hold, ends a lone tap once its window passed, and cuts off a
    /// talk that lasted `maxTalk`.
    public mutating func tick(at now: ContinuousClock.Instant) -> Action {
        guard state != .idle, let start = pressStart else { return .none }
        if let talkStart, now >= talkStart.advanced(by: maxTalk) { return reset(.cutOff) }
        guard state == .holding else { return .none }
        if tapPending {
            return now >= start.advanced(by: doubleTapWindow) ? reset(.cancelTalking) : .none
        }
        if !confirmed && now >= start.advanced(by: holdToOpen) {
            confirmed = true
            return .confirmTalking
        }
        return .none
    }

    private mutating func reset(_ action: Action) -> Action {
        state = .idle
        pressStart = nil
        talkStart = nil
        tapPending = false
        confirmed = false
        stopArmed = false
        return action
    }
}
