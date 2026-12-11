import Foundation

/// What the bridge tells the app about its Claude Code sessions.
public enum BridgeEvent: Equatable, Sendable {
    case linked(SessionInfo)
    case unlinked(String)
    case progress(id: String, line: String)
    case answer(id: String, text: String)
    case waiting(id: String, action: String)
    case typed(id: String, text: String)
    case context(id: String, history: String)
    case openPanel
    case openSettings
    case quit
}
