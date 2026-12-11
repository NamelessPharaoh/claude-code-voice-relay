import Foundation
import Testing
@testable import VoiceRelayCore

/// Speech recognition off, prompt ids and the reply recap (final review fixes).
@Suite struct BrainHearingTests {
    let clock = ManualClock()
    let registry: SessionRegistry
    let brain: Brain

    init() {
        registry = SessionRegistry(clock: clock)
        brain = Brain(
            registry: registry, settings: AppSettings.defaults, opener: FakeOpener(), rules: "RULES",
            clock: clock)
    }

    private func link(_ id: String) async {
        let (info, _) = await registry.link(id: id, name: id, folder: "")
        await registry.release(id: id)
        _ = await brain.handle(.linked(info))
    }

    private func call(_ name: String, _ arguments: [String: Any], words: String = "") async -> String {
        let json = String(data: try! JSONSerialization.data(withJSONObject: arguments), encoding: .utf8)!
        return await brain.callTool(name: name, arguments: json, duringNews: false, operatorWords: words)
    }

    @Test func riskyTaskWithoutHearingAsksForTheScreen() async {
        await link("shop")
        await brain.setHearing(false)
        #expect(await call("send_task", ["text": "git push"], words: "git push") == Brain.approveOnScreen)
        #expect(await brain.pendingRisky?.text == "git push", "the click can still send it")
        await brain.record(Exchange(operatorText: "", assistantText: ""))
        // A yes the transcriber did not hear cannot release it.
        #expect(await call("send_task", ["text": "git push"], words: "yes") == Brain.approveOnScreen)
        #expect(await call("approve", ["allow": true], words: "yes") == Brain.approveOnScreen)
        #expect(await brain.pendingRisky?.text == "git push")
        #expect(await brain.confirmPending(true) == "sent to shop")
    }

    @Test func promptApprovalWithoutHearingAsksForTheScreen() async {
        await link("shop")
        await registry.setWaiting(id: "shop", true)
        _ = await brain.handle(.waiting(id: "shop", action: "Bash npm test", prompt: "p1"))
        await brain.setHearing(false)
        #expect(await call("approve", ["allow": true], words: "yes") == Brain.approveOnScreen)
        #expect(await call("approve", ["allow": false], words: "no") == Brain.approveOnScreen)
        #expect(await registry.all().first?.waiting == true, "nothing was sent")
    }

    @Test func promptWithoutIdIsNotAnsweredByVoice() async {
        await link("shop")
        await registry.setWaiting(id: "shop", true)
        _ = await brain.handle(.waiting(id: "shop", action: "Bash npm test", prompt: ""))
        #expect(await brain.decide(session: "shop", allow: true) == false)
        #expect(await call("approve", ["allow": true], words: "yes go ahead").contains("cannot be answered by voice"))
    }

    @Test func replyFillsTheRecap() async {
        await brain.record(Exchange(operatorText: "status?", assistantText: ""))
        await brain.noteReply("all green")
        #expect(await brain.recap.last == Exchange(operatorText: "status?", assistantText: "all green"))
    }
}
