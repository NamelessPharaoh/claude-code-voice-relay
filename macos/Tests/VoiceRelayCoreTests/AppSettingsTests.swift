import Foundation
import Testing
@testable import VoiceRelayCore

private func tempURL() -> URL {
    FileManager.default.temporaryDirectory
        .appendingPathComponent(UUID().uuidString)
        .appendingPathComponent("app.json")
}

@Test func defaultsMatchSpec() {
    let d = AppSettings.defaults
    #expect(d.hotkey == .fn)
    #expect(d.model == "eleven_realtime_v1_mini")
    #expect(d.narrationSeconds == 30)
    #expect(d.idleGraceSeconds == 10)
    #expect(d.permissionHoldSeconds == 30)
    #expect(d.chimes == true)
    #expect(d.rulesFile == "")
}

@Test func talkKeyMustNotFireWhileTyping() {
    let shift: UInt = 1 << 17, control: UInt = 1 << 18, option: UInt = 1 << 19, command: UInt = 1 << 20
    #expect(Hotkey.fn.isAllowed)
    for flag in [shift, control, option, command] {
        #expect(Hotkey.modifier(flag).isAllowed)
        #expect(Hotkey.key(keyCode: 49, modifiers: flag).isAllowed)
    }
    #expect(!Hotkey.modifier(0).isAllowed)
    #expect(!Hotkey.key(keyCode: 49, modifiers: 0).isAllowed, "Space alone fires on every space typed")
    #expect(!Hotkey.key(keyCode: 0, modifiers: 1 << 16).isAllowed, "Caps Lock is not a modifier for this")
    for f13to20: UInt16 in [105, 107, 113, 106, 64, 79, 80, 90] {
        #expect(Hotkey.key(keyCode: f13to20, modifiers: 0).isAllowed)
    }
    #expect(!Hotkey.key(keyCode: 122, modifiers: 0).isAllowed, "F1 alone is a media key on most Macs")
}

@Test func missingFileGivesDefaults() {
    #expect(AppSettings.load(from: tempURL()) == AppSettings.defaults)
}

@Test func roundTripKeepsValues() throws {
    var s = AppSettings.defaults
    s.hotkey = .key(keyCode: 49, modifiers: 256)
    s.voice = "alice"
    s.speed = 1.2
    s.chimes = false
    s.projectsFolder = "/tmp/projects"
    s.terminalCommand = "open -a Terminal"
    s.rulesFile = "~/rules.md"
    let url = tempURL()
    try s.save(to: url)
    #expect(AppSettings.load(from: url) == s)
}

@Test func unknownFieldsAreIgnored() throws {
    let json = #"{"voice":"bob","somethingNew":42}"#
    let url = tempURL()
    try FileManager.default.createDirectory(
        at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data(json.utf8).write(to: url)
    let s = AppSettings.load(from: url)
    #expect(s.voice == "bob")
    #expect(s.model == AppSettings.defaults.model)
}
