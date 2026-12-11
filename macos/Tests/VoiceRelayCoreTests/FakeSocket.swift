import Foundation
@testable import VoiceRelayCore

/// In-memory socket. Tests push server frames in and read client frames out.
final class FakeSocket: SocketTransport, @unchecked Sendable {
    private let lock = NSLock()
    private var frames: [String] = []
    private let continuation: AsyncThrowingStream<String, Error>.Continuation
    nonisolated(unsafe) private var iterator: AsyncThrowingStream<String, Error>.AsyncIterator
    private(set) var connectedURL: URL?
    private(set) var connectedHeaders: [String: String] = [:]
    private(set) var closeCalls = 0

    /// Reply `session.created` on connect and `session.updated` to each `session.update`.
    var autoAck: Bool {
        get { lock.withLock { _autoAck } }
        set { lock.withLock { _autoAck = newValue } }
    }
    private var _autoAck: Bool

    init(autoAck: Bool = true) {
        self._autoAck = autoAck
        let (stream, continuation) = AsyncThrowingStream<String, Error>.makeStream()
        self.continuation = continuation
        self.iterator = stream.makeAsyncIterator()
    }

    var sent: [String] { lock.withLock { frames } }

    var sentJSON: [[String: Any]] {
        sent.compactMap { try? JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any] }
    }

    func push(_ json: String) { continuation.yield(json) }
    func pushClose(code: Int, reason: String = "") {
        continuation.finish(throwing: SocketClosed(code: code, reason: reason))
    }

    func connect(url: URL, headers: [String: String]) async throws {
        lock.withLock { connectedURL = url; connectedHeaders = headers }
        if autoAck { push(#"{"type":"session.created"}"#) }
    }

    func send(_ text: String) async throws {
        lock.withLock { frames.append(text) }
        if autoAck, text.contains(#""type":"session.update""#) || text.contains(#""type" : "session.update""#) {
            push(#"{"type":"session.updated"}"#)
        }
    }

    func receive() async throws -> String {
        guard let next = try await iterator.next() else { throw SocketClosed(code: 1000, reason: "") }
        return next
    }

    func close() {
        lock.withLock { closeCalls += 1 }
        continuation.finish()
    }
}
