import Foundation

/// Owns the Realtime connection: opens it on talk or for news, streams the microphone, plays the
/// replies, runs tool calls through the brain, and closes it once the conversation goes quiet.
///
/// Turns are push-to-talk: key down buffers the microphone, `talkConfirmed` (a held key or a latch)
/// opens the line, key up commits the audio and asks for the reply, and a cancelled press (a lone tap
/// or a chord) sends nothing. A reply that called a tool continues with the tool result; the line
/// counts the replies it asked for, and is idle once every one ended and the operator is not
/// talking. `tick()` closes an idle line after the grace period and tells progress news that became
/// due. A tool call waits for its turn's transcript, at most `transcriptWaitSeconds`. A long talk is
/// sent at its next pause past the `TalkCeiling`.
public actor LineController {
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
    /// The press is a real talk (held or latched): its audio goes to the line.
    private var confirmed = false
    /// A talk turn began and is not committed yet.
    private var turnPending = false
    private var ceiling = TalkCeiling()
    /// The operator's turns and transcripts, for tools that check what they said.
    private var turns = TurnLog()
    /// Tool calls waiting for the committed turn's transcript, and when they stop waiting.
    private var hearWaiters: [CheckedContinuation<Void, Never>] = []
    private var hearDeadline: ContinuousClock.Instant?
    /// The brain's recap calls, chained so they reach the brain in turn order.
    private var recording: Task<Void, Never>?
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
    /// How long a tool call waits for its turn's transcript before it counts as unheard.
    public static let transcriptWaitSeconds: Double = 2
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

    /// Key down: starts the microphone into the buffer. The line opens (or the voice is cut off)
    /// only once the talk is confirmed.
    public func talkStarted() async {
        talking = true
        confirmed = false
        turnPending = true
        ceiling = TalkCeiling(startedAt: clock.now)
        idleSince = nil
        holdNewsOpen = false
        // A line still opening sends what an earlier press buffered; else start clean.
        if connection != .opening { buffer = PreBuffer() }
        do {
            try await audioIO.startCapture(turn: turns.press())
        } catch {
            self.error = "Microphone unavailable: \(error.localizedDescription)"
            talking = false
            turnPending = false
        }
    }

    /// The press is a real talk: opens the line if needed, or cuts off the voice, and sends the
    /// audio buffered since key down. A latched talk goes on past the ceiling as a new turn.
    public func talkConfirmed(latched: Bool = false) async {
        guard talking, !confirmed else { return }
        ceiling.latched = latched
        await confirm()
    }

    /// A lone tap or a chord: the buffered audio is dropped and nothing is committed. After a
    /// confirmed press (a chord after the hold time) the line closes.
    public func talkCancelled() async {
        guard talking else { return }
        let opened = confirmed
        talking = false
        confirmed = false
        turnPending = false
        buffer = PreBuffer()
        await audioIO.stopCapture()
        if opened && connection == .open && expectedDones == 0 {
            await closeLine()
        } else {
            markIdle()
        }
    }

    /// Past the ceiling: a hold is sent as on key up; a latch is sent and goes on as a new turn.
    private func sendAtCeiling() async {
        guard ceiling.latched, connection == .open else { return await talkStopped() }
        ceiling = TalkCeiling(startedAt: clock.now, latched: true)
        await audioIO.stopCapture()
        guard talking else { return }  // the tap that ends the latch came meanwhile and sends it
        await endTurn()
        guard talking else { return }
        turnPending = true
        do { try await audioIO.startCapture(turn: turns.press()) } catch {
            self.error = "Microphone unavailable: \(error.localizedDescription)"
            await talkCancelled()
        }
    }

    /// Key up: commits the turn and asks for the reply (once the line is open). A release that came
    /// before any confirm still is a real talk: it confirms first.
    public func talkStopped() async {
        guard talking else { return }
        talking = false
        lastActivity = clock.now
        await audioIO.stopCapture()
        if !confirmed { await confirm() }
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
        if talking && !confirmed {
            buffer.append(chunk)
            return
        }
        switch connection {
        case .opening where turnPending:
            buffer.append(chunk)
        case .open where talking:
            await line?.appendAudio(chunk)
            if talking, confirmed, ceiling.hear(chunk, at: clock.now) { await sendAtCeiling() }
        default:
            break
        }
    }

    /// The operator's final words for talk turn `turn`, from the on-device transcriber. Ends the
    /// turn in the brain's recap, and is what tool calls of that turn check. A transcript that
    /// comes after its turn was recorded (a tool call gave up waiting) is dropped.
    public func operatorTranscript(_ text: String, turn: Int) async {
        if let exchange = turns.transcript(text, turn: turn) { record([exchange]) }
        await recording?.value
    }

    /// The turn id of the newest press. For tests.
    var latestTurn: Int { turns.latest }
    /// Replies asked for and not done yet. For tests.
    var repliesInFlight: Int { expectedDones }

    func setAfterToolCall(_ hook: (@Sendable () async -> Void)?) { afterToolCall = hook }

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
    /// billed socket open), ends a tool call's wait for a transcript, and tells news that became due.
    public func tick() async {
        let now = clock.now
        if let hearDeadline, now >= hearDeadline {
            if let exchange = turns.giveUp() { record([exchange]) }
            heard()
        }
        if talking, confirmed, ceiling.overdue(at: now) { await sendAtCeiling() }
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
        // Chunks that arrive while draining join the buffer; the line opens once it is empty. An
        // unconfirmed press keeps its audio until it is confirmed.
        while generation == gen, !(talking && !confirmed) {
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
        // A press still held keeps its audio for the next line.
        if !talking { buffer = PreBuffer() }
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

    /// Confirms the press: opens the line (which ends the turn once the key is up), or cuts off the
    /// voice and sends the buffered audio.
    private func confirm() async {
        confirmed = true
        switch connection {
        case .open:
            caption = ""
            await bargeIn()
            let pending = buffer.drain()
            if !pending.isEmpty { await line?.appendAudio(pending) }
        case .opening:
            break  // finishOpening sends the buffer
        case .closed, .closing:
            caption = ""
            await finishOpening(beginOpening())
        }
    }

    private func endTurn() async {
        guard let line else { return }
        turnPending = false
        idleSince = nil
        lastActivity = clock.now
        expectedDones += 1
        record(turns.commit())
        await line.commitAudio()
        await line.respond()
    }

    /// Queues recap calls to the brain, after the ones before them.
    private func record(_ exchanges: [Exchange]) {
        guard !exchanges.isEmpty else { return }
        heard()
        let previous = recording, brain = self.brain
        recording = Task {
            await previous?.value
            for exchange in exchanges { await brain.record(exchange) }
        }
    }

    /// The committed turn is recorded (or given up on): waiting tool calls go on.
    private func heard() {
        guard !turns.unheard else { return }
        hearDeadline = nil
        let waiters = hearWaiters
        hearWaiters = []
        for waiter in waiters { waiter.resume() }
    }

    /// The words of the turn a tool call answers. Waits for its transcript until `tick()` passes
    /// the deadline; with no speech recognition the turn counts as unheard at once.
    private func operatorWords() async -> String {
        if turns.unheard {
            if await brain.hearing {
                if hearDeadline == nil {
                    hearDeadline = clock.now.advanced(by: .seconds(Self.transcriptWaitSeconds))
                }
                await withCheckedContinuation { hearWaiters.append($0) }
            } else if let exchange = turns.giveUp() {
                record([exchange])
            }
        }
        await recording?.value
        return turns.words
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
            let news = duringNews
            let words = news ? "" : await operatorWords()
            // Cut off while it waited for the transcript: the call is not run.
            guard gen == generation, bargeIns == cut, !cancelled else { return }
            let output = await brain.callTool(
                name: name, arguments: arguments, duringNews: news, operatorWords: words)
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
        } else if !talking, !caption.isEmpty, turns.committed > 0, turns.replyEnded(caption) {
            let reply = caption, previous = recording, brain = self.brain
            recording = Task {
                await previous?.value
                await brain.noteReply(reply)
            }
        }
        markIdle()
        await deliverNews()
    }
}
