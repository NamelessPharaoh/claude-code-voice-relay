import AVFoundation
import Speech
import SwiftUI
import VoiceRelayCore

/// First run: the permissions and the key voice-relay needs, each with its state and its fix.
/// The checks run again every second, so a change made in System Settings shows up here.
struct FirstRunView: View {
    let model: AppModel
    let done: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Set up voice-relay").font(.title2.weight(.semibold))
            Text("Talk to your Claude Code sessions with a held key. These steps run once.")
                .foregroundStyle(.secondary)
            TimelineView(.periodic(from: .now, by: 1)) { _ in
                VStack(alignment: .leading, spacing: 14) {
                    microphone
                    speech
                    accessibility
                    inputMonitoring
                    if model.settings.hotkey == .fn { globeKey }
                    apiKey
                }
            }
            HStack {
                Spacer()
                Button("Done") {
                    model.checkProblems()
                    done()
                }
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 480)
    }

    private var microphone: some View {
        let status = AVCaptureDevice.authorizationStatus(for: .audio)
        return Step(
            title: "Microphone", done: status == .authorized,
            detail: status == .denied
                ? "Turned off. System Settings › Privacy & Security › Microphone: turn on voice-relay."
                : "Needed to hear you while you hold the talk key."
        ) {
            if status == .notDetermined {
                Button("Allow") { AVCaptureDevice.requestAccess(for: .audio) { _ in } }
            } else if status == .denied {
                Button("Open Settings") { openSettings("Privacy_Microphone") }
            }
        }
    }

    private var speech: some View {
        let status = SFSpeechRecognizer.authorizationStatus()
        return Step(
            title: "Speech recognition", done: status == .authorized,
            detail: status == .denied
                ? "Turned off. System Settings › Privacy & Security › Speech Recognition: turn on voice-relay."
                : "Transcribes your words on this Mac, for the conversation log and for saying yes to approvals."
        ) {
            if status == .notDetermined {
                Button("Allow") { Task { _ = await SpeechTranscriber.requestAuthorization() } }
            } else if status == .denied {
                Button("Open Settings") { openSettings("Privacy_SpeechRecognition") }
            }
        }
    }

    private var accessibility: some View {
        Step(
            title: "Accessibility", done: KeyMonitor.canListenGlobally,
            detail: "Required. Lets voice-relay see the talk key while you work in other apps. "
                + "System Settings › Privacy & Security › Accessibility: turn on voice-relay, "
                + "then quit and reopen voice-relay."
        ) {
            if !KeyMonitor.canListenGlobally {
                Button("Allow") { KeyMonitor.requestAccessibility() }
                Button("Open Settings") { openSettings("Privacy_Accessibility") }
            }
        }
    }

    private var inputMonitoring: some View {
        Step(
            title: "Input Monitoring (if asked)", done: KeyMonitor.hasInputMonitoring,
            detail: "Some macOS versions also ask for this before keys from other apps arrive. "
                + "System Settings › Privacy & Security › Input Monitoring: turn on voice-relay."
        ) {
            if !KeyMonitor.hasInputMonitoring {
                Button("Open Settings") {
                    KeyMonitor.requestListenAccess()
                    openSettings("Privacy_ListenEvent")
                }
            }
        }
    }

    private var globeKey: some View {
        Step(
            title: "Fn (Globe) key", done: GlobeKeyCheck.isDoNothing(),
            detail: "Fn talks only when macOS does nothing else with it. "
                + "System Settings › Keyboard › Press 🌐 key to: Do Nothing. Or pick another talk key in Settings."
        ) {
            if !GlobeKeyCheck.isDoNothing() {
                Button("Open Keyboard Settings") {
                    NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.Keyboard-Settings.extension")!)
                }
            }
        }
    }

    private var apiKey: some View {
        VStack(alignment: .leading, spacing: 6) {
            Step(
                title: "ElevenLabs API key", done: !model.keyMissing,
                detail: "Stored in your Keychain. The voice line uses it only while you talk or news is told."
            ) {
                EmptyView()
            }
            if model.keyMissing { APIKeyField(model: model).padding(.leading, 30) }
        }
    }

    private func openSettings(_ anchor: String) {
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?\(anchor)")!)
    }
}

private struct Step<Action: View>: View {
    let title: String
    let done: Bool
    let detail: String
    @ViewBuilder let action: Action

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: done ? "checkmark.circle.fill" : "circle.dashed")
                .foregroundStyle(done ? Color.green : Color.secondary)
                .font(.title3)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.headline)
                Text(detail).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            Spacer()
            if !done { action.controlSize(.small) }
        }
    }
}
