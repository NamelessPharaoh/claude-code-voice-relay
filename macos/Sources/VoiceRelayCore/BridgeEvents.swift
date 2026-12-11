import Foundation

/// What the bridge tells the app about its Claude Code sessions.
public enum BridgeEvent: Equatable, Sendable {
    case linked(SessionInfo)
    case unlinked(String)
    case progress(id: String, line: String)
    case answer(id: String, text: String)
    /// A permission prompt waits; `prompt` is the hook's id for it ("" from a hook that sends none).
    case waiting(id: String, action: String, prompt: String = "")
    /// The prompt `prompt` went to the screen: a voice decision no longer answers it.
    case cleared(id: String, prompt: String)
    case typed(id: String, text: String)
    case context(id: String, history: String)
    case openPanel
    case openSettings
    case quit
}
