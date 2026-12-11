import Foundation
import HTTPTypes
import Hummingbird
import Security
import ServiceLifecycle

#if canImport(Darwin)
import Darwin
#endif

/// A refusal with the status and text the hook sees. Thrown by the routes, mapped by `BridgeGuard`.
struct Refusal: Error {
    let status: HTTPResponse.Status
    let message: String
}

private let sessionHeader = HTTPField.Name("x-claude-session")!
private let maxBody = 4 << 20

/// Refuses a request whose Host or Origin is not this server (a website in the browser cannot
/// reach the bridge, and DNS rebinding fails), and turns a `Refusal` into its response.
struct BridgeGuard<Context: RequestContext>: RouterMiddleware {
    let hosts: Set<String>

    init(port: Int) {
        hosts = ["127.0.0.1:\(port)", "localhost:\(port)"]
    }

    func handle(_ request: Request, context: Context, next: (Request, Context) async throws -> Response) async throws -> Response {
        let host = request.head.authority
        let origin = request.headers[.origin]
        guard let host, hosts.contains(host), origin == nil || hosts.contains(where: { "http://\($0)" == origin }) else {
            return text(.forbidden, "expected a request from this computer")
        }
        do {
            return try await next(request, context)
        } catch let refusal as Refusal {
            return text(refusal.status, refusal.message)
        }
    }
}

private func text(_ status: HTTPResponse.Status, _ message: String) -> Response {
    var headers = HTTPFields()
    headers[.contentType] = "text/plain; charset=utf-8"
    return Response(status: status, headers: headers, body: .init(byteBuffer: .init(string: message)))
}

private func json(_ object: [String: Any]) -> Response {
    let data = (try? JSONSerialization.data(withJSONObject: object)) ?? Data("{}".utf8)
    var headers = HTTPFields()
    headers[.contentType] = "application/json"
    return Response(status: .ok, headers: headers, body: .init(byteBuffer: .init(data: data)))
}

private let noContent = Response(status: .noContent)

/// The local HTTP side of the Claude Code plugin: the routes `hooks/register.ts` calls.
public final class BridgeServer: @unchecked Sendable {
    private let port: Int
    private let token: String
    private let registry: SessionRegistry
    private let events: AsyncStream<BridgeEvent>.Continuation
    private let pollTimeout: Duration
    private let lock = NSLock()
    private var serving: (group: ServiceGroup, task: Task<Void, Never>)?
    private var polls: [UUID: Task<Command?, Never>] = [:]

    /// `pollTimeout` is how long `/claude/next` holds a request; the hook expects 25 s.
    public init(
        port: Int,
        token: String,
        registry: SessionRegistry,
        events: AsyncStream<BridgeEvent>.Continuation,
        pollTimeout: Duration = .seconds(25)
    ) {
        self.port = port
        self.token = token
        self.registry = registry
        self.events = events
        self.pollTimeout = pollTimeout
    }

    /// Binds 127.0.0.1:port and returns once it listens. Throws when the port is taken.
    public func start() async throws {
        let (outcome, report) = AsyncStream<(any Error)?>.makeStream()
        let app = Application(
            router: makeRouter(),
            configuration: .init(address: .hostname("127.0.0.1", port: port)),
            onServerRunning: { _ in report.yield(nil) }
        )
        let group = ServiceGroup(services: [app], logger: app.logger)
        let task = Task {
            do {
                try await group.run()
            } catch {
                report.yield(error)
            }
            report.finish()
        }
        lock.withLock { serving = (group, task) }
        for await failure in outcome {
            if let failure { throw failure }
            return
        }
        throw BridgeError.notStarted
    }

    /// Stops listening and ends the open long-polls.
    public func stop() async {
        let running = lock.withLock { () -> (group: ServiceGroup, task: Task<Void, Never>)? in
            defer { serving = nil }
            return serving
        }
        guard let running else { return }
        for poll in lock.withLock({ Array(polls.values) }) { poll.cancel() }  // else shutdown waits out the polls
        await running.group.triggerGracefulShutdown()
        await running.task.value
    }

    public enum BridgeError: Error { case notStarted }

    // MARK: - Routes

    private func makeRouter() -> Router<BasicRequestContext> {
        let router = Router(context: BasicRequestContext.self)
        router.add(middleware: BridgeGuard(port: port))

        router.get("claude/health") { _, _ in
            // `server` tells the hook it talks to the app, which takes voice decisions; the Python
            // server sends no `server` field.
            json(["service": "voice-relay", "server": "app", "problems": [String]()])
        }
        router.post("claude/link") { request, _ in
            try self.authorize(request)
            let id = try self.sessionID(request)
            let body = try await self.body(request)
            let name = try self.string(body, "name")
            let folder = try self.string(body, "cwd", default: "")
            let (session, isNew) = await self.registry.link(id: id, name: name, folder: folder)
            if isNew {
                await self.registry.wantHistory(id: id)
                await self.registry.release(id: id)
                self.events.yield(.linked(session))
            }
            return json(["name": session.name])
        }
        router.post("claude/unlink") { request, _ in
            try self.authorize(request)
            let id = try self.sessionID(request)
            if await self.registry.unlink(id: id) { self.events.yield(.unlinked(id)) }
            return noContent
        }
        router.get("claude/next") { request, _ in
            let id = try await self.linked(request)
            // A hook that disconnects mid-poll must not leave a waiter behind to swallow the next command.
            let command = try await request.body.withCancellationOnInboundClose {
                await self.poll(id)
            }
            guard let command else { return noContent }
            let data = try JSONEncoder().encode(command)
            var headers = HTTPFields()
            headers[.contentType] = "application/json"
            return Response(status: .ok, headers: headers, body: .init(byteBuffer: .init(data: data)))
        }
        router.post("claude/progress") { request, _ in
            let id = try await self.linked(request)
            let line = try self.string(try await self.body(request), "line")
            await self.registry.setRunning(id: id, true)
            await self.registry.setWaiting(id: id, false)
            await self.registry.setAtScreen(id: id, false)
            self.events.yield(.progress(id: id, line: line))
            return noContent
        }
        router.post("claude/context") { request, _ in
            let id = try await self.linked(request)
            let history = try self.string(try await self.body(request), "history")
            self.events.yield(.context(id: id, history: history))
            return noContent
        }
        router.post("claude/typed") { request, _ in
            let id = try await self.linked(request)
            let text = try self.string(try await self.body(request), "text")
            await self.registry.setRunning(id: id, true)
            self.events.yield(.typed(id: id, text: text))
            return noContent
        }
        router.post("claude/waiting") { request, _ in
            let id = try await self.linked(request)
            let body = try await self.body(request)
            let prompt = try self.string(body, "id", default: "")
            if body["cleared"] as? Bool == true {
                // The prompt fell through to the screen: Claude Code stays stopped there.
                await self.registry.setWaiting(id: id, false)
                await self.registry.setAtScreen(id: id, true)
                self.events.yield(.cleared(id: id, prompt: prompt))
                return noContent
            }
            let action = try self.string(body, "action")
            await self.registry.setAtScreen(id: id, false)
            await self.registry.setWaiting(id: id, true)
            self.events.yield(.waiting(id: id, action: action, prompt: prompt))
            return noContent
        }
        router.post("claude/answer") { request, _ in
            let id = try await self.linked(request)
            let answer = try self.string(try await self.body(request), "answer")
            await self.registry.setRunning(id: id, false)
            await self.registry.setWaiting(id: id, false)
            await self.registry.setAtScreen(id: id, false)
            self.events.yield(.answer(id: id, text: answer))
            return noContent
        }
        router.post("desktop/open") { request, _ in
            try self.authorize(request)
            switch try self.string(try await self.body(request), "page") {
            case "client": self.events.yield(.openPanel)
            case "settings": self.events.yield(.openSettings)
            default: throw Refusal(status: .badRequest, message: "page: expected client or settings")
            }
            return noContent
        }
        router.post("desktop/quit") { request, _ in
            try self.authorize(request)
            self.events.yield(.quit)
            return noContent
        }
        return router
    }

    /// One long-poll. Cancelling the caller, or `stop()`, ends it and frees its waiter in the registry.
    private func poll(_ id: String) async -> Command? {
        let key = UUID()
        let task = Task { await self.registry.next(id: id, timeout: self.pollTimeout) }
        lock.withLock { polls[key] = task }
        defer { lock.withLock { polls[key] = nil } }
        return await withTaskCancellationHandler { await task.value } onCancel: { task.cancel() }
    }

    // MARK: - Request checks

    private func authorize(_ request: Request) throws {
        let given = Array((request.headers[.authorization] ?? "").utf8)
        let wanted = Array("Bearer \(token)".utf8)
        var difference = given.count ^ wanted.count
        for index in 0..<min(given.count, wanted.count) { difference |= Int(given[index] ^ wanted[index]) }
        guard difference == 0 else {
            throw Refusal(status: .unauthorized, message: "authorization: expected 'Bearer <the token file>'")
        }
    }

    private func sessionID(_ request: Request) throws -> String {
        guard let id = request.headers[sessionHeader], !id.isEmpty else {
            throw Refusal(status: .badRequest, message: "x-claude-session: expected a Claude Code session id")
        }
        return id
    }

    /// The session id of an authorized request from a linked session. 409 is the hook's cue to link again.
    private func linked(_ request: Request) async throws -> String {
        try authorize(request)
        let id = try sessionID(request)
        guard await registry.all().contains(where: { $0.id == id }) else {
            throw Refusal(status: .conflict, message: "x-claude-session: expected a linked session")
        }
        return id
    }

    private func body(_ request: Request) async throws -> [String: Any] {
        var request = request
        let buffer = try await request.collectBody(upTo: maxBody)
        guard buffer.readableBytes > 0 else { return [:] }
        guard let object = try? JSONSerialization.jsonObject(with: Data(buffer.readableBytesView)) else {
            throw Refusal(status: .badRequest, message: "body: expected JSON")
        }
        guard let body = object as? [String: Any] else {
            throw Refusal(status: .badRequest, message: "body: expected a JSON object")
        }
        return body
    }

    private func string(_ body: [String: Any], _ field: String, default fallback: String? = nil) throws -> String {
        guard let value = body[field] ?? fallback as Any?, let text = value as? String else {
            throw Refusal(status: .badRequest, message: "\(field): expected a string")
        }
        return text
    }
}

// MARK: - Taking the port

/// Frees `port` for the bridge: asks a running Python voice server to quit, then waits up to
/// 5 s for the port. True when it is free. `token` is the bearer token that server expects; it is
/// sent only to a server whose `/claude/health` says it is voice-relay. Any other server is left alone.
public func takePort(_ port: Int, token: String = "") async -> Bool {
    if portIsFree(port) { return true }
    guard await isVoiceRelay(port) else { return false }
    var request = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/desktop/quit")!)
    request.httpMethod = "POST"
    request.timeoutInterval = 2
    if !token.isEmpty { request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
    _ = try? await URLSession.shared.data(for: request)
    for _ in 0..<50 {
        if portIsFree(port) { return true }
        try? await Task.sleep(for: .milliseconds(100))
    }
    return portIsFree(port)
}

/// True when the server on `port` answers `/claude/health` with `"service": "voice-relay"`.
private func isVoiceRelay(_ port: Int) async -> Bool {
    var request = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/claude/health")!)
    request.timeoutInterval = 2
    guard let (data, response) = try? await URLSession.shared.data(for: request),
          (response as? HTTPURLResponse)?.statusCode == 200,
          let body = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    else { return false }
    return body["service"] as? String == "voice-relay"
}

func portIsFree(_ port: Int) -> Bool {
    let descriptor = socket(AF_INET, SOCK_STREAM, 0)
    guard descriptor >= 0 else { return false }
    defer { close(descriptor) }
    var reuse: Int32 = 1
    setsockopt(descriptor, SOL_SOCKET, SO_REUSEADDR, &reuse, socklen_t(MemoryLayout<Int32>.size))
    var address = sockaddr_in()
    address.sin_family = sa_family_t(AF_INET)
    address.sin_port = in_port_t(port).bigEndian
    address.sin_addr.s_addr = inet_addr("127.0.0.1")
    let bound = withUnsafePointer(to: &address) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            bind(descriptor, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
        }
    }
    return bound == 0
}

// MARK: - Port and token

/// The bridge port: `VOICE_RELAY_PORT` when it is a number in 1024...65535, else 7860.
public func bridgePort(environment: [String: String] = ProcessInfo.processInfo.environment) -> Int {
    guard let text = environment["VOICE_RELAY_PORT"], let port = Int(text.trimmingCharacters(in: .whitespaces)),
          (1024...65535).contains(port) else { return 7860 }
    return port
}

/// The bridge token the hook and the Python server share (`~/.config/voice-relay/token`). Creates
/// it, mode 600, as the hex of 16 random bytes when missing or empty. Never log the result.
public func bridgeToken(
    at url: URL = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".config/voice-relay/token")
) throws -> String {
    let manager = FileManager.default
    if manager.fileExists(atPath: url.path) {
        let kept = try String(contentsOf: url, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
        if !kept.isEmpty { return kept }
        // An empty token (a write that failed half way) is no token: make a new one.
        try manager.removeItem(at: url)
    }
    try manager.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    var bytes = [UInt8](repeating: 0, count: 16)
    guard SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess else {
        throw CocoaError(.fileWriteUnknown)
    }
    let hex = bytes.map { String(format: "%02x", $0) }.joined()
    // Created at 600, so the token is never readable by others, not even for a moment.
    let descriptor = open(url.path, O_WRONLY | O_CREAT | O_EXCL, 0o600)
    guard descriptor >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    defer { close(descriptor) }
    let written = hex.withCString { write(descriptor, $0, strlen($0)) }
    guard written == hex.utf8.count else {
        // No half token left behind for the next launch.
        unlink(url.path)
        throw POSIXError(.EIO)
    }
    return hex
}
