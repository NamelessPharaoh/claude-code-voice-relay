import Foundation
import Testing
@testable import VoiceRelayCore

@Suite struct LineControllerTests {
    let clock = ManualClock()
    let log = CallLog()
    let lines: FakeLines
    let audio: FakeAudio
    let registry: SessionRegistry
    let brain: Brain
    let controller: LineController

    init() {
        lines = FakeLines(log: log)
        audio = FakeAudio(log: log)
        var settings = AppSettings.defaults
        settings.idleGraceSeconds = 10
        settings.narrationSeconds = 30
        registry = SessionRegistry(clock: clock)
        brain = Brain(
            registry: registry, settings: settings, opener: FakeOpener(), rules: "RULES",
            clock: clock)
        let lines = lines
        controller = LineController(
            line: { lines.make() }, brain: brain, settings: settings, audio: audio,
            chimes: FakeChimes(log: log), clock: clock)
    }

    private func phase() async -> LineController.Phase { await controller.phase }

    /// A talk key press held past the hold time: buffers, then opens the line.
    private func hold() async {
        await controller.talkStarted()
        await controller.talkConfirmed()
    }

    private func waitPhase(_ wanted: LineController.Phase) async {
        let controller = controller
        let reached = await eventually { await controller.phase == wanted }
        let now = await controller.phase
        #expect(reached, "phase \(wanted), is \(now)")
    }

    private func waitLog(_ call: String, count: Int = 1) async {
        let log = log
        let reached = await eventually { log.count(call) >= count }
        #expect(reached, "\(count)x \(call) in \(log.all)")
    }

    /// Opens the line with a press, ends the turn, and lets the reply finish.
    private func talkTurn() async throws -> FakeLine {
        await hold()
        await waitPhase(.open(talking: true))
        await controller.talkStopped()
        let line = try #require(lines.last)
        line.emit(.audioDelta(Data([0, 0])))
        await waitPhase(.speaking)
        line.emit(.responseDone)
        await waitPhase(.open(talking: false))
        return line
    }

    private func answer(_ text: String) async -> NewsUrgency {
        await brain.handle(.answer(id: "api", text: text))
    }

    @Test func pressOpensLineChimesAndSendsBufferedAudio() async throws {
        lines.holdNextOpen()
        let controller = controller
        let press = Task { await controller.talkStarted(); await controller.talkConfirmed() }
        let line = try #require(await eventually { lines.last?.openEntered == true } ? lines.last : nil)
        #expect(await phase() == .opening)
        await controller.audio(Data(count: 4))
        await controller.audio(Data(count: 2))
        #expect(log.index("append:6") == nil, "nothing is sent before the line is open")
        line.releaseOpen()
        await press.value
        await waitPhase(.open(talking: true))
        let open = try #require(log.index("open"))
        let chime = try #require(log.index("chimeOpen"))
        let buffered = try #require(log.index("append:6"))
        #expect(open < chime && chime < buffered, "\(log.all)")
        #expect(log.count("startCapture") == 1)
        #expect(line.instructions.first?.hasPrefix("RULES") == true)

        await controller.audio(Data(count: 8))
        #expect(log.all.last == "append:8", "live audio streams once open")
        await controller.talkStopped()
        #expect(Array(log.all.suffix(3)) == ["stopCapture", "commit", "respond"])
    }

    @Test func secondPressWhileOpeningReusesConnection() async throws {
        lines.holdNextOpen()
        let controller = controller
        let press = Task { await controller.talkStarted(); await controller.talkConfirmed() }
        let line = try #require(await eventually { lines.last?.openEntered == true } ? lines.last : nil)
        await controller.talkStopped()
        await hold()
        await controller.audio(Data(count: 2))
        line.releaseOpen()
        await press.value
        await waitPhase(.open(talking: true))
        #expect(lines.count == 1)
        #expect(log.count("open") == 1)
        #expect(log.count("commit") == 0, "the second press continues the turn")
        await controller.talkStopped()
        #expect(log.count("commit") == 1)
        #expect(log.count("respond") == 1)
    }

    @Test func releaseWhileOpeningCommitsOnceOpen() async throws {
        lines.holdNextOpen()
        let controller = controller
        let press = Task { await controller.talkStarted(); await controller.talkConfirmed() }
        let line = try #require(await eventually { lines.last?.openEntered == true } ? lines.last : nil)
        await controller.audio(Data(count: 4))
        await controller.talkStopped()
        line.releaseOpen()
        await press.value
        await waitLog("respond")
        let buffered = try #require(log.index("append:4"))
        let commit = try #require(log.index("commit"))
        #expect(buffered < commit && commit < log.index("respond")!)
    }

    @Test func closesAfterIdleGrace() async throws {
        _ = try await talkTurn()
        clock.advance(by: .seconds(9))
        await controller.tick()
        #expect(await phase() == .open(talking: false))
        #expect(log.count("close") == 0)
        clock.advance(by: .seconds(2))
        await controller.tick()
        await waitPhase(.closed)
        let close = try #require(log.index("close"))
        let chime = try #require(log.index("chimeClose"))
        #expect(close < chime)
    }

    @Test func watchdogClosesStuckLine() async throws {
        await hold()
        await waitPhase(.open(talking: true))
        await controller.talkStopped()
        // The reply never ends: no response.done, no server event.
        clock.advance(by: .seconds(29))
        await controller.tick()
        #expect(await phase() == .open(talking: false))
        clock.advance(by: .seconds(2))
        await controller.tick()
        await waitPhase(.closed)
        #expect(log.count("close") == 1)
        #expect(log.count("chimeClose") == 1)
        // The reply count was reset: a new line idles and closes normally.
        _ = try await talkTurn()
        clock.advance(by: .seconds(11))
        await controller.tick()
        await waitPhase(.closed)
        #expect(lines.count == 2)
    }

    @Test func longReplyNotCutOffBeforePlaybackEnds() async throws {
        await hold()
        await waitPhase(.open(talking: true))
        await controller.talkStopped()
        let line = try #require(lines.last)
        line.emit(.audioDelta(Data(count: 15 * 48_000)))  // 15 s of audio
        await waitPhase(.speaking)
        line.emit(.responseDone)
        await waitPhase(.open(talking: false))
        clock.advance(by: .seconds(24))
        await controller.tick()
        #expect(await phase() == .open(talking: false), "grace counts from the end of playback")
        clock.advance(by: .seconds(2))
        await controller.tick()
        await waitPhase(.closed)
    }

    @Test func updatedSettingsApplyAtRuntime() async throws {
        var settings = AppSettings.defaults
        settings.chimes = false
        settings.idleGraceSeconds = 2
        await controller.updateSettings(settings)
        _ = try await talkTurn()
        clock.advance(by: .seconds(3))
        await controller.tick()
        await waitPhase(.closed)
        #expect(log.count("chimeOpen") == 0)
        #expect(log.count("chimeClose") == 0)
    }

    // MARK: - Fix round 1

    @Test func toolResultOfCutOffReplyIsNotSent() async throws {
        let entered = AsyncStream<Void>.makeStream()
        let release = AsyncStream<Void>.makeStream()
        await controller.setAfterToolCall {
            entered.continuation.yield()
            for await _ in release.stream { return }
        }
        await hold()
        await waitPhase(.open(talking: true))
        await controller.talkStopped()
        await controller.operatorTranscript("say hi", turn: controller.latestTurn)
        let line = try #require(lines.last)
        line.emit(.functionCall(callId: "c1", name: "send_task", arguments: #"{"text":"hi"}"#))
        for await _ in entered.stream { break }
        await hold()  // barge-in while the tool runs
        #expect(log.count("cancel") == 1)
        release.continuation.yield()
        line.emit(.responseDone)
        await controller.talkStopped()
        await waitLog("respond", count: 2)
        #expect(!log.all.contains { $0.hasPrefix("toolResult:c1") }, "\(log.all)")
        // The count is not stuck: the next reply's end idles the line.
        line.emit(.audioDelta(Data([0, 0])))
        await waitPhase(.speaking)
        line.emit(.responseDone)
        await waitPhase(.open(talking: false))
        clock.advance(by: .seconds(11))
        await controller.tick()
        await waitPhase(.closed)
    }

    @Test func micFailureOnPressDoesNotOpenTheLine() async throws {
        audio.micFails = true
        await hold()
        #expect(await phase() == .closed)
        #expect(log.count("open") == 0, "no billed socket without a microphone")
        #expect(await controller.status.error?.hasPrefix("Microphone unavailable") == true)
        await controller.talkStopped()
        #expect(log.count("commit") == 0)
    }

    @Test func failedOpenWithCloseEventFirstIsHandledOnce() async throws {
        lines.failOpens(with: RealtimeError.timedOut, closeEventFirst: 1000)
        _ = await answer("NEWS-MARK")
        await controller.news(.now)
        await waitPhase(.closed)
        #expect(await controller.status.error == "The Realtime server did not answer in time")
        #expect(log.count("chimeClose") == 0, "a line that never opened gets no close chime")
        for _ in 0..<3 { await controller.tick() }
        #expect(lines.count == 1, "news does not reopen a failing line on every tick")
    }

    @Test func takenNewsIsNudgedAfterAFailedUpdate() async throws {
        lines.failUpdates(1)
        _ = await answer("NEWS-MARK")
        await controller.news(.now)
        await waitLog("update")
        #expect(log.count("nudge") == 0)
        await controller.tick()
        await waitLog("nudge")
        #expect(lines.last?.instructions.last?.contains("NEWS-MARK") == true)
    }

    @Test func takenNewsIsNudgedAfterThePressThatStoppedIt() async throws {
        lines.holdNextOpen()
        _ = await answer("NEWS-MARK")
        let controller = controller
        let news = Task { await controller.news(.now) }
        let line = try #require(await eventually { lines.last?.openEntered == true } ? lines.last : nil)
        line.holdUpdate()
        line.releaseOpen()
        #expect(await eventually { line.updateEntered })
        await hold()  // pressed while the news is prepared
        line.releaseUpdate()
        await news.value
        #expect(log.count("nudge") == 0, "no news over the operator")
        await controller.talkStopped()
        line.emit(.responseDone)
        await waitLog("nudge")
    }

    // MARK: - Fix round 2

    @Test func failingNewsUpdateDoesNotKeepLineOpen() async throws {
        lines.failUpdates(100)
        _ = await answer("NEWS-MARK")
        await controller.news(.now)
        await waitLog("update")
        await controller.tick()
        await controller.tick()
        await waitPhase(.closed)
        #expect(log.count("update") == 3)
        #expect(log.count("nudge") == 0)
        #expect(log.count("close") == 1)
        #expect(await controller.status.error == "The Realtime server did not answer in time")
        clock.advance(by: .seconds(59))
        await controller.tick()
        #expect(lines.count == 1, "news does not reopen the line during the hold")
        clock.advance(by: .seconds(2))
        await controller.tick()
        await waitLog("nudge")
        #expect(lines.count == 2)
        #expect(lines.last?.instructions.last?.contains("NEWS-MARK") == true, "the news was kept")
    }

    @Test func errorEventsDoNotFeedWatchdog() async throws {
        await hold()
        await waitPhase(.open(talking: true))
        await controller.talkStopped()
        let line = try #require(lines.last)
        clock.advance(by: .seconds(20))
        line.emit(.error("conversation already has an active response"))
        try await Task.sleep(for: .milliseconds(20))
        clock.advance(by: .seconds(11))
        await controller.tick()
        await waitPhase(.closed)
    }

    @Test func newsOpensLineAndNudges() async throws {
        #expect(await answer("NEWS-MARK") == .now)
        await controller.news(.now)
        await waitLog("nudge")
        #expect(Array(log.all.prefix(4)) == ["open", "chimeOpen", "update", "nudge"])
        let line = try #require(lines.last)
        #expect(line.instructions.first?.contains("NEWS-MARK") == false, "news is taken only before the nudge")
        #expect(line.instructions.last?.contains("NEWS-MARK") == true)
        line.emit(.responseDone)
        let brain = brain
        let told = await eventually { !(await brain.instructions()).contains("NEWS-MARK") }
        #expect(told, "the news block empties once the news response ends")
    }

    @Test func newsWaitsForOperatorTurn() async throws {
        await hold()
        await waitPhase(.open(talking: true))
        _ = await answer("NEWS-MARK")
        await controller.news(.now)
        #expect(log.count("nudge") == 0, "no news while the operator talks")
        await controller.talkStopped()
        let line = try #require(lines.last)
        line.emit(.audioDelta(Data([0, 0])))
        await waitPhase(.speaking)
        #expect(log.count("nudge") == 0, "no news during the operator's reply")
        line.emit(.responseDone)
        await waitLog("nudge")
        #expect(log.index("respond")! < log.index("update")!)
        #expect(log.index("update")! < log.index("nudge")!)
        #expect(lines.count == 1)
    }

    @Test func mutedKeepsNewsAndStaysClosed() async throws {
        await controller.setMuted(true)
        _ = await answer("NEWS-MARK")
        await controller.news(.now)
        await controller.tick()
        #expect(lines.count == 0)
        #expect(await phase() == .closed)
        await controller.setMuted(false)
        await waitLog("nudge")
        #expect(lines.last?.instructions.last?.contains("NEWS-MARK") == true, "the kept news is told on unmute")
    }

    @Test func progressIsToldWhenDueAndIdle() async throws {
        #expect(await brain.handle(.progress(id: "api", line: "PROGRESS-MARK")) == .soon)
        await hold()
        await waitPhase(.open(talking: true))
        await controller.news(.soon)
        await controller.tick()
        #expect(log.count("nudge") == 0, "progress waits while the operator talks")
        await controller.talkStopped()
        lines.last?.emit(.responseDone)
        await waitLog("nudge")
        #expect(lines.last?.instructions.last?.contains("PROGRESS-MARK") == true)
    }

    @Test func bargeInFlushesPlayback() async throws {
        await hold()
        await waitPhase(.open(talking: true))
        await controller.talkStopped()
        let line = try #require(lines.last)
        line.emit(.audioDelta(Data(count: 6)))
        await waitPhase(.speaking)
        #expect(log.count("play:6") == 1)

        await hold()
        #expect(log.count("flush") == 1)
        #expect(log.count("cancel") == 1)
        #expect(await phase() == .open(talking: true))
        line.emit(.audioDelta(Data(count: 6)))
        line.emit(.responseDone)
        await controller.talkStopped()
        await waitLog("respond", count: 2)
        #expect(log.count("play:6") == 1, "audio of the cancelled reply is dropped")

        line.emit(.audioDelta(Data(count: 4)))
        await waitPhase(.speaking)
        line.emit(.speechStarted)
        await waitLog("flush", count: 2)
        await waitLog("cancel", count: 2)
    }

    @Test func pressAfterReplyEndedStillFlushesQueuedAudio() async throws {
        _ = try await talkTurn()
        #expect(log.count("flush") == 0)
        await hold()
        #expect(log.count("flush") == 1, "the reply's audio may still be playing")
        #expect(log.count("cancel") == 0, "no reply in flight to cancel")
    }

    @Test func pressBeforeReplyAudioCancelsIt() async throws {
        await hold()
        await waitPhase(.open(talking: true))
        await controller.talkStopped()
        await hold()
        #expect(log.count("cancel") == 1)
        let line = try #require(lines.last)
        line.emit(.audioDelta(Data(count: 6)))
        line.emit(.responseDone)
        await controller.talkStopped()
        await waitLog("respond", count: 2)
        #expect(log.count("play:6") == 0, "the cancelled reply never plays")
    }

    @Test func toolCallDuringNewsIsRefused() async throws {
        _ = await answer("NEWS-MARK")
        await controller.news(.now)
        await waitLog("nudge")
        let line = try #require(lines.last)
        let refused = "not run: tools are off while reporting news"
        line.emit(.functionCall(callId: "c1", name: "send_task", arguments: #"{"text":"push it"}"#))
        await waitLog("toolResult:c1:\(refused)")
        line.emit(.responseDone)
        line.emit(.functionCall(callId: "c2", name: "send_task", arguments: #"{"text":"push it"}"#))
        await waitLog("toolResult:c2:\(refused)")
        #expect(await brain.instructions().contains("NEWS-MARK"), "the news chain has not ended yet")
        line.emit(.responseDone)
        line.emit(.responseDone)
        let brain = brain
        #expect(await eventually { !(await brain.instructions()).contains("NEWS-MARK") })
    }

    @Test func dropWhileSpeakingReturnsToIdle() async throws {
        await hold()
        await waitPhase(.open(talking: true))
        await controller.talkStopped()
        let line = try #require(lines.last)
        line.emit(.audioDelta(Data(count: 2)))
        await waitPhase(.speaking)
        line.drop(code: 1006)
        await waitPhase(.closed)
        #expect(log.count("flush") == 1)
        #expect(await controller.status.error == closeReason(code: 1006))
        await hold()
        await waitPhase(.open(talking: true))
        #expect(lines.count == 2, "a new press opens a new line")
        #expect(await controller.status.error == nil)
    }

    @Test func failedOpenShowsTheReason() async throws {
        lines.failOpens(with: RealtimeError.closed(code: 4001, reason: "API key or secret rejected"))
        await hold()
        await waitPhase(.closed)
        #expect(await controller.status.error == closeReason(code: 4001))
    }

    @Test func toolCallsSeeOnlyThisTurnsWords() async throws {
        _ = await registry.link(id: "shop", name: "shop", folder: "")
        await registry.setWaiting(id: "shop", true)
        _ = await brain.handle(.waiting(id: "shop", action: "Bash npm test", prompt: "p1"))
        let line = try await talkTurn()
        await controller.operatorTranscript("yes", turn: controller.latestTurn)
        await hold()
        await controller.talkStopped()
        await controller.operatorTranscript("what does it want", turn: controller.latestTurn)
        line.emit(.functionCall(callId: "c1", name: "approve", arguments: #"{"allow":true}"#))
        await waitLog("toolResult:c1:not sent: to allow, the operator must say yes in their own words")
        line.emit(.audioDelta(Data([0, 0])))
        await waitPhase(.speaking)
        // One done for the response that called the tool, one for the reply to its result.
        line.emit(.responseDone)
        line.emit(.responseDone)
        let controller = controller
        #expect(await eventually { await controller.repliesInFlight == 0 })
        await hold()
        await controller.talkStopped()
        await controller.operatorTranscript("yes, go ahead", turn: controller.latestTurn)
        line.emit(.functionCall(callId: "c2", name: "approve", arguments: #"{"allow":true}"#))
        await waitLog("toolResult:c2:approved in shop")
    }

    @Test func operatorTranscriptEndsTheTurn() async throws {
        await hold()
        await waitPhase(.open(talking: true))
        await controller.talkStopped()
        await controller.operatorTranscript("hello there", turn: controller.latestTurn)
        #expect(await brain.recap.map(\.operatorText) == ["hello there"])
    }
}
