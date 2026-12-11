import Foundation

/// A tool the model may call. `parameters` is a JSON-schema object.
public struct ToolSpec: Sendable {
    public let name: String
    public let description: String
    public let parameters: [String: any Sendable]

    public init(name: String, description: String, parameters: [String: any Sendable]) {
        self.name = name
        self.description = description
        self.parameters = parameters
    }

    var wireObject: [String: Any] {
        ["type": "function", "name": name, "description": description, "parameters": parameters]
    }
}

public enum ServerEvent: Sendable, Equatable {
    case sessionUpdated
    case speechStarted
    case audioDelta(Data)
    case transcriptDelta(String)
    case operatorTranscript(String)
    case functionCall(callId: String, name: String, arguments: String)
    case responseDone
    case error(String)
    case closed(code: Int, reason: String)
    case other(String)
}

/// Thrown by a `SocketTransport` from `receive()` when the peer closed the socket.
public struct SocketClosed: Error, Equatable, Sendable {
    public let code: Int
    public let reason: String

    public init(code: Int, reason: String) {
        self.code = code
        self.reason = reason
    }
}

private let knownCloseReasons: [Int: String] = [
    4001: "API key or secret rejected",
    4003: "Realtime not enabled for this workspace",
]

public func closeReason(code: Int) -> String {
    knownCloseReasons[code] ?? "Connection closed (code \(code))"
}

/// The text to show for a close: our wording for known codes, else the server's reason, else a generic line.
func displayCloseReason(code: Int, serverReason: String) -> String {
    knownCloseReasons[code] ?? (serverReason.isEmpty ? closeReason(code: code) : serverReason)
}

/// Maps one server frame to an event. Returns the raw `type` too, so the connection can match acks.
func parseServerFrame(_ raw: String) -> (type: String, event: ServerEvent) {
    guard let object = try? JSONSerialization.jsonObject(with: Data(raw.utf8)) as? [String: Any],
          let type = object["type"] as? String
    else { return ("", .other("unparsed frame")) }

    func string(_ key: String) -> String { object[key] as? String ?? "" }

    switch type {
    case "session.updated":
        return (type, .sessionUpdated)
    case "input_audio_buffer.speech_started":
        return (type, .speechStarted)
    case "response.output_audio.delta", "response.audio.delta":
        guard let data = Data(base64Encoded: string("delta")) else { return (type, .error("bad audio delta")) }
        return (type, .audioDelta(data))
    case "response.output_audio_transcript.delta", "response.output_text.delta":
        return (type, .transcriptDelta(string("delta")))
    case "conversation.item.input_audio_transcription.completed":
        return (type, .operatorTranscript(string("transcript")))
    case "response.function_call_arguments.done":
        return (type, .functionCall(callId: string("call_id"), name: string("name"), arguments: string("arguments")))
    case "response.done":
        return (type, .responseDone)
    case "error":
        let message = (object["error"] as? [String: Any])?["message"] as? String ?? "unknown error"
        return (type, .error(message))
    default:
        return (type, .other(type))
    }
}
