import Foundation

public protocol SocketTransport: Sendable {
    func connect(url: URL, headers: [String: String]) async throws
    func send(_ text: String) async throws
    /// Returns the next text frame. Throws `SocketClosed` when the peer closes.
    func receive() async throws -> String
    func close()
}

public enum RealtimeError: Error, Equatable, Sendable {
    case timedOut
    case closed(code: Int, reason: String)
    case notOpen
    case server(String)
}

/// ElevenLabs Realtime session (OpenAI GA Realtime wire protocol).
/// Every `session.update` is acknowledged by `session.updated`; `open` and `update` wait for it.
public actor RealtimeConnection {
    public nonisolated let events: AsyncStream<ServerEvent>

    private let transport: any SocketTransport
    private let apiKey: String
    private let model: String
    private let speed: Double
    private let ackTimeout: Duration
    private let continuation: AsyncStream<ServerEvent>.Continuation

    private var tools: [ToolSpec] = []
    private var voice = ""
    private var pump: Task<Void, Never>?
    private var seen: Set<String> = []
    private var waiters: [(id: Int, type: String, continuation: CheckedContinuation<Void, Error>)] = []
    private var pendingError: String?
    private var nextWaiterID = 0
    private var closure: (code: Int, reason: String)?
    private var isOpen = false

    public init(transport: any SocketTransport, apiKey: String, model: String, speed: Double = 1.0, ackTimeout: Duration = .seconds(10)) {
        self.transport = transport
        self.apiKey = apiKey
        self.model = model
        self.speed = speed
        self.ackTimeout = ackTimeout
        (events, continuation) = AsyncStream.makeStream()
    }

    public func open(instructions: String, tools: [ToolSpec], voice: String) async throws {
        self.tools = tools
        self.voice = voice
        pendingError = nil
        let url = URL(string: "wss://api.elevenlabs.io/v1/convai/realtime?model=\(model)")!
        try await transport.connect(url: url, headers: ["xi-api-key": apiKey])
        pump = Task { [weak self] in await self?.runPump() }
        isOpen = true
        do {
            try await waitFor("session.created")
            try await sendSessionUpdate(instructions: instructions)
        } catch {
            await close()
            throw error
        }
    }

    public func update(instructions: String) async throws {
        guard isOpen else { throw RealtimeError.notOpen }
        pendingError = nil
        try await sendSessionUpdate(instructions: instructions)
    }

    public func appendAudio(_ pcm: Data) async {
        await send(["type": "input_audio_buffer.append", "audio": pcm.base64EncodedString()])
    }

    public func commitAudio() async {
        await send(["type": "input_audio_buffer.commit"])
    }

    /// Asks the model to answer the committed turn (turn detection is off).
    public func respond() async {
        await send(["type": "response.create"])
    }

    /// Fixed trigger. The news itself is only ever in the session instructions.
    public func nudgeNews() async {
        await send(userItem(text: "(Claude Code news arrived.)"))
        await send(["type": "response.create"])
    }

    public func sendToolResult(callId: String, output: String) async {
        await send(["type": "conversation.item.create",
                    "item": ["type": "function_call_output", "call_id": callId, "output": output]])
        await send(["type": "response.create"])
    }

    public func cancelResponse() async {
        await send(["type": "response.cancel"])
    }

    public func close() async {
        pump?.cancel()
        pump = nil
        isOpen = false
        finishClosed(code: 1000, reason: "closed by client")
        transport.close()
    }

    // MARK: - Sending

    private func userItem(text: String) -> [String: Any] {
        ["type": "conversation.item.create",
         "item": ["type": "message", "role": "user",
                  "content": [["type": "input_text", "text": text]]]]
    }

    private func sendSessionUpdate(instructions: String) async throws {
        var session: [String: Any] = [
            "type": "realtime",
            "model": model,
            "instructions": instructions,
            "tools": tools.map(\.wireObject),
            "tool_choice": "auto",
            "output_modalities": ["audio"],
        ]
        // Push-to-talk: the app commits each turn and asks for the reply itself.
        session["audio"] = ["input": ["turn_detection": NSNull()], "output": ["voice": voice, "speed": speed]]
        // Mark the ack as not yet seen before sending, so a fast reply is never missed.
        seen.remove("session.updated")
        try await transport.send(encode(["type": "session.update", "session": session]))
        try await waitFor("session.updated")
    }

    private func send(_ object: [String: Any]) async {
        do {
            try await transport.send(encode(object))
        } catch {
            continuation.yield(.error("send failed: \(error.localizedDescription)"))
        }
    }

    private func encode(_ object: [String: Any]) -> String {
        let data = (try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])) ?? Data("{}".utf8)
        return String(decoding: data, as: UTF8.self)
    }

    // MARK: - Receiving

    private func runPump() async {
        while !Task.isCancelled {
            do {
                handle(try await transport.receive())
            } catch let closed as SocketClosed {
                finishClosed(code: closed.code, reason: closed.reason)
                return
            } catch {
                if !Task.isCancelled { finishClosed(code: 1006, reason: error.localizedDescription) }
                return
            }
        }
    }

    private func handle(_ raw: String) {
        let (type, event) = parseServerFrame(raw)
        seen.insert(type)
        if type == "error", case .error(let message) = event {
            pendingError = message
            failWaiters(RealtimeError.server(message))
        } else if let index = waiters.firstIndex(where: { $0.type == type }) {
            waiters.remove(at: index).continuation.resume()
        }
        continuation.yield(event)
    }

    private func finishClosed(code: Int, reason: String) {
        guard closure == nil else { return }
        let text = displayCloseReason(code: code, serverReason: reason)
        closure = (code, text)
        isOpen = false
        failWaiters(RealtimeError.closed(code: code, reason: text))
        continuation.yield(.closed(code: code, reason: text))
        continuation.finish()
    }

    // MARK: - Waiting

    private func waitFor(_ type: String) async throws {
        if let pendingError { throw RealtimeError.server(pendingError) }
        if seen.contains(type) { return }
        if let closure { throw RealtimeError.closed(code: closure.code, reason: closure.reason) }
        nextWaiterID += 1
        let id = nextWaiterID
        let timeout = ackTimeout
        let timer = Task { [weak self] in
            try? await Task.sleep(for: timeout)
            await self?.expire(id)
        }
        defer { timer.cancel() }
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            waiters.append((id, type, cont))
        }
    }

    private func expire(_ id: Int) {
        guard let index = waiters.firstIndex(where: { $0.id == id }) else { return }
        waiters.remove(at: index).continuation.resume(throwing: RealtimeError.timedOut)
    }

    private func failWaiters(_ error: RealtimeError) {
        let pending = waiters
        waiters = []
        for waiter in pending { waiter.continuation.resume(throwing: error) }
    }
}
