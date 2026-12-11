import SwiftUI
import VoiceRelayCore

/// The menu bar panel: problems, linked sessions, the recent conversation, and the talk key hint.
struct PanelView: View {
    let model: AppModel
    /// The scrolling part's content height: the panel is as tall as its content, up to a cap.
    @State private var contentHeight: CGFloat = 200

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    if !model.problems.isEmpty || model.line.error != nil || model.notice != nil { problems }
                    if let task = model.pendingTask { confirmCard(task) }
                    sessions
                    conversation
                }
                .padding(12)
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { contentHeight = $0 }
            }
            .frame(height: min(contentHeight, 460))
            Divider()
            footer
        }
        .frame(width: 360)
    }

    private var header: some View {
        HStack(spacing: 8) {
            Text("voice-relay").font(.headline)
            Spacer()
            Button {
                model.setMuted(!model.muted)
            } label: {
                Label(model.muted ? "Muted" : "On", systemImage: model.muted ? "mic.slash.fill" : "mic.fill")
            }
            .buttonStyle(.borderless)
            .foregroundStyle(model.muted ? Color.secondary : Color.primary)
            .help(model.muted ? "News is kept and told when you unmute" : "Mute: Claude Code news waits")
            Button {
                model.showSettings()
            } label: {
                Image(systemName: "gearshape")
            }
            .buttonStyle(.borderless)
            .help("Settings")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
    }

    private var problems: some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(model.problems) { problem in
                ProblemRow(message: problem.message, fix: problem.fix)
            }
            if let error = model.line.error {
                ProblemRow(message: error, fix: "Talk again to retry. Check the key and model in Settings if it repeats.")
            }
            if let notice = model.notice {
                Text(notice).font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    private func confirmCard(_ task: String) -> some View {
        Card {
            Label("Waiting for your yes", systemImage: "questionmark.circle.fill")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.orange)
            Text(task).font(.callout).lineLimit(3)
            HStack {
                Spacer()
                Button("Send") { model.confirmTask(true) }.buttonStyle(.borderedProminent)
                Button("Drop") { model.confirmTask(false) }
            }
            .controlSize(.small)
        }
    }

    private var sessions: some View {
        VStack(alignment: .leading, spacing: 6) {
            SectionTitle("Sessions")
            if model.sessions.isEmpty {
                Text("No linked sessions. Run /voice-relay in Claude Code.")
                    .font(.callout).foregroundStyle(.secondary)
            }
            ForEach(model.sessions) { card in
                SessionCardView(card: card, model: model)
            }
        }
    }

    private var conversation: some View {
        VStack(alignment: .leading, spacing: 6) {
            SectionTitle("Conversation")
            if model.conversation.isEmpty {
                Text("Nothing said yet.").font(.callout).foregroundStyle(.secondary)
            }
            ForEach(model.conversation) { line in
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text(line.speaker == .you ? "You" : "Agent")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(line.speaker == .you ? Color.accentColor : Color.secondary)
                        .frame(width: 40, alignment: .leading)
                    Text(line.text).font(.callout).textSelection(.enabled)
                }
            }
        }
    }

    private var footer: some View {
        HStack {
            Text("Hold \(model.settings.hotkey.displayName) to talk · double-tap to keep on")
                .font(.caption)
                .foregroundStyle(.secondary)
            Spacer()
            Button("Quit") { NSApplication.shared.terminate(nil) }
                .buttonStyle(.borderless)
                .font(.caption)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
    }
}

private struct SessionCardView: View {
    let card: SessionCard
    let model: AppModel

    var body: some View {
        Card {
            HStack(spacing: 6) {
                Image(systemName: symbol).foregroundStyle(color).font(.caption)
                Text(card.name).font(.callout.weight(.semibold)).lineLimit(1)
                Spacer()
                TimelineView(.periodic(from: .now, by: 1)) { context in
                    Text("\(stateText) · \(elapsed(since: card.since, now: context.date))")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
            }
            if !card.detail.isEmpty {
                Text(card.detail).font(.caption).foregroundStyle(.secondary).lineLimit(2)
            }
            HStack {
                Spacer()
                if card.state == .waiting {
                    Button("Approve") { model.decide(card, allow: true) }.buttonStyle(.borderedProminent)
                    Button("Deny") { model.decide(card, allow: false) }
                } else {
                    Button("Stop") { model.stop(card) }.disabled(card.state != .working)
                    Button("Open ↗") { model.open(card) }
                        .disabled(card.folder.isEmpty)
                        .help("Opens a new terminal with Claude Code in \(card.folder)")
                }
            }
            .controlSize(.small)
        }
    }

    private var symbol: String {
        switch card.state {
        case .idle: return "circle"
        case .working: return "circle.fill"
        case .waiting, .atScreen: return "exclamationmark.circle.fill"
        }
    }

    private var color: Color {
        switch card.state {
        case .idle: return .secondary
        case .working: return .blue
        case .waiting, .atScreen: return .orange
        }
    }

    private var stateText: String {
        switch card.state {
        case .idle: return "idle"
        case .working: return "working"
        case .waiting: return "needs your OK"
        case .atScreen: return "approve on screen"
        }
    }
}

struct ProblemRow: View {
    let message: String
    let fix: String

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.red).font(.caption)
            VStack(alignment: .leading, spacing: 2) {
                Text(message).font(.callout.weight(.medium))
                Text(fix).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
            }
        }
    }
}

private struct SectionTitle: View {
    let title: String
    init(_ title: String) { self.title = title }

    var body: some View {
        Text(title.uppercased()).font(.caption2.weight(.semibold)).foregroundStyle(.tertiary)
    }
}

private struct Card<Content: View>: View {
    @ViewBuilder let content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 4) { content }
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(.quaternary.opacity(0.6), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
    }
}

/// "14s", "2m 14s", "1h 05m".
func elapsed(since start: Date, now: Date) -> String {
    let seconds = max(0, Int(now.timeIntervalSince(start)))
    if seconds < 60 { return "\(seconds)s" }
    if seconds < 3600 { return "\(seconds / 60)m \(String(format: "%02d", seconds % 60))s" }
    return "\(seconds / 3600)h \(String(format: "%02d", seconds % 3600 / 60))m"
}
