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
    #expect(d.showInDock == false)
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
    s.showInDock = true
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
    #expect(s.showInDock == false)
}

@Test func oldFileWithTheHoldSettingStillLoads() throws {
    // permissionHoldSeconds is no longer shown in Settings; files that have it still load.
    let json = #"{"voice":"bob","permissionHoldSeconds":45,"idleGraceSeconds":12}"#
    let url = tempURL()
    try FileManager.default.createDirectory(
        at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data(json.utf8).write(to: url)
    let s = AppSettings.load(from: url)
    #expect(s.voice == "bob")
    #expect(s.idleGraceSeconds == 12)
}
