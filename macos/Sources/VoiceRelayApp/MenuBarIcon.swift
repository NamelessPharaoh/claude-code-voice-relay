import AppKit
import VoiceRelayCore

/// The menu bar icon: a waveform coloured by state (grey idle, green listening, blue working,
/// orange needs your OK, red problem), with the linked-session count next to it.
@MainActor
enum MenuBarIcon {
    static func apply(_ state: IconState, to button: NSStatusBarButton) {
        button.image = image(for: state.kind)
        button.imagePosition = .imageLeading
        button.font = .monospacedDigitSystemFont(ofSize: NSFont.systemFontSize, weight: .regular)
        button.title = state.linkedSessions > 0 ? "\(state.linkedSessions)" : ""
        button.toolTip = "voice-relay: \(description(state))"
    }

    static func image(for kind: IconState.Kind) -> NSImage? {
        let symbol = kind == .problem ? "exclamationmark.triangle.fill" : "waveform"
        let size = NSImage.SymbolConfiguration(pointSize: 14, weight: .medium)
        guard let base = NSImage(systemSymbolName: symbol, accessibilityDescription: "voice-relay") else { return nil }
        guard let color = color(for: kind) else {
            // Idle follows the menu bar's own colour (light, dark, tinted).
            let image = base.withSymbolConfiguration(size)
            image?.isTemplate = true
            return image
        }
        let image = base.withSymbolConfiguration(size.applying(.init(paletteColors: [color])))
        image?.isTemplate = false
        return image
    }

    static func color(for kind: IconState.Kind) -> NSColor? {
        switch kind {
        case .idle: return nil
        case .listening: return .systemGreen
        case .working: return .systemBlue
        case .needsOK: return .systemOrange
        case .problem: return .systemRed
        }
    }

    static func description(_ state: IconState) -> String {
        let what: String
        switch state.kind {
        case .idle: what = "idle"
        case .listening: what = "voice line open"
        case .working: what = "Claude Code is working"
        case .needsOK: what = "needs your OK"
        case .problem: what = "needs attention, open the panel"
        }
        let count = state.linkedSessions == 1 ? "1 session" : "\(state.linkedSessions) sessions"
        return "\(what), \(count) linked"
    }
}
