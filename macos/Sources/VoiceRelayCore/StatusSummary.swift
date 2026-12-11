import Foundation

/// What the menu bar icon shows: one state light and the number of linked sessions.
public struct IconState: Equatable, Sendable {
    public enum Kind: Equatable, Sendable {
        /// Grey: nothing going on.
        case idle
        /// Green: the voice line is open (opening, talking, waiting for or playing a reply).
        case listening
        /// Blue: a Claude Code session is running a turn.
        case working
        /// Orange: a session waits for the operator's OK, by voice or at the screen.
        case needsOK
        /// Red: something stops voice-relay from working.
        case problem
    }

    public var kind: Kind
    public var linkedSessions: Int

    public init(kind: Kind, linkedSessions: Int) {
        self.kind = kind
        self.linkedSessions = linkedSessions
    }
}

/// The icon state, by priority: problem > needsOK > listening > working > idle. A problem is a
/// missing API key or a line error; app-level problems (permissions, the bridge) are the caller's.
public func summarize(sessions: [SessionInfo], line: LineStatus, keyMissing: Bool) -> IconState {
    let kind: IconState.Kind
    if keyMissing || line.error != nil {
        kind = .problem
    } else if sessions.contains(where: { $0.waiting || $0.atScreen }) {
        kind = .needsOK
    } else if line.phase.isLive {
        kind = .listening
    } else if sessions.contains(where: \.running) {
        kind = .working
    } else {
        kind = .idle
    }
    return IconState(kind: kind, linkedSessions: sessions.count)
}

extension LineController.Phase {
    /// The line is up or coming up: a conversation is on.
    public var isLive: Bool {
        switch self {
        case .opening, .open, .speaking: return true
        case .closed, .closing: return false
        }
    }
}
