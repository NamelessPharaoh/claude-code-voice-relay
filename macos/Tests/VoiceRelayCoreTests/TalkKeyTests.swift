import Testing
@testable import VoiceRelayCore

private let base = ContinuousClock.now
private func at(_ ms: Int) -> ContinuousClock.Instant { base.advanced(by: .milliseconds(ms)) }

@Test func holdTalksUntilRelease() {
    var key = TalkKey()
    #expect(key.press(at: at(0)) == .startTalking)
    #expect(key.state == .holding)
    #expect(key.release(at: at(1000)) == .stopTalking)
    #expect(key.state == .idle)
}

@Test func doubleTapLatches() {
    var key = TalkKey()
    #expect(key.press(at: at(0)) == .startTalking)
    #expect(key.release(at: at(100)) == .none)
    #expect(key.tick(at: at(200)) == .none)
    #expect(key.press(at: at(250)) == .none)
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

@Test func slowSecondPressIsANewHold() {
    var key = TalkKey()
    #expect(key.press(at: at(0)) == .startTalking)
    #expect(key.release(at: at(100)) == .none)
    // The app's timer fires once the window ends and closes the first tap.
    #expect(key.tick(at: at(350)) == .stopTalking)
    #expect(key.state == .idle)
    // Second press at 400 ms is a new hold, not a latch.
    #expect(key.press(at: at(400)) == .startTalking)
    #expect(key.state == .holding)
    #expect(key.release(at: at(900)) == .stopTalking)
    #expect(key.state == .idle)
}

@Test func slowSecondPressWithoutTickIsStillNotALatch() {
    var key = TalkKey()
    _ = key.press(at: at(0))
    _ = key.release(at: at(100))
    #expect(key.press(at: at(400)) == .none)
    #expect(key.state == .holding)
    #expect(key.release(at: at(900)) == .stopTalking)
    #expect(key.state == .idle)
}

@Test func singleShortTapStopsAfterWindow() {
    var key = TalkKey()
    #expect(key.press(at: at(0)) == .startTalking)
    #expect(key.release(at: at(100)) == .none)
    #expect(key.tick(at: at(349)) == .none)
    #expect(key.state == .holding)
    #expect(key.tick(at: at(350)) == .stopTalking)
    #expect(key.state == .idle)
    #expect(key.tick(at: at(500)) == .none)
}

@Test func pressLongerThanTheWindowIsAHoldNotATap() {
    var key = TalkKey()
    _ = key.press(at: at(0))
    #expect(key.release(at: at(350)) == .stopTalking)
    #expect(key.state == .idle)
}

@Test func customWindowIsHonoured() {
    var key = TalkKey(doubleTapWindow: .milliseconds(200))
    _ = key.press(at: at(0))
    _ = key.release(at: at(50))
    #expect(key.tick(at: at(200)) == .stopTalking)
}
