import Foundation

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
    func startCapture() async throws
    func stopCapture() async
    func play(_ pcm: Data) async
    func flushPlayback() async
}

public protocol ChimePlayer: Sendable {
    func playOpen() async
    func playClose() async
}

/// What the UI shows about the line.
public struct LineStatus: Equatable, Sendable {
    public var phase: LineController.Phase
    /// What the voice says in the current reply.
    public var caption: String
    /// Why the line closed or failed to open, until it opens again.
    public var error: String?

    public init(phase: LineController.Phase, caption: String, error: String?) {
        self.phase = phase
        self.caption = caption
        self.error = error
    }
}

/// Owns the Realtime connection: opens it on talk or for news, streams the microphone, plays the
/// replies, runs tool calls through the brain, and closes it once the conversation goes quiet.
///
/// Turns are push-to-talk: key up commits the audio and asks for the reply. A reply that called a
/// tool continues with the tool result; the line counts the replies it asked for, and is idle once
/// every one ended and the operator is not talking. `tick()` closes an idle line after the grace
/// period and tells progress news that became due.
public actor LineController {
    public enum Phase: Equatable, Sendable {
        case closed, opening
        case open(talking: Bool)
        case speaking
        case closing
    }

    private enum Connection { case closed, opening, open, closing }

    private let makeLine: @Sendable () -> any Line
    private let brain: Brain
    private var settings: AppSettings
    private let audioIO: any AudioIO
    private let chimes: any ChimePlayer
    private let clock: any Clock

    private var connection = Connection.closed
    private var line: (any Line)?
    /// Bumped when a line is made or dropped, so a dropped line's events and late awaits are ignored.
    private var generation = 0
    private var consumer: Task<Void, Never>?
    private var buffer = PreBuffer()

    /// The talk key is down.
    private var talking = false
    /// A talk turn began and is not committed yet.
    private var turnPending = false
    /// The operator's words of the current turn, for tools that check what they said.
    private var words = ""
    /// Replies asked for (`response.create`) whose `response.done` has not come yet.
    private var expectedDones = 0
    /// The reply chain was started by the news nudge: tool calls in it are refused.
    private var duringNews = false
    /// Model audio of the current reply is playing.
    private var speaking = false
    /// The operator cut the reply off: its output is dropped until its `response.done`.
    private var cancelled = false
    /// Bumped at each barge-in, so a tool call that was running then sends no result.
    private var bargeIns = 0
    /// The current line's `open` returned. Until then its failure belongs to `finishOpening`.
    private var lineOpened = false
    /// The socket closed before `open` returned: handled once `open` returns.
    private var closedWhileOpening: Int?
    /// News was taken into the brain's block but not nudged yet (the press or a failed update
    /// stopped it); the next try nudges it even when `takeNews` has nothing new.
    private var untoldBlock = false
    /// Test seam: awaited between a tool call and its result.
    var afterToolCall: (@Sendable () async -> Void)?
    private var idleSince: ContinuousClock.Instant?
    /// When the queued model audio finishes playing (PCM16 mono 24 kHz = 48,000 bytes/s).
    private var playbackEnds: ContinuousClock.Instant?
    /// The last server event, or our last turn, nudge or tool result: the billing watchdog's clock.
    private var lastActivity: ContinuousClock.Instant?

    /// No server event for this long on an open line, with the operator silent: close it.
    public static let watchdogSeconds: Double = 30
    static let playbackBytesPerSecond: Double = 48_000

    private var muted = false
    /// News to tell now is waiting for the operator's turn, the open line, or an unmute.
    private var pendingNews = false
    /// The last open failed: news does not open the line again until new news or a press.
    private var holdNewsOpen = false
    /// News updates that failed in a row on this line. At `maxFailedNewsUpdates` the line closes.
    private var failedNewsUpdates = 0
    /// After the line closed on failed news updates, news does not reopen it before this time.
    private var newsReopenHoldUntil: ContinuousClock.Instant?

    static let maxFailedNewsUpdates = 3
    static let newsReopenHoldSeconds: Double = 60

    private var caption = ""
    private var error: String?

    public init(
        line: @escaping @Sendable () -> any Line, brain: Brain, settings: AppSettings, audio: any AudioIO,
        chimes: any ChimePlayer, clock: any Clock = SystemClock()
    ) {
        makeLine = line
        self.brain = brain
        self.settings = settings
        audioIO = audio
        self.chimes = chimes
        self.clock = clock
    }

    public var phase: Phase {
        switch connection {
        case .closed: return .closed
        case .opening: return .opening
        case .closing: return .closing
        case .open: return speaking && !talking ? .speaking : .open(talking: talking)
        }
    }

    public var status: LineStatus { LineStatus(phase: phase, caption: caption, error: error) }

    // MARK: - Operator

    /// Key down: opens the line if needed (buffering the microphone meanwhile), or cuts off the voice.
    public func talkStarted() async {
        talking = true
        turnPending = true
        words = ""
        idleSince = nil
        holdNewsOpen = false
        var opening: Int?
        switch connection {
        case .open:
            caption = ""
            await bargeIn()
        case .opening:
            break
        case .closed, .closing:
            caption = ""
            opening = beginOpening()
        }
        do {
            try await audioIO.startCapture()
        } catch {
            self.error = "Microphone unavailable: \(error.localizedDescription)"
            talking = false
            turnPending = false
            // No microphone, no turn: a line this press was about to open is not opened.
            if let opening, generation == opening {
                retire()
                connection = .closed
            }
            return
        }
        if let opening { await finishOpening(opening) }
    }

    /// Key up: commits the turn and asks for the reply (once the line is open).
    public func talkStopped() async {
        guard talking else { return }
        talking = false
        lastActivity = clock.now
        await audioIO.stopCapture()
        switch connection {
        case .open:
            if turnPending && !talking { await endTurn() }
        case .opening:
            break
        case .closed, .closing:
            turnPending = false
        }
    }

    /// A microphone chunk, PCM16 mono 24 kHz.
    public func audio(_ chunk: Data) async {
        switch connection {
        case .opening where turnPending:
            buffer.append(chunk)
        case .open where talking:
            await line?.appendAudio(chunk)
        default:
            break
        }
    }

    /// The operator's final words for the turn, from the on-device transcriber. Ends the turn in
    /// the brain's recap, and is what tool calls of this turn check.
    public func operatorTranscript(_ text: String) async {
        words = text
        await brain.record(Exchange(operatorText: text, assistantText: ""))
    }

    func setAfterToolCall(_ hook: (@Sendable () async -> Void)?) {
        afterToolCall = hook
    }

    public func setMuted(_ on: Bool) async {
        muted = on
        if !on { await deliverNews() }
    }

    // MARK: - News and time

    /// The brain kept news of this urgency. `now` is told as soon as the line is free; `soon` once
    /// the brain's narration interval passed.
    public func news(_ urgency: NewsUrgency) async {
        switch urgency {
        case .none: return
        case .soon: break
        case .now: pendingNews = true
        }
        holdNewsOpen = false
        await deliverNews()
    }

    /// Settings changed: chimes and idle grace apply from now on.
    public func updateSettings(_ settings: AppSettings) async {
        self.settings = settings
        await tick()
    }

    /// Call periodically: closes the line after the idle grace (counted from the end of playback),
    /// or when no server event came for `watchdogSeconds` (a reply that never ended must not keep a
    /// billed socket open), and tells news that became due.
    public func tick() async {
        let now = clock.now
        if connection == .open, !talking {
            let idle = expectedDones == 0 && idleSince.map {
                now >= $0.advanced(by: .seconds(settings.idleGraceSeconds))
            } == true
            let stuck = lastActivity.map { now >= $0.advanced(by: .seconds(Self.watchdogSeconds)) } == true
            if idle || stuck {
                await closeLine()
                return
            }
        }
        await deliverNews()
    }

    // MARK: - Opening and closing

    /// Makes the line and starts reading its events. The caller then awaits `finishOpening`.
    private func beginOpening() -> Int {
        generation += 1
        let gen = generation
        let line = makeLine()
        self.line = line
        connection = .opening
        lineOpened = false
        closedWhileOpening = nil
        buffer = PreBuffer()
        consumer?.cancel()
        consumer = Task { [weak self] in
            for await event in line.events {
                guard let self else { return }
                await self.handle(event, generation: gen)
            }
        }
        return gen
    }

    private func finishOpening(_ gen: Int) async {
        guard let line, generation == gen else { return }
        let instructions = await brain.instructions()
        do {
            try await line.open(instructions: instructions, tools: Brain.tools, voice: settings.voice)
        } catch {
            // The only owner of a failed open (a `.closed` event meanwhile was deferred to here).
            guard generation == gen else { return }
            holdNewsOpen = true
            await drop(error: describe(error), chime: false)
            return
        }
        guard generation == gen else { return }
        lineOpened = true
        if let code = closedWhileOpening {
            holdNewsOpen = true
            await drop(error: code == 1000 ? nil : closeReason(code: code), chime: false)
            return
        }
        error = nil
        if settings.chimes { await chimes.playOpen() }
        // Chunks that arrive while draining join the buffer; the line opens once it is empty.
        while generation == gen {
            let pending = buffer.drain()
            if pending.isEmpty { break }
            await line.appendAudio(pending)
        }
        guard generation == gen else { return }
        connection = .open
        lastActivity = clock.now
        if talking { return }
        if turnPending {
            await endTurn()
        } else {
            markIdle()
            await deliverNews()
        }
    }

    /// Idle close: the line was quiet for the grace period.
    private func closeLine() async {
        guard connection == .open, let old = line else { return }
        retire()
        connection = .closing
        await old.close()
        guard connection == .closing else { return }
        connection = .closed
        if settings.chimes { await chimes.playClose() }
        await deliverNews()
    }

    /// The socket closed under us, or the open failed: back to closed, with the reason.
    private func drop(error reason: String?, chime: Bool) async {
        let old = line
        retire()
        connection = .closed
        turnPending = false
        if let reason { error = reason }
        await audioIO.flushPlayback()
        await old?.close()
        if chime && settings.chimes && connection == .closed { await chimes.playClose() }
    }

    /// Forgets the current line and every reply in flight.
    private func retire() {
        generation += 1
        consumer?.cancel()
        consumer = nil
        line = nil
        buffer = PreBuffer()
        expectedDones = 0
        duringNews = false
        speaking = false
        cancelled = false
        idleSince = nil
        playbackEnds = nil
        lastActivity = nil
        failedNewsUpdates = 0
    }

    // MARK: - Turns and replies

    private func endTurn() async {
        guard let line else { return }
        turnPending = false
        idleSince = nil
        lastActivity = clock.now
        expectedDones += 1
        await line.commitAudio()
        await line.respond()
    }

    /// Cuts the voice off: the operator talks over it. Playback is flushed even after the reply's
    /// `response.done` (its audio is still queued); a reply still in flight is cancelled.
    private func bargeIn() async {
        let inFlight = expectedDones > 0
        speaking = false
        if inFlight {
            cancelled = true
            bargeIns += 1
            // Interrupted news stays in the brain's news block (not told).
            duringNews = false
        }
        playbackEnds = nil
        await audioIO.flushPlayback()
        if inFlight { await line?.cancelResponse() }
    }

    private func markIdle() {
        guard !talking && expectedDones == 0 && connection == .open else { return }
        let now = clock.now
        idleSince = max(now, playbackEnds ?? now)
    }

    /// Tells kept news when the line is free: no talk, no reply in flight, not muted. Opens the
    /// line for it when closed.
    private func deliverNews() async {
        guard canTellNews else { return }
        var due = pendingNews
        if !due, let at = await brain.narrationDue, clock.now >= at { due = true }
        guard due, canTellNews else { return }
        switch connection {
        case .closed:
            guard !holdNewsOpen, newsReopenHoldUntil.map({ clock.now >= $0 }) ?? true else { return }
            // finishOpening tells the news once the line is open.
            await finishOpening(beginOpening())
        case .opening, .closing:
            return
        case .open:
            await nudge()
        }
    }

    private var canTellNews: Bool { !muted && !talking && expectedDones == 0 }

    private func nudge() async {
        guard let line else { return }
        let gen = generation
        pendingNews = false
        // Not idle while the news is prepared: tick() must not close the line under it. A retry
        // after a failed update keeps the idle time, so failures cannot keep the line open.
        if failedNewsUpdates == 0 { idleSince = nil }
        if await brain.takeNews() != nil { untoldBlock = true }
        guard untoldBlock else {
            markIdle()
            return
        }
        // Until the nudge is sent, the taken news is retried (on the next tick or the turn's end).
        pendingNews = true
        let instructions = await brain.instructions()
        do {
            try await line.update(instructions: instructions)
        } catch {
            guard generation == gen else { return }
            self.error = describe(error)
            failedNewsUpdates += 1
            if failedNewsUpdates >= Self.maxFailedNewsUpdates {
                // The news stays in the brain's block (never told); it is retried after the hold.
                newsReopenHoldUntil = clock.now.advanced(by: .seconds(Self.newsReopenHoldSeconds))
                await closeLine()
            } else if idleSince == nil {
                markIdle()
            }
            return
        }
        guard generation == gen else { return }
        failedNewsUpdates = 0
        guard canTellNews else {
            // The operator pressed meanwhile: the news (now in the block) waits for their turn.
            markIdle()
            return
        }
        pendingNews = false
        untoldBlock = false
        expectedDones += 1
        duringNews = true
        caption = ""
        lastActivity = clock.now
        await line.nudgeNews()
    }

    // MARK: - Server events

    private func handle(_ event: ServerEvent, generation gen: Int) async {
        guard gen == generation else { return }
        // A server error is no sign of life: it must not keep the watchdog from closing the line.
        if case .error = event {} else { lastActivity = clock.now }
        switch event {
        case .audioDelta(let pcm):
            guard !cancelled else { return }
            speaking = true
            let now = clock.now
            playbackEnds = max(now, playbackEnds ?? now)
                .advanced(by: .seconds(Double(pcm.count) / Self.playbackBytesPerSecond))
            await audioIO.play(pcm)
        case .transcriptDelta(let text):
            guard !cancelled else { return }
            caption += text
        case .speechStarted:
            if speaking || expectedDones > 0 { await bargeIn() }
        case .functionCall(let callId, let name, let arguments):
            guard !cancelled else { return }
            let cut = bargeIns
            let output = await brain.callTool(
                name: name, arguments: arguments, duringNews: duringNews, operatorWords: words)
            await afterToolCall?()
            // Cut off meanwhile: the reply was cancelled, so its result must not ask for a new one.
            guard gen == generation, bargeIns == cut, !cancelled, let line else { return }
            expectedDones += 1
            lastActivity = clock.now
            await line.sendToolResult(callId: callId, output: output)
        case .responseDone:
            await responseEnded()
        case .closed(let code, _):
            guard lineOpened else {
                closedWhileOpening = code
                return
            }
            await drop(error: code == 1000 ? nil : closeReason(code: code), chime: true)
        case .sessionUpdated, .operatorTranscript, .error, .other:
            break
        }
    }

    private func responseEnded() async {
        speaking = false
        cancelled = false
        expectedDones = max(0, expectedDones - 1)
        guard expectedDones == 0 else { return }
        if duringNews {
            duringNews = false
            await brain.newsTold()
        }
        markIdle()
        await deliverNews()
    }

    private func describe(_ error: Error) -> String {
        switch error as? RealtimeError {
        case .closed(let code, _): return closeReason(code: code)
        case .timedOut: return "The Realtime server did not answer in time"
        case .server(let message): return message
        case .notOpen: return "The Realtime line is not open"
        case nil: return error.localizedDescription
        }
    }
}
