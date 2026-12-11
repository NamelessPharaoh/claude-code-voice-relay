import Foundation
import Testing
@testable import VoiceRelayCore

private func resolved(_ path: String) -> String {
    URL(fileURLWithPath: path).resolvingSymlinksInPath().standardizedFileURL.path
}

@Test func onlySessionNeedsNoName() async {
    let registry = SessionRegistry(clock: ManualClock())
    _ = await registry.link(id: "a", name: "api", folder: "")
    #expect(await registry.find("") == .success("a"))
    #expect(await registry.find("  ") == .success("a"))
}

@Test func noSessionGivesTheNoneMessage() async {
    let registry = SessionRegistry(clock: ManualClock())
    let result = await registry.find("")
    #expect(result == .failure(.none))
    #expect(FindError.none.description
        == "no Claude Code session polls the bridge. Tell the operator to run /voice-relay.")
}

@Test func twoSessionsNeedAName() async {
    let registry = SessionRegistry(clock: ManualClock())
    _ = await registry.link(id: "a", name: "api", folder: "")
    _ = await registry.link(id: "b", name: "web", folder: "")
    let result = await registry.find("")
    #expect(result == .failure(.ambiguous(["api", "web"])))
    #expect(FindError.ambiguous(["api", "web"]).description
        == "2 sessions are linked: api, web. Ask the operator which one.")
    #expect(await registry.find("web") == .success("b"))
}

@Test func unknownNameListsTheLinkedSessions() async {
    let registry = SessionRegistry(clock: ManualClock())
    _ = await registry.link(id: "a", name: "api", folder: "")
    _ = await registry.link(id: "b", name: "web", folder: "")
    let result = await registry.find("shop")
    #expect(result == .failure(.unknown(name: "shop", linked: ["api", "web"])))
    #expect(result.failureDescription == "no linked session is named shop. The linked sessions: api, web.")
}

@Test func spokenNameMatchesLooselyLikePython() async {
    let registry = SessionRegistry(clock: ManualClock())
    _ = await registry.link(id: "a", name: "voice-relay", folder: "")
    _ = await registry.link(id: "b", name: "my_shop", folder: "")
    #expect(await registry.find("Voice Relay") == .success("a"))
    #expect(await registry.find("VOICE, RELAY!") == .success("a"))
    #expect(await registry.find("my shop") == .success("b"))
}

@Test func duplicateFolderNamesGetSuffix() async {
    let registry = SessionRegistry(clock: ManualClock())
    let first = await registry.link(id: "a", name: "api", folder: "")
    let second = await registry.link(id: "b", name: "api", folder: "")
    let third = await registry.link(id: "c", name: "api", folder: "")
    #expect(first.session.name == "api")
    #expect(second.session.name == "api 2")
    #expect(third.session.name == "api 3")
}

@Test func namesAreCollapsedCutAndDefaulted() async {
    let registry = SessionRegistry(clock: ManualClock())
    let spaced = await registry.link(id: "a", name: "  my   shop \n app ", folder: "")
    let long = await registry.link(id: "b", name: String(repeating: "x", count: 60), folder: "")
    let empty = await registry.link(id: "c", name: "   ", folder: "")
    #expect(spaced.session.name == "my shop app")
    #expect(long.session.name.count == 40)
    #expect(empty.session.name == "session")
}

@Test func relinkRefreshesAndIsNotNew() async {
    let clock = ManualClock()
    let registry = SessionRegistry(clock: clock)
    #expect(await registry.link(id: "a", name: "api", folder: "").isNew)
    clock.advance(by: .seconds(60))
    let again = await registry.link(id: "a", name: "other", folder: "")
    #expect(again.isNew == false)
    #expect(again.session.name == "api")
    clock.advance(by: .seconds(60))
    #expect(await registry.prune() == false)  // refreshed 60 s ago, under 90 s
}

@Test func folderIsResolved() async {
    let registry = SessionRegistry(clock: ManualClock())
    let linked = await registry.link(id: "a", name: "api", folder: "/tmp/../tmp/shop")
    #expect(linked.session.folder == resolved("/tmp/shop"))
}

@Test func onlyLiveSessionsAreFound() async {
    let clock = ManualClock()
    let registry = SessionRegistry(clock: clock)
    _ = await registry.link(id: "a", name: "api", folder: "")
    clock.advance(by: .seconds(6))
    #expect(await registry.find("api") == .failure(.none))
    _ = await registry.link(id: "a", name: "api", folder: "")  // a poll or relink makes it live
    #expect(await registry.find("api") == .success("a"))
}

@Test func unlinkRemovesOnce() async {
    let registry = SessionRegistry(clock: ManualClock())
    _ = await registry.link(id: "a", name: "api", folder: "")
    #expect(await registry.unlink(id: "a"))
    #expect(await registry.unlink(id: "a") == false)
    #expect(await registry.all().isEmpty)
}

@Test func sentCommandsComeOutInOrder() async {
    let registry = SessionRegistry(clock: ManualClock())
    _ = await registry.link(id: "a", name: "api", folder: "")
    await registry.send(id: "a", Command(kind: .task, text: "one"))
    await registry.send(id: "a", Command(kind: .abort))
    #expect(await registry.next(id: "a", timeout: .seconds(1)) == Command(kind: .task, text: "one"))
    #expect(await registry.next(id: "a", timeout: .seconds(1)) == Command(kind: .abort, text: ""))
}

@Test func nextReturnsNilAfterTimeout() async {
    let registry = SessionRegistry(clock: ManualClock())
    _ = await registry.link(id: "a", name: "api", folder: "")
    #expect(await registry.next(id: "a", timeout: .milliseconds(50)) == nil)
    #expect(await registry.next(id: "missing", timeout: .milliseconds(50)) == nil)
}

@Test func waitingNextGetsACommandSentLater() async {
    let registry = SessionRegistry(clock: ManualClock())
    _ = await registry.link(id: "a", name: "api", folder: "")
    let poll = Task { await registry.next(id: "a", timeout: .seconds(5)) }
    try? await Task.sleep(for: .milliseconds(50))
    await registry.send(id: "a", Command(kind: .decision, text: "yes"))
    #expect(await poll.value == Command(kind: .decision, text: "yes"))
}

@Test func aWaitingPollKeepsTheSessionLive() async {
    let clock = ManualClock()
    let registry = SessionRegistry(clock: clock)
    _ = await registry.link(id: "a", name: "api", folder: "")
    let poll = Task { await registry.next(id: "a", timeout: .milliseconds(300)) }
    try? await Task.sleep(for: .milliseconds(50))
    clock.advance(by: .seconds(200))
    #expect(await registry.find("api") == .success("a"))
    #expect(await registry.prune() == false)
    _ = await poll.value
}

@Test func unlinkReleasesAWaitingPoll() async {
    let registry = SessionRegistry(clock: ManualClock())
    _ = await registry.link(id: "a", name: "api", folder: "")
    let poll = Task { await registry.next(id: "a", timeout: .seconds(5)) }
    try? await Task.sleep(for: .milliseconds(50))
    await registry.unlink(id: "a")
    #expect(await poll.value == nil)
}

@Test func historyIsRequestedOnceUntilTaken() async {
    let registry = SessionRegistry(clock: ManualClock())
    _ = await registry.link(id: "a", name: "api", folder: "")
    await registry.wantHistory(id: "a")
    await registry.wantHistory(id: "a")
    #expect(await registry.next(id: "a", timeout: .milliseconds(50)) == Command(kind: .context, text: ""))
    #expect(await registry.next(id: "a", timeout: .milliseconds(50)) == nil)
    await registry.wantHistory(id: "a")
    #expect(await registry.next(id: "a", timeout: .milliseconds(50)) == Command(kind: .context, text: ""))
}

@Test func heldTaskGoesToNewLinkOfThatFolder() async {
    let registry = SessionRegistry(clock: ManualClock())
    await registry.hold(folder: "/tmp/shop", text: "run the tests")
    let other = await registry.link(id: "o", name: "other", folder: "/tmp/other")
    #expect(await registry.release(id: other.session.id) == false)
    let linked = await registry.link(id: "n", name: "shop", folder: "/tmp/../tmp/shop")
    #expect(await registry.release(id: linked.session.id))
    #expect(await registry.next(id: "n", timeout: .milliseconds(50)) == Command(kind: .task, text: "run the tests"))
    #expect(await registry.all().first { $0.id == "n" }?.running == true)
    #expect(await registry.release(id: "n") == false)  // delivered once
}

@Test func heldTaskExpires() async {
    let clock = ManualClock()
    let registry = SessionRegistry(clock: clock)
    await registry.hold(folder: "/tmp/shop", text: "run the tests")
    clock.advance(by: .seconds(301))
    _ = await registry.link(id: "n", name: "shop", folder: "/tmp/shop")
    #expect(await registry.release(id: "n") == false)
    #expect(await registry.next(id: "n", timeout: .milliseconds(50)) == nil)
    #expect(await registry.all().first?.running == false)
}

@Test func staleSessionIsPruned() async {
    let clock = ManualClock()
    let registry = SessionRegistry(clock: clock)
    _ = await registry.link(id: "a", name: "api", folder: "")
    clock.advance(by: .seconds(89))
    #expect(await registry.prune() == false)
    clock.advance(by: .seconds(2))
    #expect(await registry.prune())
    #expect(await registry.all().isEmpty)
}

@Test func runningAndWaitingFlagsAreSettable() async {
    let registry = SessionRegistry(clock: ManualClock())
    _ = await registry.link(id: "a", name: "api", folder: "")
    await registry.setRunning(id: "a", true)
    await registry.setWaiting(id: "a", true)
    let info = await registry.all()[0]
    #expect(info.running && info.waiting)
}

@Test func commandJSONIsWhatTheHookExpects() throws {
    let data = try JSONEncoder().encode(Command(kind: .task, text: "go"))
    let object = try JSONSerialization.jsonObject(with: data) as? [String: String]
    #expect(object == ["kind": "task", "text": "go"])
}

private extension Result where Failure == FindError {
    var failureDescription: String? {
        if case .failure(let error) = self { return error.description }
        return nil
    }
}
