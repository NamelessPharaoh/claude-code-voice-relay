import Foundation

/// `SocketTransport` over `URLSessionWebSocketTask`.
public final class URLSessionSocket: SocketTransport, @unchecked Sendable {
    private let lock = NSLock()
    private var task: URLSessionWebSocketTask?
    private let session: URLSession

    public init(session: URLSession = URLSession(configuration: .ephemeral)) {
        self.session = session
    }

    public func connect(url: URL, headers: [String: String]) async throws {
        var request = URLRequest(url: url)
        for (name, value) in headers { request.setValue(value, forHTTPHeaderField: name) }
        let task = session.webSocketTask(with: request)
        lock.withLock { self.task = task }
        task.resume()
    }

    public func send(_ text: String) async throws {
        try await currentTask().send(.string(text))
    }

    public func receive() async throws -> String {
        let task = try currentTask()
        do {
            switch try await task.receive() {
            case .string(let text): return text
            case .data(let data): return String(decoding: data, as: UTF8.self)
            @unknown default: return ""
            }
        } catch {
            if task.closeCode != .invalid {
                let reason = task.closeReason.map { String(decoding: $0, as: UTF8.self) } ?? ""
                throw SocketClosed(code: task.closeCode.rawValue, reason: reason)
            }
            throw error
        }
    }

    public func close() {
        lock.withLock { task }?.cancel(with: .normalClosure, reason: nil)
    }

    private func currentTask() throws -> URLSessionWebSocketTask {
        guard let task = lock.withLock({ self.task }) else { throw URLError(.notConnectedToInternet) }
        return task
    }
}
