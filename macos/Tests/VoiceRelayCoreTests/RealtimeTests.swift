import Foundation
import Testing
@testable import VoiceRelayCore

private let sendTask = ToolSpec(
    name: "send_task",
    description: "Sends the operator's words to one Claude Code session.",
    parameters: [
        "type": "object",
        "properties": ["text": ["type": "string"], "session": ["type": "string"]],
        "required": ["text"],
    ]
)

private func opened(_ socket: FakeSocket, timeout: Duration = .seconds(2)) async throws -> RealtimeConnection {
    let connection = RealtimeConnection(
        transport: socket, apiKey: "test-key", model: "eleven_realtime_v1_mini", speed: 1.1, ackTimeout: timeout)
    try await connection.open(instructions: "Relay.", tools: [sendTask], voice: "voice-1")
    return connection
}

@Test func openSendsSessionUpdateWithToolsAndWaitsForAck() async throws {
    let socket = FakeSocket()
    let connection = try await opened(socket)
    #expect(socket.connectedURL?.absoluteString
        == "wss://api.elevenlabs.io/v1/convai/realtime?model=eleven_realtime_v1_mini")
    #expect(socket.connectedHeaders == ["xi-api-key": "test-key"])
    let update = try #require(socket.sentJSON.first)
    #expect(update["type"] as? String == "session.update")
    let session = try #require(update["session"] as? [String: Any])
    #expect(session["type"] as? String == "realtime")
    #expect(session["model"] as? String == "eleven_realtime_v1_mini")
    #expect(session["instructions"] as? String == "Relay.")
    let tools = try #require(session["tools"] as? [[String: Any]])
    #expect(tools[0]["name"] as? String == "send_task")
    #expect(tools[0]["type"] as? String == "function")
    let audio = try #require(session["audio"] as? [String: Any])
    let output = try #require(audio["output"] as? [String: Any])
    #expect(output["voice"] as? String == "voice-1")
    #expect(output["speed"] as? Double == 1.1)
    let input = try #require(audio["input"] as? [String: Any])
    #expect(input["turn_detection"] is NSNull, "push-to-talk: no server turn detection")
    await connection.close()
}

@Test func openFailsWhenNoAckArrives() async throws {
    let socket = FakeSocket(autoAck: false)
    socket.push(#"{"type":"session.created"}"#)
    let connection = RealtimeConnection(
        transport: socket, apiKey: "k", model: "m", ackTimeout: .milliseconds(100))
    await #expect(throws: RealtimeError.timedOut) {
        try await connection.open(instructions: "x", tools: [], voice: "v")
    }
    await connection.close()
}

@Test func socketCloseDuringOpenCarriesTheReason() async throws {
    let socket = FakeSocket(autoAck: false)
    socket.push(#"{"type":"session.created"}"#)
    let connection = RealtimeConnection(transport: socket, apiKey: "k", model: "m", ackTimeout: .seconds(2))
    Task { try? await Task.sleep(for: .milliseconds(50)); socket.pushClose(code: 4001) }
    await #expect(throws: RealtimeError.closed(code: 4001, reason: "API key or secret rejected")) {
        try await connection.open(instructions: "x", tools: [], voice: "v")
    }
}

@Test func updateWaitsForSessionUpdatedAndResendsConfig() async throws {
    let socket = FakeSocket()
    let connection = try await opened(socket)
    try await connection.update(instructions: "Relay.\nNews: tests fail.")
    let last = try #require(socket.sentJSON.last)
    #expect(last["type"] as? String == "session.update")
    let session = try #require(last["session"] as? [String: Any])
    #expect(session["instructions"] as? String == "Relay.\nNews: tests fail.")
    #expect((session["tools"] as? [[String: Any]])?.first?["name"] as? String == "send_task")
    await connection.close()
}

@Test func audioIsBase64InAppendEvent() async throws {
    let socket = FakeSocket()
    let connection = try await opened(socket)
    let pcm = Data([0x01, 0x02, 0xFF, 0x7F])
    await connection.appendAudio(pcm)
    let event = try #require(socket.sentJSON.last)
    #expect(event["type"] as? String == "input_audio_buffer.append")
    #expect(event["audio"] as? String == pcm.base64EncodedString())
    await connection.commitAudio()
    #expect(socket.sentJSON.last?["type"] as? String == "input_audio_buffer.commit")
    await connection.respond()
    #expect(socket.sentJSON.last?["type"] as? String == "response.create")
    await connection.close()
}

@Test func nudgeSendsFixedItemThenResponseCreate() async throws {
    let socket = FakeSocket()
    let connection = try await opened(socket)
    await connection.nudgeNews()
    let frames = socket.sentJSON.suffix(2)
    let item = try #require(frames.first)
    #expect(item["type"] as? String == "conversation.item.create")
    let message = try #require(item["item"] as? [String: Any])
    #expect(message["type"] as? String == "message")
    #expect(message["role"] as? String == "user")
    let content = try #require((message["content"] as? [[String: Any]])?.first)
    #expect(content["type"] as? String == "input_text")
    #expect(content["text"] as? String == "(Claude Code news arrived.)")
    let create = try #require(frames.last)
    #expect(create["type"] as? String == "response.create")
    #expect(create["response"] == nil)
    await connection.close()
}

@Test func toolResultAndCancelAreSent() async throws {
    let socket = FakeSocket()
    let connection = try await opened(socket)
    await connection.sendToolResult(callId: "call_1", output: "sent")
    let frames = socket.sentJSON.suffix(2)
    let item = try #require(frames.first?["item"] as? [String: Any])
    #expect(item["type"] as? String == "function_call_output")
    #expect(item["call_id"] as? String == "call_1")
    #expect(item["output"] as? String == "sent")
    #expect(frames.last?["type"] as? String == "response.create")
    await connection.cancelResponse()
    #expect(socket.sentJSON.last?["type"] as? String == "response.cancel")
    await connection.close()
}

private func nextEvent(_ connection: RealtimeConnection, skipping: (ServerEvent) -> Bool) async -> ServerEvent? {
    for await event in connection.events where !skipping(event) { return event }
    return nil
}

@Test func functionCallDoneIsParsed() async throws {
    let socket = FakeSocket()
    let connection = try await opened(socket)
    socket.push(#"{"type":"response.function_call_arguments.done","call_id":"call_9","name":"send_task","arguments":"{\"text\":\"hi\"}"}"#)
    let event = await nextEvent(connection) { if case .functionCall = $0 { false } else { true } }
    #expect(event == .functionCall(callId: "call_9", name: "send_task", arguments: #"{"text":"hi"}"#))
    await connection.close()
}

@Test func otherServerEventsAreParsed() async throws {
    let socket = FakeSocket()
    let connection = try await opened(socket)
    let pcm = Data([9, 8, 7])
    socket.push(#"{"type":"input_audio_buffer.speech_started"}"#)
    socket.push(#"{"type":"response.output_audio.delta","delta":"\#(pcm.base64EncodedString())"}"#)
    socket.push(#"{"type":"response.output_audio_transcript.delta","delta":"Hello"}"#)
    socket.push(#"{"type":"conversation.item.input_audio_transcription.completed","transcript":"run tests"}"#)
    socket.push(#"{"type":"response.done"}"#)
    socket.push(#"{"type":"error","error":{"message":"bad things"}}"#)
    socket.push(#"{"type":"rate_limits.updated"}"#)
    socket.pushClose(code: 4003)
    var seen: [ServerEvent] = []
    for await event in connection.events { seen.append(event) }
    #expect(seen.contains(.speechStarted))
    #expect(seen.contains(.audioDelta(pcm)))
    #expect(seen.contains(.transcriptDelta("Hello")))
    #expect(seen.contains(.operatorTranscript("run tests")))
    #expect(seen.contains(.responseDone))
    #expect(seen.contains(.error("bad things")))
    #expect(seen.contains(.other("rate_limits.updated")))
    #expect(seen.last == .closed(code: 4003, reason: "Realtime not enabled for this workspace"))
}

@Test func closeCodesMapToReasons() {
    #expect(closeReason(code: 4001) == "API key or secret rejected")
    #expect(closeReason(code: 4003) == "Realtime not enabled for this workspace")
    #expect(closeReason(code: 1006) == "Connection closed (code 1006)")
}

@Test func overlappingUpdatesBothComplete() async throws {
    let socket = FakeSocket()
    let connection = try await opened(socket)
    async let first: Void = connection.update(instructions: "one")
    async let second: Void = connection.update(instructions: "two")
    try await first
    try await second
    let updates = socket.sentJSON.filter { $0["type"] as? String == "session.update" }
    #expect(updates.count == 3)
    await connection.close()
}

@Test func serverErrorDuringOpenThrowsPromptlyWithMessage() async throws {
    let socket = FakeSocket(autoAck: false)
    socket.push(#"{"type":"session.created"}"#)
    socket.push(#"{"type":"error","error":{"message":"bad session config"}}"#)
    let connection = RealtimeConnection(transport: socket, apiKey: "k", model: "m", ackTimeout: .seconds(5))
    let start = ContinuousClock.now
    await #expect(throws: RealtimeError.server("bad session config")) {
        try await connection.open(instructions: "x", tools: [], voice: "v")
    }
    #expect(ContinuousClock.now - start < .seconds(2))
}

@Test func serverErrorDuringUpdateThrowsPromptlyWithMessage() async throws {
    let socket = FakeSocket()
    let connection = RealtimeConnection(transport: socket, apiKey: "k", model: "m", ackTimeout: .seconds(5))
    try await connection.open(instructions: "x", tools: [], voice: "v")
    socket.autoAck = false
    let start = ContinuousClock.now
    let pending = Task { try await connection.update(instructions: "z") }
    try await Task.sleep(for: .milliseconds(50))
    socket.push(#"{"type":"error","error":{"message":"rejected"}}"#)
    await #expect(throws: RealtimeError.server("rejected")) { try await pending.value }
    #expect(ContinuousClock.now - start < .seconds(2))
    await connection.close()
}
