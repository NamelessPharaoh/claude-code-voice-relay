import Foundation
import Testing
@testable import VoiceRelayCore

/// Talk turns and their transcripts (final review fixes): the hold before the line opens, lone
/// taps, chords, the talk ceiling, and tool calls that wait for their own turn's words.
@Suite struct LineTurnTests {
    let clock = ManualClock()
    let log = CallLog()
    let lines: FakeLines
    let registry: SessionRegistry
    let brain: Brain
    let controller: LineController

    init() {
        lines = FakeLines(log: log)
        var settings = AppSettings.defaults
        settings.idleGraceSeconds = 10
        settings.narrationSeconds = 30
        registry = SessionRegistry(clock: clock)
        brain = Brain(
            registry: registry, settings: settings, opener: FakeOpener(), rules: "RULES",
            clock: clock)
        let lines = lines
        controller = LineController(
            line: { lines.make() }, brain: brain, settings: settings, audio: FakeAudio(log: log),
            chimes: FakeChimes(log: log), clock: clock)
    }

    private func hold() async {
        await controller.talkStarted()
        await controller.talkConfirmed()
    }

    private func waitPhase(_ wanted: LineController.Phase) async {
        let controller = controller
        let reached = await eventually { await controller.phase == wanted }
        #expect(reached, "phase \(wanted)")
    }

    private func waitLog(_ call: String) async {
        let log = log
        let reached = await eventually { log.count(call) >= 1 }
        #expect(reached, "\(call) in \(log.all)")
    }

    private func sent(_ prefix: String) -> Bool { log.all.contains { $0.hasPrefix(prefix) } }

    /// Every reply asked for is done.
    private func settle(_ line: FakeLine, dones: Int) async {
        for _ in 0..<dones { line.emit(.responseDone) }
        let controller = controller
        #expect(await eventually { await controller.repliesInFlight == 0 })
    }

    private func said() async -> [String] { await brain.recap.map(\.operatorText) }

    private func call(_ id: String, _ name: String, _ arguments: String) throws -> FakeLine {
        let line = try #require(lines.last)
        line.emit(.functionCall(callId: id, name: name, arguments: arguments))
        return line
    }

    // MARK: - Press, tap, chord, ceiling

    @Test func loneTapOpensNothing() async {
        await controller.talkStarted()
        await controller.audio(Data(count: 4))
        await controller.talkCancelled()
        #expect(lines.count == 0)
        #expect(await controller.phase == .closed)
        #expect(log.index("commit") == nil)
    }

    @Test func releaseBeforeTheHoldTimeStillSendsTheTurn() async {
        await controller.talkStarted()
        await controller.audio(Data(count: 4))
        await controller.talkStopped()
        await waitLog("commit")
        let appended = log.index("append:4") ?? .max
        let commit = log.index("commit") ?? .min
        #expect(appended < commit, "the buffered audio goes before the commit: \(log.all)")
    }

    @Test func chordAfterTheHoldClosesWithoutCommit() async {
        await hold()
        await waitPhase(.open(talking: true))
        await controller.talkCancelled()
        await waitPhase(.closed)
        #expect(log.index("chimeClose") != nil)
        #expect(log.index("commit") == nil)
    }

    @Test func chordWhileTheLineOpensCommitsNothing() async throws {
        lines.holdNextOpen()
        let controller = controller
        let press = Task { await controller.talkStarted(); await controller.talkConfirmed() }
        let line = try #require(await eventually { lines.last?.openEntered == true } ? lines.last : nil)
        await controller.audio(Data(count: 4))
        await controller.talkCancelled()
        line.releaseOpen()
        await press.value
        let clock = clock
        let closed = await eventually {
            clock.advance(by: .seconds(11))
            await controller.tick()
            return await controller.phase == .closed
        }
        #expect(closed)
        #expect(log.index("commit") == nil)
        #expect(!sent("append:"), "\(log.all)")
    }

    // MARK: - Talk ceiling

    /// 0.3 s of digital silence, PCM16 mono 24 kHz.
    private let quiet = Data(count: 14_400)
    /// 0.1 s at half scale.
    private let speech = toPCM16([Float](repeating: 0.5, count: 2_400))

    @Test func pauseBeforeTheCeilingSendsNothing() async {
        await hold()
        await waitPhase(.open(talking: true))
        clock.advance(by: .seconds(60))
        for _ in 0..<4 { await controller.audio(quiet) }
        await controller.tick()
        #expect(log.index("commit") == nil)
        #expect(await controller.phase == .open(talking: true))
    }

    @Test func longTalkSendsAtNextPause() async {
        await hold()
        await waitPhase(.open(talking: true))
        clock.advance(by: .seconds(121))
        await controller.audio(speech)
        await controller.audio(quiet)
        #expect(log.index("commit") == nil, "0.3 s is no pause yet")
        await controller.audio(speech)
        await controller.audio(quiet)
        #expect(log.index("commit") == nil, "the speech restarted the pause")
        await controller.audio(quiet)
        #expect(log.count("commit") == 1)
        #expect(log.count("respond") == 1)
        #expect(log.count("append:\(quiet.count)") == 3, "every chunk was sent: \(log.all)")
        #expect(log.count("append:\(speech.count)") == 2)
        #expect(log.index("close") == nil && log.index("chimeClose") == nil, "nothing dropped")
        #expect(log.count("stopCapture") == 1)
        #expect(await controller.phase == .open(talking: false))
        await controller.talkStopped()
        #expect(log.count("commit") == 1, "the late key up sends nothing more")
    }

    @Test func longTalkWithoutPauseSendsAt150() async {
        await hold()
        await waitPhase(.open(talking: true))
        clock.advance(by: .seconds(121))
        await controller.audio(speech)
        clock.advance(by: .seconds(28))
        await controller.audio(speech)
        await controller.tick()
        #expect(log.index("commit") == nil)
        clock.advance(by: .seconds(1))
        await controller.tick()
        #expect(log.count("commit") == 1)
        #expect(log.count("respond") == 1)
        #expect(log.index("chimeClose") == nil)
        #expect(await controller.phase == .open(talking: false))
    }

    /// Latches, says something, and lets the ceiling send it at a pause. Returns the sent turn.
    private func latchSentAtCeiling() async -> Int {
        await controller.talkStarted()
        await controller.talkConfirmed(latched: true)
        await waitPhase(.open(talking: true))
        let turn = await controller.latestTurn
        await controller.audio(speech)
        clock.advance(by: .seconds(121))
        await controller.audio(quiet)
        await controller.audio(quiet)
        #expect(log.count("commit") == 1)
        return turn
    }

    @Test func latchRestartsCeilingAfterSend() async {
        let firstTurn = await latchSentAtCeiling()
        #expect(log.count("respond") == 1)
        #expect(log.index("cancel") == nil, "the reply it asked for is not cut off")
        #expect(await controller.phase == .open(talking: true), "still latched")
        #expect(await controller.latestTurn == firstTurn + 1, "a new turn")
        #expect(log.count("startCapture") == 2)
        // The ceiling restarted at the send: a pause 100 s later sends nothing.
        clock.advance(by: .seconds(50))
        await controller.audio(speech)
        clock.advance(by: .seconds(50))
        for _ in 0..<4 { await controller.audio(quiet) }
        await controller.tick()
        #expect(log.count("commit") == 1)
        clock.advance(by: .seconds(21))
        await controller.audio(quiet)
        await controller.audio(quiet)
        #expect(log.count("commit") == 2)
    }

    @Test func tapAfterPauseSendDoesNotCommitAgain() async {
        _ = await latchSentAtCeiling()
        await controller.audio(quiet)
        await controller.talkStopped()
        #expect(log.count("commit") == 1, "nothing was said since the send: \(log.all)")
        #expect(log.count("respond") == 1)
        #expect(await controller.phase == .open(talking: false))
    }

    @Test func longTurnTranscriptAfterTheTapStaysWithIt() async {
        let turn = await latchSentAtCeiling()
        await controller.talkStopped()
        await controller.operatorTranscript("in api run the tests", turn: turn)
        #expect(await said() == ["in api run the tests"])
    }

    @Test func silentLatchClosesAfter60s() async {
        await controller.talkStarted()
        await controller.talkConfirmed(latched: true)
        await waitPhase(.open(talking: true))
        clock.advance(by: .seconds(59))
        await controller.audio(quiet)
        await controller.tick()
        #expect(await controller.phase == .open(talking: true))
        clock.advance(by: .seconds(1))
        await controller.tick()
        await waitPhase(.closed)
        #expect(log.index("chimeClose") != nil)
        #expect(log.index("commit") == nil, "a silent turn is never sent")
        #expect(await controller.status.talksEnded == 1)
    }

    @Test func silentHoldEndsAtTheBackstopWithoutSending() async {
        await hold()
        await waitPhase(.open(talking: true))
        clock.advance(by: .seconds(150))
        await controller.audio(quiet)
        await controller.tick()
        #expect(log.index("commit") == nil, "a silent turn is never sent")
        #expect(log.count("stopCapture") == 1)
        #expect(await controller.status.talksEnded == 1)
    }

    @Test func lostKeyUpHoldEndsAfterCeilingSend() async {
        await hold()
        await waitPhase(.open(talking: true))
        await controller.audio(speech)
        clock.advance(by: .seconds(121))
        await controller.audio(quiet)
        await controller.audio(quiet)
        #expect(log.count("commit") == 1)
        #expect(log.count("stopCapture") == 1, "the mic is off though no key up came")
        #expect(await controller.status.talksEnded == 1, "the talk key is told to drop the hold")
        #expect(await controller.phase == .open(talking: false))
        // No key up ever comes: the line idles and closes as usual.
        await settle(try! #require(lines.last), dones: 1)
        clock.advance(by: .seconds(11))
        await controller.tick()
        await waitPhase(.closed)
        #expect(log.count("commit") == 1)
    }

    @Test func noisyLatchClosesAtTenMinutes() async {
        await controller.talkStarted()
        await controller.talkConfirmed(latched: true)
        await waitPhase(.open(talking: true))
        // A loud room: never a pause, so each turn is sent at the 150 s backstop.
        for _ in 0..<20 {
            clock.advance(by: .seconds(30))
            await controller.audio(speech)
            await controller.tick()
        }
        #expect(log.count("commit") == 4, "sent at 150, 300, 450 and, at ten minutes, the rest")
        #expect(await controller.phase == .open(talking: false))
        #expect(await controller.status.talksEnded == 1)
        await controller.audio(speech)
        await settle(try! #require(lines.last), dones: 4)
        clock.advance(by: .seconds(11))
        await controller.tick()
        await waitPhase(.closed)
        #expect(log.index("chimeClose") != nil)
        #expect(log.count("commit") == 4)
    }

    @Test func unconfirmedPressDoesNotCutTheVoice() async throws {
        await hold()
        await waitPhase(.open(talking: true))
        await controller.talkStopped()
        let line = try #require(lines.last)
        line.emit(.audioDelta(Data([0, 0])))
        await waitPhase(.speaking)
        let flushes = log.count("flush")
        await controller.talkStarted()
        await controller.audio(Data(count: 6))
        #expect(log.count("flush") == flushes)
        #expect(log.index("cancel") == nil)
        #expect(log.index("append:6") == nil, "buffered until the hold time")
        await controller.talkCancelled()
        #expect(log.index("cancel") == nil)
    }

    // MARK: - Transcripts and tool calls

    @Test func transcriptBeforeTheCommitCounts() async {
        await hold()
        await waitPhase(.open(talking: true))
        await controller.operatorTranscript("hello", turn: controller.latestTurn)
        await controller.talkStopped()
        #expect(await eventually { await said() == ["hello"] })
    }

    @Test func riskyYesHeardAfterTheToolCall() async throws {
        _ = await registry.link(id: "shop", name: "shop", folder: "")
        await hold()
        await controller.talkStopped()
        await controller.operatorTranscript("git push", turn: controller.latestTurn)
        let line = try call("c1", "send_task", #"{"text":"git push"}"#)
        await waitLog("toolResult:c1:\(Brain.confirmFirst)")
        await settle(line, dones: 2)

        await hold()
        await controller.talkStopped()
        let turn = await controller.latestTurn
        _ = try call("c2", "send_task", #"{"text":"git push"}"#)
        try await Task.sleep(for: .milliseconds(100))
        #expect(!sent("toolResult:c2"), "the call waits for the turn's words")
        await controller.operatorTranscript("yes", turn: turn)
        await waitLog("toolResult:c2:sent to shop")
    }

    @Test func callGivesUpAfterTheWaitAndTheLateTranscriptIsDropped() async throws {
        _ = await registry.link(id: "shop", name: "shop", folder: "")
        await registry.setWaiting(id: "shop", true)
        _ = await brain.handle(.waiting(id: "shop", action: "Bash npm test", prompt: "p1"))
        await hold()
        await controller.talkStopped()
        let first = await controller.latestTurn
        let line = try call("c1", "approve", #"{"allow":true}"#)
        let clock = clock, controller = controller, log = log
        let gaveUp = await eventually {
            clock.advance(by: .seconds(LineController.transcriptWaitSeconds))
            await controller.tick()
            return log.all.contains { $0.hasPrefix("toolResult:c1:") }
        }
        #expect(gaveUp)
        #expect(log.count("toolResult:c1:not sent: to allow, the operator must say yes in their own words") == 1)
        await controller.operatorTranscript("yes", turn: first)
        #expect(await said() == [""], "a late transcript is not recorded")
        await settle(line, dones: 2)

        await hold()
        await controller.talkStopped()
        await controller.operatorTranscript("what is it", turn: controller.latestTurn)
        _ = try call("c2", "approve", #"{"allow":true}"#)
        await waitLog("toolResult:c2:not sent: to allow, the operator must say yes in their own words")
    }

    @Test func lateTranscriptOfThePreviousTurnIsDropped() async {
        await hold()
        await controller.talkStopped()
        let first = await controller.latestTurn
        await hold()
        await controller.talkStopped()
        let second = await controller.latestTurn
        await controller.operatorTranscript("first", turn: first)
        await controller.operatorTranscript("second", turn: second)
        #expect(await said() == ["", "second"])
    }

    @Test func noHearingRefusesRiskyCallsAtOnce() async throws {
        _ = await registry.link(id: "shop", name: "shop", folder: "")
        await brain.setHearing(false)
        await hold()
        await controller.talkStopped()
        _ = try call("c1", "send_task", #"{"text":"git push"}"#)
        await waitLog("toolResult:c1:\(Brain.approveOnScreen)")
        #expect(await brain.pendingRisky?.text == "git push")
    }

    @Test func bargeInWhileWaitingDropsTheCall() async throws {
        _ = await registry.link(id: "shop", name: "shop", folder: "")
        await hold()
        await controller.talkStopped()
        let first = await controller.latestTurn
        _ = try call("c1", "send_task", #"{"text":"run the tests"}"#)
        try await Task.sleep(for: .milliseconds(100))
        await hold()
        await controller.operatorTranscript("run the tests", turn: first)
        try await Task.sleep(for: .milliseconds(100))
        #expect(!sent("toolResult:c1"), "\(log.all)")
        #expect(await registry.next(id: "shop", timeout: .milliseconds(20)) == nil)
    }

    // MARK: - Recap

    @Test func replyThatEndsFirstJoinsTheLateTranscript() async throws {
        await hold()
        await controller.talkStopped()
        let turn = await controller.latestTurn
        let line = try #require(lines.last)
        line.emit(.transcriptDelta("all green"))
        await settle(line, dones: 1)
        await controller.operatorTranscript("status?", turn: turn)
        #expect(await brain.recap.last == Exchange(operatorText: "status?", assistantText: "all green"))
    }

    @Test func replyAfterTheTranscriptFillsTheRecap() async throws {
        await hold()
        await controller.operatorTranscript("status?", turn: controller.latestTurn)
        await controller.talkStopped()
        let line = try #require(lines.last)
        line.emit(.transcriptDelta("on it"))
        line.emit(.responseDone)
        let brain = brain
        #expect(await eventually {
            await brain.recap.last == Exchange(operatorText: "status?", assistantText: "on it")
        })
    }
}
