import AppKit
import SwiftUI
import VoiceRelayCore

/// The floating pill at the top centre of the screen: shown while the line is live and while a
/// permission or a read-back task waits. A non-activating panel, so it never takes focus from the
/// terminal; its buttons still work.
@MainActor
final class PillWindow {
    private let model: AppModel
    private let panel: NSPanel
    private let hosting: NSHostingView<PillView>

    init(model: AppModel) {
        self.model = model
        hosting = NSHostingView(rootView: PillView(model: model))
        panel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 440, height: 44),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered, defer: true)
        panel.isFloatingPanel = true
        panel.level = .statusBar
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        panel.hidesOnDeactivate = false
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.isMovableByWindowBackground = false
        panel.contentView = hosting
    }

    /// Shows, resizes or hides the pill to match `model.pill`.
    func update() {
        guard model.pill != nil else {
            panel.orderOut(nil)
            return
        }
        hosting.layoutSubtreeIfNeeded()
        let size = hosting.fittingSize
        guard let screen = NSScreen.main else { return }
        let visible = screen.visibleFrame
        let origin = NSPoint(x: visible.midX - size.width / 2, y: visible.maxY - size.height - 8)
        panel.setFrame(NSRect(origin: origin, size: size), display: true)
        panel.orderFrontRegardless()
    }
}

struct PillView: View {
    let model: AppModel

    var body: some View {
        Group {
            switch model.pill {
            case .talk(let phase, let caption): talk(phase: phase, caption: caption)
            case .approval(let card): approval(card)
            case .confirmTask(let task): confirm(task)
            case nil: EmptyView()
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .frame(width: 440, alignment: .leading)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).strokeBorder(.separator, lineWidth: 0.5))
        .padding(4)
    }

    private func talk(phase: LineController.Phase, caption: String) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "waveform")
                .foregroundStyle(.green)
                .symbolEffect(.variableColor.iterative, isActive: phase.isLive)
            Text(talkText(phase: phase, caption: caption))
                .font(.callout)
                .lineLimit(1)
                .truncationMode(.head)
                .frame(maxWidth: .infinity, alignment: .leading)
            Button {
                model.dismissPill()
            } label: {
                Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
            .help("Stop talking and hide")
        }
    }

    private func talkText(phase: LineController.Phase, caption: String) -> String {
        switch phase {
        case .opening: return "Connecting…"
        case .open(talking: true): return "Listening…"
        default: return caption.isEmpty ? "…" : "\u{201C}\(caption)\u{201D}"
        }
    }

    private func approval(_ card: SessionCard) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("! \(card.name) wants to run: \(card.detail)")
                .font(.callout.weight(.medium))
                .lineLimit(2)
            HStack {
                Text("Say \u{201C}yes\u{201D} or \u{201C}no\u{201D}").font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button("Approve") { model.decide(card, allow: true) }.buttonStyle(.borderedProminent)
                Button("Deny") { model.decide(card, allow: false) }
            }
            .controlSize(.small)
        }
    }

    private func confirm(_ task: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("Send this task? \(task)").font(.callout.weight(.medium)).lineLimit(2)
            HStack {
                Text("Say \u{201C}yes\u{201D} or \u{201C}no\u{201D}").font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button("Send") { model.confirmTask(true) }.buttonStyle(.borderedProminent)
                Button("Drop") { model.confirmTask(false) }
            }
            .controlSize(.small)
        }
    }
}
