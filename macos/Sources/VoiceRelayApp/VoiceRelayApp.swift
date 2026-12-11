import SwiftUI
import VoiceRelayCore

@main
struct VoiceRelayApp: App {
    var body: some Scene {
        MenuBarExtra("voice-relay", systemImage: "waveform") {
            Text("voice-relay")
            Divider()
            Button("Quit") { NSApplication.shared.terminate(nil) }
        }
    }
}
