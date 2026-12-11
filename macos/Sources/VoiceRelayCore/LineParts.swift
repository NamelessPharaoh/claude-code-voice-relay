import Foundation

// The parts `LineController` drives, and what it shows.

/// The part of a Realtime connection the line controller drives. `RealtimeConnection` is one;
/// tests use a fake. A line is used for one connection: the controller makes a new one per open.
public protocol Line: Sendable {
    var events: AsyncStream<ServerEvent> { get }
    func open(instructions: String, tools: [ToolSpec], voice: String) async throws
    func update(instructions: String) async throws
    func appendAudio(_ pcm: Data) async
    func commitAudio() async
    /// Asks for the reply to the committed turn.
    func respond() async
    func nudgeNews() async
    func sendToolResult(callId: String, output: String) async
    func cancelResponse() async
    func close() async
}

extension RealtimeConnection: Line {}

/// Microphone and speaker. Captured audio (PCM16 mono 24 kHz) goes to `LineController.audio(_:)`.
public protocol AudioIO: Sendable {
    /// Starts the microphone for talk turn `turn`; its final transcript names that turn.
    func startCapture(turn: Int) async throws
    func stopCapture() async
    func play(_ pcm: Data) async
    func flushPlayback() async
}

public protocol ChimePlayer: Sendable {
    func playOpen() async
    func playClose() async
}

extension LineController {
    public enum Phase: Equatable, Sendable {
        case closed, opening
        case open(talking: Bool)
        case speaking
        case closing
    }
}

/// What the UI shows about the line.
public struct LineStatus: Equatable, Sendable {
    public var phase: LineController.Phase
    /// What the voice says in the current reply.
    public var caption: String
    /// Why the line closed or failed to open, until it opens again.
    public var error: String?
    /// Latches the line ended on its own (forgotten, silent): the talk key must drop its latch.
    public var latchesEnded: Int

    public init(phase: LineController.Phase, caption: String, error: String?, latchesEnded: Int = 0) {
        self.phase = phase
        self.caption = caption
        self.error = error
        self.latchesEnded = latchesEnded
    }
}

/// The reason a line failed, as the UI shows it.
func describe(_ error: Error) -> String {
    switch error as? RealtimeError {
    case .closed(let code, _): return closeReason(code: code)
    case .timedOut: return "The Realtime server did not answer in time"
    case .server(let message): return message
    case .notOpen: return "The Realtime line is not open"
    case nil: return error.localizedDescription
    }
}
