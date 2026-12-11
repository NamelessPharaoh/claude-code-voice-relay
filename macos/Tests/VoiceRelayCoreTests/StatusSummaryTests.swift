import Testing
@testable import VoiceRelayCore

private let closed = LineStatus(phase: .closed, caption: "", error: nil)

private func session(_ id: String, running: Bool = false, waiting: Bool = false) -> SessionInfo {
    SessionInfo(id: id, name: id, folder: "", running: running, waiting: waiting)
}

@Test func problemBeatsEverything() {
    let busy = [session("a", running: true), session("b", waiting: true)]
    let talking = LineStatus(phase: .open(talking: true), caption: "", error: nil)
    #expect(summarize(sessions: busy, line: talking, keyMissing: true).kind == .problem)
    let failed = LineStatus(phase: .closed, caption: "", error: "The Realtime server did not answer in time")
    #expect(summarize(sessions: busy, line: failed, keyMissing: false).kind == .problem)
}

@Test func waitingSessionIsNeedsOK() {
    let sessions = [session("a", running: true), session("b", waiting: true)]
    let talking = LineStatus(phase: .open(talking: true), caption: "", error: nil)
    #expect(summarize(sessions: sessions, line: talking, keyMissing: false).kind == .needsOK)
    #expect(summarize(sessions: sessions, line: closed, keyMissing: false).kind == .needsOK)
}

@Test func listeningBeatsWorking() {
    let sessions = [session("a", running: true)]
    #expect(summarize(sessions: sessions, line: closed, keyMissing: false).kind == .working)
    for phase in [LineController.Phase.opening, .open(talking: true), .open(talking: false), .speaking] {
        let line = LineStatus(phase: phase, caption: "", error: nil)
        #expect(summarize(sessions: sessions, line: line, keyMissing: false).kind == .listening)
    }
    let closing = LineStatus(phase: .closing, caption: "", error: nil)
    #expect(summarize(sessions: sessions, line: closing, keyMissing: false).kind == .working)
    #expect(summarize(sessions: [session("a")], line: closed, keyMissing: false).kind == .idle)
}

@Test func countIsLinkedSessions() {
    #expect(summarize(sessions: [], line: closed, keyMissing: false) == IconState(kind: .idle, linkedSessions: 0))
    let three = [session("a"), session("b", running: true), session("c", waiting: true)]
    #expect(summarize(sessions: three, line: closed, keyMissing: true).linkedSessions == 3)
}

@Test func aPromptAtTheScreenIsNeedsOK() {
    var held = SessionInfo(id: "a", name: "a", folder: "", running: true)
    held.atScreen = true
    #expect(summarize(sessions: [held], line: closed, keyMissing: false).kind == .needsOK)
}
