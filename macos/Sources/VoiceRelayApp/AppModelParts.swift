import Foundation
import VoiceRelayCore

/// A linked Claude Code session as the panel shows it.
struct SessionCard: Identifiable, Equatable {
    /// `atScreen`: a prompt fell through to the screen, only a click there goes on.
    enum State: Equatable { case idle, working, waiting, atScreen }
    let id: String
    var name: String
    var folder: String
    var state: State
    /// The last progress line, the action waiting for an OK, or the start of the last answer.
    var detail: String
    /// When the session entered `state`.
    var since: Date
}

struct ConversationLine: Identifiable, Equatable {
    enum Speaker { case you, agent }
    let id = UUID()
    let speaker: Speaker
    var text: String
}

/// Something that keeps voice-relay from working, and how to fix it.
struct Problem: Identifiable, Equatable {
    var id: String { message }
    let message: String
    let fix: String
}

/// What the floating pill shows.
enum PillContent: Equatable {
    case talk(phase: LineController.Phase, caption: String)
    case approval(SessionCard)
    case confirmTask(String)
}

/// Settings and API key the Sendable closures read at call time (the line factory, the opener).
final class CurrentConfig: @unchecked Sendable {
    private let lock = NSLock()
    private var storedSettings: AppSettings
    private var storedKey: String?

    init(settings: AppSettings, apiKey: String?) {
        storedSettings = settings
        storedKey = apiKey
    }

    var settings: AppSettings {
        get { lock.withLock { storedSettings } }
        set { lock.withLock { storedSettings = newValue } }
    }

    var apiKey: String? {
        get { lock.withLock { storedKey } }
        set { lock.withLock { storedKey = newValue } }
    }
}

/// Opens terminals with the terminal command currently set.
struct CurrentOpener: SessionOpener {
    let config: CurrentConfig

    func open(folder: URL, resume: Bool) throws {
        try TerminalOpener(terminalCommand: config.settings.terminalCommand).open(folder: folder, resume: resume)
    }
}

/// The line used while no API key is stored: opening it fails with the fix, with no network.
struct MissingKeyLine: Line {
    let events = AsyncStream<ServerEvent> { $0.finish() }
    func open(instructions: String, tools: [ToolSpec], voice: String) async throws {
        throw RealtimeError.server("No ElevenLabs API key: add it in Settings")
    }
    func update(instructions: String) async throws {}
    func appendAudio(_ pcm: Data) async {}
    func commitAudio() async {}
    func respond() async {}
    func nudgeNews() async {}
    func sendToolResult(callId: String, output: String) async {}
    func cancelResponse() async {}
    func close() async {}
}
