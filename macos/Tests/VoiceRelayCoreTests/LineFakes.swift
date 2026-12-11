import Foundation
@testable import VoiceRelayCore

/// One ordered record of what the line, audio and chimes were asked to do.
final class CallLog: @unchecked Sendable {
    private let lock = NSLock()
    private var calls: [String] = []

    var all: [String] { lock.withLock { calls } }

    func add(_ call: String) { lock.withLock { calls.append(call) } }

    func count(_ call: String) -> Int { all.filter { $0 == call }.count }

    func index(_ call: String) -> Int? { all.firstIndex(of: call) }
}

/// A Realtime line in memory. Tests emit server events and read the calls from the log.
final class FakeLine: Line, @unchecked Sendable {
    let events: AsyncStream<ServerEvent>
    private let continuation: AsyncStream<ServerEvent>.Continuation
    private let log: CallLog
    private let lock = NSLock()
    private var gate: CheckedContinuation<Void, Never>?
    private var _holdOpen: Bool
    private var _openEntered = false
    private var _instructions: [String] = []
    private let openError: Error?

    init(log: CallLog, holdOpen: Bool, openError: Error?) {
        self.log = log
        self._holdOpen = holdOpen
        self.openError = openError
        (events, continuation) = AsyncStream.makeStream()
    }

    var openEntered: Bool { lock.withLock { _openEntered } }
    /// The instructions of the open and of each update, in order.
    var instructions: [String] { lock.withLock { _instructions } }

    func emit(_ event: ServerEvent) { continuation.yield(event) }

    /// The socket dropped: the connection reports it and its events end.
    func drop(code: Int) {
        continuation.yield(.closed(code: code, reason: "dropped"))
        continuation.finish()
    }

    /// Lets a held `open` finish.
    func releaseOpen() {
        let waiting = lock.withLock { () -> CheckedContinuation<Void, Never>? in
            _holdOpen = false
            defer { gate = nil }
            return gate
        }
        waiting?.resume()
    }

    func open(instructions: String, tools: [ToolSpec], voice: String) async throws {
        log.add("open")
        lock.withLock { _openEntered = true; _instructions.append(instructions) }
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            let resumeNow = lock.withLock { () -> Bool in
                if _holdOpen { gate = cont; return false }
                return true
            }
            if resumeNow { cont.resume() }
        }
        if let openError { throw openError }
    }

    func update(instructions: String) async throws {
        log.add("update")
        lock.withLock { _instructions.append(instructions) }
    }

    func appendAudio(_ pcm: Data) async { log.add("append:\(pcm.count)") }
    func commitAudio() async { log.add("commit") }
    func respond() async { log.add("respond") }
    func nudgeNews() async { log.add("nudge") }
    func sendToolResult(callId: String, output: String) async { log.add("toolResult:\(callId):\(output)") }
    func cancelResponse() async { log.add("cancel") }

    func close() async {
        log.add("close")
        continuation.finish()
    }
}

/// Makes a `FakeLine` per open and keeps them, newest last.
final class FakeLines: @unchecked Sendable {
    let log: CallLog
    private let lock = NSLock()
    private var made: [FakeLine] = []
    private var _holdNextOpen = false
    private var _openError: Error?

    init(log: CallLog) { self.log = log }

    var count: Int { lock.withLock { made.count } }
    var last: FakeLine? { lock.withLock { made.last } }

    /// The next line's `open` waits for `releaseOpen()`.
    func holdNextOpen() { lock.withLock { _holdNextOpen = true } }
    func failOpens(with error: Error) { lock.withLock { _openError = error } }

    func make() -> any Line {
        lock.withLock {
            let line = FakeLine(log: log, holdOpen: _holdNextOpen, openError: _openError)
            _holdNextOpen = false
            made.append(line)
            return line
        }
    }
}

final class FakeAudio: AudioIO, @unchecked Sendable {
    let log: CallLog
    init(log: CallLog) { self.log = log }

    func startCapture() async throws { log.add("startCapture") }
    func stopCapture() async { log.add("stopCapture") }
    func play(_ pcm: Data) async { log.add("play:\(pcm.count)") }
    func flushPlayback() async { log.add("flush") }
}

final class FakeChimes: ChimePlayer, @unchecked Sendable {
    let log: CallLog
    init(log: CallLog) { self.log = log }

    func playOpen() async { log.add("chimeOpen") }
    func playClose() async { log.add("chimeClose") }
}

/// Polls until the condition holds, yielding between tries. False after about two seconds.
func eventually(_ condition: @Sendable () async -> Bool) async -> Bool {
    for _ in 0..<1000 {
        if await condition() { return true }
        try? await Task.sleep(for: .milliseconds(2))
    }
    return false
}
