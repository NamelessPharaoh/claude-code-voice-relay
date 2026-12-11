import Foundation
import Hummingbird
import Logging
import Testing
@testable import VoiceRelayCore

private let token = "secret"

/// A free port: bind to port 0 and read back what the system gave.
private func freePort() -> Int {
    let descriptor = socket(AF_INET, SOCK_STREAM, 0)
    defer { close(descriptor) }
    var address = sockaddr_in()
    address.sin_family = sa_family_t(AF_INET)
    address.sin_addr.s_addr = inet_addr("127.0.0.1")
    _ = withUnsafePointer(to: &address) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(descriptor, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
    }
    var length = socklen_t(MemoryLayout<sockaddr_in>.size)
    _ = withUnsafeMutablePointer(to: &address) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(descriptor, $0, &length) }
    }
    return Int(UInt16(bigEndian: address.sin_port))
}

/// Reads the bridge's events in order. One reader at a time.
private final class Feed: @unchecked Sendable {
    var iterator: AsyncStream<BridgeEvent>.Iterator
    init(_ stream: AsyncStream<BridgeEvent>) { iterator = stream.makeAsyncIterator() }
}

private struct Bridge: Sendable {
    let server: BridgeServer
    let registry: SessionRegistry
    let port: Int
    let feed: Feed

    func nextEvent() async -> BridgeEvent? { await feed.iterator.next() }
}

private struct Reply {
    let status: Int
    let body: Data
    var json: [String: Any] { (try? JSONSerialization.jsonObject(with: body)) as? [String: Any] ?? [:] }
    var text: String { String(decoding: body, as: UTF8.self) }
}

private func withBridge(
    pollTimeout: Duration = .milliseconds(300),
    _ test: (Bridge) async throws -> Void
) async throws {
    let port = freePort()
    let registry = SessionRegistry()
    let (stream, continuation) = AsyncStream<BridgeEvent>.makeStream()
    let server = BridgeServer(port: port, token: token, registry: registry, events: continuation, pollTimeout: pollTimeout)
    try await server.start()
    let bridge = Bridge(server: server, registry: registry, port: port, feed: Feed(stream))
    do {
        try await test(bridge)
    } catch {
        await server.stop()
        throw error
    }
    await server.stop()
}

private func call(
    _ bridge: Bridge,
    _ method: String = "GET",
    _ path: String,
    session: String? = "s1",
    bearer: String? = token,
    body: [String: Any]? = nil,
    headers: [String: String] = [:]
) async throws -> Reply {
    var request = URLRequest(url: URL(string: "http://127.0.0.1:\(bridge.port)\(path)")!)
    request.httpMethod = method
    if let bearer { request.setValue("Bearer \(bearer)", forHTTPHeaderField: "Authorization") }
    if let session { request.setValue(session, forHTTPHeaderField: "x-claude-session") }
    if let body {
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
    }
    for (name, value) in headers { request.setValue(value, forHTTPHeaderField: name) }
    let (data, response) = try await URLSession(configuration: .ephemeral).data(for: request)
    return Reply(status: (response as! HTTPURLResponse).statusCode, body: data)
}

private func link(_ bridge: Bridge, name: String = "api", cwd: String = "", session: String = "s1") async throws -> Reply {
    try await call(bridge, "POST", "/claude/link", session: session, body: ["name": name, "cwd": cwd])
}

// MARK: - Routes

@Test(.timeLimit(.minutes(1))) func healthNamesTheService() async throws {
    try await withBridge { bridge in
        let reply = try await call(bridge, "GET", "/claude/health", session: nil, bearer: nil)
        #expect(reply.status == 200)
        #expect(reply.text.contains("voice-relay"))
        let viaLocalhost = try await call(bridge, "GET", "/claude/health", session: nil, bearer: nil,
                                          headers: ["Host": "localhost:\(bridge.port)"])
        #expect(viaLocalhost.status == 200)
    }
}

@Test(.timeLimit(.minutes(1))) func linkReturnsName() async throws {
    try await withBridge { bridge in
        let reply = try await link(bridge, name: "api")
        #expect(reply.status == 200)
        #expect(reply.json["name"] as? String == "api")
        #expect(await bridge.nextEvent() == .linked(SessionInfo(id: "s1", name: "api", folder: "")))
        let again = try await link(bridge, name: "api")
        #expect(again.json["name"] as? String == "api")
        #expect(await bridge.registry.all().count == 1)
    }
}

@Test(.timeLimit(.minutes(1))) func linkReleasesTheTaskHeldForItsFolder() async throws {
    try await withBridge { bridge in
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("bridge-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        await bridge.registry.hold(folder: folder.path, text: "run the tests")
        _ = try await link(bridge, cwd: folder.path)
        let history = try await call(bridge, "GET", "/claude/next")
        #expect(history.json["kind"] as? String == "context")
        let task = try await call(bridge, "GET", "/claude/next")
        #expect(task.status == 200)
        #expect(task.json["kind"] as? String == "task")
        #expect(task.json["text"] as? String == "run the tests")
        #expect(await bridge.registry.all().first?.running == true)
    }
}

@Test(.timeLimit(.minutes(1))) func nextLongPollsThenGives204() async throws {
    try await withBridge(pollTimeout: .milliseconds(400)) { bridge in
        _ = try await link(bridge)
        _ = try await call(bridge, "GET", "/claude/next")  // the history request queued by the link
        let started = ContinuousClock.now
        let reply = try await call(bridge, "GET", "/claude/next")
        #expect(reply.status == 204)
        #expect(ContinuousClock.now - started >= .milliseconds(350))
    }
}

@Test(.timeLimit(.minutes(1))) func nextDeliversQueuedTask() async throws {
    try await withBridge(pollTimeout: .seconds(20)) { bridge in
        _ = try await link(bridge)
        _ = try await call(bridge, "GET", "/claude/next")  // the history request
        let polling = Task { try await call(bridge, "GET", "/claude/next") }
        try await Task.sleep(for: .milliseconds(150))
        await bridge.registry.send(id: "s1", Command(kind: .task, text: "build it"))
        let reply = try await polling.value
        #expect(reply.status == 200)
        #expect(reply.json["kind"] as? String == "task")
        #expect(reply.json["text"] as? String == "build it")

        await bridge.registry.send(id: "s1", Command(kind: .abort))
        let queued = try await call(bridge, "GET", "/claude/next")
        #expect(queued.json["kind"] as? String == "abort")
    }
}

@Test(.timeLimit(.minutes(1))) func unknownSessionGets409() async throws {
    try await withBridge { bridge in
        for (method, path) in [("GET", "/claude/next"), ("POST", "/claude/progress"), ("POST", "/claude/answer")] {
            let reply = try await call(bridge, method, path, session: "nobody", body: method == "POST" ? [:] : nil)
            #expect(reply.status == 409, "\(path)")
        }
    }
}

@Test(.timeLimit(.minutes(1))) func missingSessionHeaderGets400() async throws {
    try await withBridge { bridge in
        try #expect(await call(bridge, "GET", "/claude/next", session: nil).status == 400)
        try #expect(await call(bridge, "POST", "/claude/link", body: ["cwd": ""]).status == 400)  // no name
    }
}

@Test(.timeLimit(.minutes(1))) func wrongTokenGets401() async throws {
    try await withBridge { bridge in
        try #expect(await call(bridge, "POST", "/claude/link", bearer: "wrong", body: ["name": "api"]).status == 401)
        try #expect(await call(bridge, "POST", "/claude/link", bearer: nil, body: ["name": "api"]).status == 401)
        try #expect(await call(bridge, "GET", "/claude/next", bearer: "secre").status == 401)
        #expect(await bridge.registry.all().isEmpty)
    }
}

@Test(.timeLimit(.minutes(1))) func foreignOriginGets403() async throws {
    try await withBridge { bridge in
        let reply = try await call(bridge, "GET", "/claude/health", session: nil, bearer: nil,
                                   headers: ["Origin": "https://evil.example"])
        #expect(reply.status == 403)
        let own = try await call(bridge, "GET", "/claude/health", session: nil, bearer: nil,
                                 headers: ["Origin": "http://127.0.0.1:\(bridge.port)"])
        #expect(own.status == 200)
    }
}

@Test(.timeLimit(.minutes(1))) func foreignHostGets403() async throws {
    try await withBridge { bridge in
        let reply = try await call(bridge, "GET", "/claude/health", session: nil, bearer: nil,
                                   headers: ["Host": "evil.example:\(bridge.port)"])
        #expect(reply.status == 403)
        let wrongPort = try await call(bridge, "GET", "/claude/health", session: nil, bearer: nil,
                                       headers: ["Host": "127.0.0.1:1"])
        #expect(wrongPort.status == 403)
    }
}

// MARK: - Events

@Test(.timeLimit(.minutes(1))) func answerEmitsEvent() async throws {
    try await withBridge { bridge in
        _ = try await link(bridge)
        _ = await bridge.nextEvent()
        let reply = try await call(bridge, "POST", "/claude/answer", body: ["answer": "done"])
        #expect(reply.status == 204)
        #expect(await bridge.nextEvent() == .answer(id: "s1", text: "done"))
    }
}

@Test(.timeLimit(.minutes(1))) func reportsEmitEventsAndTrackState() async throws {
    try await withBridge { bridge in
        _ = try await link(bridge)
        _ = await bridge.nextEvent()
        try #expect(await call(bridge, "POST", "/claude/progress", body: ["line": "reading"]).status == 204)
        #expect(await bridge.nextEvent() == .progress(id: "s1", line: "reading"))
        #expect(await bridge.registry.all().first?.running == true)

        try #expect(await call(bridge, "POST", "/claude/waiting", body: ["action": "Bash git push"]).status == 204)
        #expect(await bridge.nextEvent() == .waiting(id: "s1", action: "Bash git push"))
        #expect(await bridge.registry.all().first?.waiting == true)

        try #expect(await call(bridge, "POST", "/claude/waiting", body: ["action": "Bash ls", "id": "p1"]).status == 204)
        #expect(await bridge.nextEvent() == .waiting(id: "s1", action: "Bash ls", prompt: "p1"))
        try #expect(
            await call(bridge, "POST", "/claude/waiting", body: ["action": "", "id": "p1", "cleared": true]).status == 204)
        #expect(await bridge.nextEvent() == .cleared(id: "s1", prompt: "p1"))
        #expect(await bridge.registry.all().first?.waiting == false)

        try #expect(await call(bridge, "POST", "/claude/typed", body: ["text": "hello"]).status == 204)
        #expect(await bridge.nextEvent() == .typed(id: "s1", text: "hello"))

        try #expect(await call(bridge, "POST", "/claude/context", body: ["history": "Operator: hi"]).status == 204)
        #expect(await bridge.nextEvent() == .context(id: "s1", history: "Operator: hi"))

        try #expect(await call(bridge, "POST", "/claude/answer", body: ["answer": "ok"]).status == 204)
        _ = await bridge.nextEvent()
        let info = await bridge.registry.all().first
        #expect(info?.running == false && info?.waiting == false)
    }
}

@Test(.timeLimit(.minutes(1))) func badBodyGets400() async throws {
    try await withBridge { bridge in
        _ = try await link(bridge)
        try #expect(await call(bridge, "POST", "/claude/answer", body: [:]).status == 400)
        try #expect(await call(bridge, "POST", "/claude/answer", body: ["answer": 5]).status == 400)
    }
}

@Test(.timeLimit(.minutes(1))) func unlinkAndDesktopRoutesEmitEvents() async throws {
    try await withBridge { bridge in
        _ = try await link(bridge)
        _ = await bridge.nextEvent()
        try #expect(await call(bridge, "POST", "/claude/unlink").status == 204)
        #expect(await bridge.nextEvent() == .unlinked("s1"))
        #expect(await bridge.registry.all().isEmpty)

        try #expect(await call(bridge, "POST", "/desktop/open", session: nil, body: ["page": "client"]).status == 204)
        #expect(await bridge.nextEvent() == .openPanel)
        try #expect(await call(bridge, "POST", "/desktop/open", session: nil, body: ["page": "settings"]).status == 204)
        #expect(await bridge.nextEvent() == .openSettings)
        try #expect(await call(bridge, "POST", "/desktop/open", session: nil, body: ["page": "x"]).status == 400)
        try #expect(await call(bridge, "POST", "/desktop/quit", session: nil).status == 204)
        #expect(await bridge.nextEvent() == .quit)
        try #expect(await call(bridge, "POST", "/desktop/quit", session: nil, bearer: "wrong").status == 401)
    }
}

// MARK: - Cancelled long-polls

@Test(.timeLimit(.minutes(1))) func disconnectedPollDoesNotSwallowTheNextCommand() async throws {
    try await withBridge(pollTimeout: .seconds(20)) { bridge in
        _ = try await link(bridge)
        _ = try await call(bridge, "GET", "/claude/next")  // the history request
        let abandoned = Task { try await call(bridge, "GET", "/claude/next") }
        try await Task.sleep(for: .milliseconds(200))
        abandoned.cancel()  // the client goes away mid-poll
        try await Task.sleep(for: .milliseconds(300))
        await bridge.registry.send(id: "s1", Command(kind: .task, text: "after the disconnect"))
        let reply = try await call(bridge, "GET", "/claude/next")
        #expect(reply.status == 200)
        #expect(reply.json["text"] as? String == "after the disconnect")
    }
}

@Test(.timeLimit(.minutes(1))) func cancelledNextDoesNotSwallowTheNextCommand() async throws {
    let registry = SessionRegistry()
    _ = await registry.link(id: "s1", name: "api", folder: "")
    let polling = Task { await registry.next(id: "s1", timeout: .seconds(30)) }
    try await Task.sleep(for: .milliseconds(100))
    polling.cancel()
    #expect(await polling.value == nil)
    await registry.send(id: "s1", Command(kind: .task, text: "later"))
    #expect(await registry.next(id: "s1", timeout: .milliseconds(200)) == Command(kind: .task, text: "later"))
}

@Test(.timeLimit(.minutes(1))) func nextCancelledBeforeItStartsDoesNotSwallowEither() async throws {
    let registry = SessionRegistry()
    _ = await registry.link(id: "s1", name: "api", folder: "")
    let polling = Task {
        try? await Task.sleep(for: .seconds(30))  // returns at once: cancelled before the poll starts
        return await registry.next(id: "s1", timeout: .seconds(30))
    }
    polling.cancel()
    #expect(await polling.value == nil)
    await registry.send(id: "s1", Command(kind: .task, text: "later"))
    #expect(await registry.next(id: "s1", timeout: .milliseconds(200)) == Command(kind: .task, text: "later"))
}

@Test(.timeLimit(.minutes(1))) func stopEndsAnOpenPoll() async throws {
    try await withBridge(pollTimeout: .seconds(20)) { bridge in
        _ = try await link(bridge)
        _ = try await call(bridge, "GET", "/claude/next")  // the history request
        let polling = Task { try? await call(bridge, "GET", "/claude/next") }
        try await Task.sleep(for: .milliseconds(150))
        let started = ContinuousClock.now
        await bridge.server.stop()
        #expect(ContinuousClock.now - started < .seconds(5))
        _ = await polling.value
    }
}

// MARK: - Taking the port

private final class Fake: @unchecked Sendable {
    var task: Task<Void, any Error>?
    var authorization: String?
}

@Test(.timeLimit(.minutes(1))) func takePortIsTrueWhenFree() async {
    #expect(await takePort(freePort()))
}

/// A server on `port` that answers `/claude/health` as `service`, and quits 0.2 s after `/desktop/quit`.
private func startFake(port: Int, service: String) async -> Fake {
    let fake = Fake()
    let router = Router()
    router.get("claude/health") { _, _ in
        let data = try JSONSerialization.data(withJSONObject: ["service": service, "problems": [String]()])
        return Response(status: .ok, body: .init(byteBuffer: .init(data: data)))
    }
    router.post("desktop/quit") { request, _ in
        fake.authorization = request.headers[.authorization]
        Task {  // the Python server quits 0.2 s after it answers
            try? await Task.sleep(for: .milliseconds(200))
            fake.task?.cancel()
        }
        return Response(status: .noContent)
    }
    let (running, report) = AsyncStream<Void>.makeStream()
    var quiet = Logger(label: "fake-python-server")  // cancelling a server logs shutdown errors
    quiet.logLevel = .critical
    let app = Application(
        router: router,
        configuration: .init(address: .hostname("127.0.0.1", port: port)),
        onServerRunning: { _ in report.yield() },
        logger: quiet
    )
    fake.task = Task { try await app.runService() }
    for await _ in running { break }
    return fake
}

@Test(.timeLimit(.minutes(1))) func bindRetriesAfterQuittingPythonServer() async throws {
    let port = freePort()
    let fake = await startFake(port: port, service: "voice-relay")
    #expect(portIsFree(port) == false)

    #expect(await takePort(port, token: token))
    #expect(fake.authorization == "Bearer \(token)")

    let (_, continuation) = AsyncStream<BridgeEvent>.makeStream()
    let server = BridgeServer(port: port, token: token, registry: SessionRegistry(), events: continuation)
    try await server.start()
    await server.stop()
}

@Test(.timeLimit(.minutes(1))) func takePortLeavesOtherServersAlone() async throws {
    let port = freePort()
    let fake = await startFake(port: port, service: "something-else")
    #expect(await takePort(port, token: token) == false)
    #expect(fake.authorization == nil)
    #expect(portIsFree(port) == false)
    fake.task?.cancel()
    _ = await fake.task?.result
}

@Test(.timeLimit(.minutes(1))) func takePortGivesUpWhenNothingQuits() async throws {
    let port = freePort()
    let (_, continuation) = AsyncStream<BridgeEvent>.makeStream()
    let first = BridgeServer(port: port, token: token, registry: SessionRegistry(), events: continuation)
    try await first.start()
    let second = BridgeServer(port: port, token: "other", registry: SessionRegistry(), events: continuation)
    await #expect(throws: (any Error).self) { try await second.start() }
    await first.stop()
}

// MARK: - Port and token

@Test func portComesFromTheEnvironment() {
    #expect(bridgePort(environment: [:]) == 7860)
    #expect(bridgePort(environment: ["VOICE_RELAY_PORT": "7900"]) == 7900)
    #expect(bridgePort(environment: ["VOICE_RELAY_PORT": "80"]) == 7860)
    #expect(bridgePort(environment: ["VOICE_RELAY_PORT": "many"]) == 7860)
}

@Test func tokenIsCreatedPrivateAndKept() throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent("token-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: folder) }
    let file = folder.appendingPathComponent("token")
    let first = try bridgeToken(at: file)
    #expect(first.count == 32)
    let isHex = first.allSatisfy(\.isHexDigit)
    #expect(isHex)
    let mode = try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? Int
    #expect(mode == 0o600)
    let again = try bridgeToken(at: file)
    #expect(again == first)
    try "  kept-token\n".write(to: file, atomically: true, encoding: .utf8)
    let kept = try bridgeToken(at: file)
    #expect(kept == "kept-token")
}

// MARK: - Final review fixes

@Test(.timeLimit(.minutes(1))) func healthSaysItIsTheApp() async throws {
    try await withBridge { bridge in
        let reply = try await call(bridge, "GET", "/claude/health", session: nil, bearer: nil)
        #expect(reply.json["service"] as? String == "voice-relay")
        #expect(reply.json["server"] as? String == "app", "the hook holds prompts only for the app")
    }
}

@Test(.timeLimit(.minutes(1))) func aPromptOnTheScreenStaysVisibleUntilTheNextNews() async throws {
    try await withBridge { bridge in
        _ = try await link(bridge)
        _ = await bridge.nextEvent()
        _ = try await call(bridge, "POST", "/claude/waiting", body: ["action": "Bash ls", "id": "p1"])
        _ = await bridge.nextEvent()
        _ = try await call(bridge, "POST", "/claude/waiting", body: ["action": "", "id": "p1", "cleared": true])
        _ = await bridge.nextEvent()
        var info = await bridge.registry.all().first
        #expect(info?.waiting == false, "no voice decision for it any more")
        #expect(info?.atScreen == true, "Claude Code is stopped at the screen")

        _ = try await call(bridge, "POST", "/claude/progress", body: ["line": "running ls"])
        _ = await bridge.nextEvent()
        info = await bridge.registry.all().first
        #expect(info?.atScreen == false, "progress means the prompt was answered")

        _ = try await call(bridge, "POST", "/claude/waiting", body: ["action": "Bash rm", "id": "p2"])
        _ = await bridge.nextEvent()
        _ = try await call(bridge, "POST", "/claude/waiting", body: ["action": "", "id": "p2", "cleared": true])
        _ = await bridge.nextEvent()
        _ = try await call(bridge, "POST", "/claude/answer", body: ["answer": "done"])
        _ = await bridge.nextEvent()
        #expect(await bridge.registry.all().first?.atScreen == false, "an answer ends it too")
    }
}

@Test func emptyTokenFileIsReplacedAt600() throws {
    let file = FileManager.default.temporaryDirectory
        .appendingPathComponent(UUID().uuidString).appendingPathComponent("token")
    try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
    try " \n".write(to: file, atomically: true, encoding: .utf8)
    let token = try bridgeToken(at: file)
    #expect(token.count == 32)
    #expect(try String(contentsOf: file, encoding: .utf8) == token)
    let mode = try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? Int
    #expect(mode == 0o600)
}
