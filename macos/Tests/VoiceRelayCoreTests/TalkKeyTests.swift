import Testing
@testable import VoiceRelayCore

private let base = ContinuousClock.now
private func at(_ ms: Int) -> ContinuousClock.Instant { base.advanced(by: .milliseconds(ms)) }

@Test func holdOpensAfterTheHoldTimeAndTalksUntilRelease() {
    var key = TalkKey()
    #expect(key.press(at: at(0)) == .startTalking)
    #expect(key.state == .holding)
    #expect(key.tick(at: at(249)) == .none, "not open before 250 ms")
    #expect(key.tick(at: at(250)) == .confirmTalking)
    #expect(key.tick(at: at(300)) == .none, "confirmed once")
    #expect(key.release(at: at(1000)) == .stopTalking)
    #expect(key.state == .idle)
}

@Test func releaseAfterTheHoldTimeStopsEvenWhenNoTickConfirmed() {
    var key = TalkKey()
    _ = key.press(at: at(0))
    // The 100 ms timer has not fired since 250 ms: the release decides from the timestamps.
    #expect(key.release(at: at(260)) == .stopTalking)
    #expect(key.state == .idle)
}

@Test func doubleTapLatches() {
    var key = TalkKey()
    #expect(key.press(at: at(0)) == .startTalking)
    #expect(key.release(at: at(100)) == .none)
    #expect(key.tick(at: at(200)) == .none)
    #expect(key.press(at: at(250)) == .confirmTalking)
    #expect(key.state == .latched)
    #expect(key.release(at: at(300)) == .none)
    #expect(key.state == .latched)
    // Latched stays open well past the window.
    #expect(key.tick(at: at(5000)) == .none)
    #expect(key.state == .latched)
}

@Test func tapWhileLatchedStops() {
    var key = TalkKey()
    _ = key.press(at: at(0))
    _ = key.release(at: at(100))
    _ = key.press(at: at(250))
    _ = key.release(at: at(300))
    #expect(key.press(at: at(5000)) == .none)
    #expect(key.state == .latched)
    #expect(key.release(at: at(5100)) == .stopTalking)
    #expect(key.state == .idle)
}

@Test func loneTapCancelsAfterTheWindowAndNeverConfirms() {
    var key = TalkKey()
    #expect(key.press(at: at(0)) == .startTalking)
    #expect(key.release(at: at(100)) == .none)
    #expect(key.tick(at: at(300)) == .none, "a released tap is not confirmed by the hold time")
    #expect(key.tick(at: at(349)) == .none)
    #expect(key.state == .holding)
    #expect(key.tick(at: at(350)) == .cancelTalking)
    #expect(key.state == .idle)
    #expect(key.tick(at: at(500)) == .none)
}

@Test func slowSecondPressIsANewHold() {
    var key = TalkKey()
    #expect(key.press(at: at(0)) == .startTalking)
    #expect(key.release(at: at(100)) == .none)
    #expect(key.tick(at: at(350)) == .cancelTalking)
    #expect(key.press(at: at(400)) == .startTalking)
    #expect(key.state == .holding)
    #expect(key.tick(at: at(650)) == .confirmTalking)
    #expect(key.release(at: at(900)) == .stopTalking)
    #expect(key.state == .idle)
}

@Test func slowSecondPressWithoutTickIsStillNotALatch() {
    var key = TalkKey()
    _ = key.press(at: at(0))
    _ = key.release(at: at(100))
    #expect(key.press(at: at(400)) == .none)
    #expect(key.state == .holding)
    #expect(key.tick(at: at(649)) == .none, "the hold time counts from the second press")
    #expect(key.release(at: at(900)) == .stopTalking)
    #expect(key.state == .idle)
}

@Test func chordWhileHeldCancels() {
    var key = TalkKey()
    _ = key.press(at: at(0))
    #expect(key.chord(at: at(80)) == .cancelTalking)
    #expect(key.state == .idle)
    #expect(key.release(at: at(150)) == .none, "the key up after a chord does nothing")
    #expect(key.tick(at: at(400)) == .none)
}

@Test func chordAfterTheHoldOpenedStillCancels() {
    var key = TalkKey()
    _ = key.press(at: at(0))
    #expect(key.tick(at: at(300)) == .confirmTalking)
    #expect(key.chord(at: at(400)) == .cancelTalking)
    #expect(key.release(at: at(500)) == .none)
}

@Test func typingWhileLatchedOrBetweenTapsIsNotAChord() {
    var key = TalkKey()
    _ = key.press(at: at(0))
    _ = key.release(at: at(100))
    #expect(key.chord(at: at(150)) == .none, "the talk key is up between the taps")
    _ = key.press(at: at(250))
    _ = key.release(at: at(300))
    #expect(key.chord(at: at(2000)) == .none)
    #expect(key.state == .latched)
}

@Test func latchEndsAtTheTalkCeiling() {
    var key = TalkKey()
    _ = key.press(at: at(0))
    _ = key.release(at: at(100))
    _ = key.press(at: at(250))
    _ = key.release(at: at(300))
    #expect(key.tick(at: at(119_999)) == .none)
    #expect(key.tick(at: at(120_000)) == .cutOff)
    #expect(key.state == .idle)
    #expect(key.press(at: at(121_000)) == .startTalking, "the next press starts a new talk")
}

@Test func heldKeyEndsAtTheTalkCeiling() {
    var key = TalkKey()
    _ = key.press(at: at(0))
    _ = key.tick(at: at(300))
    #expect(key.tick(at: at(120_000)) == .cutOff)
    #expect(key.release(at: at(130_000)) == .none, "a lost or late key up does nothing")
}

@Test func customWindowIsHonoured() {
    var key = TalkKey(doubleTapWindow: .milliseconds(200))
    _ = key.press(at: at(0))
    _ = key.release(at: at(50))
    #expect(key.tick(at: at(200)) == .cancelTalking)
}
