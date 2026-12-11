import Testing
@testable import VoiceRelayCore

@Test func versionIsSemver() {
    #expect(VoiceRelay.version.split(separator: ".").count == 3)
}
