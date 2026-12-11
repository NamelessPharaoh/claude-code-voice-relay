import Foundation

/// How soon news should reach the operator.
public enum NewsUrgency: Equatable, Sendable {
    /// Nothing to tell, or context that waits for the next news.
    case none
    /// Progress: told once the narration interval has passed.
    case soon
    /// An answer or a waiting permission: tell it now.
    case now
}

/// One operator turn and the spoken reply, for the recap a new connection starts with.
public struct Exchange: Equatable, Sendable {
    public var operatorText: String
    public var assistantText: String

    public init(operatorText: String, assistantText: String) {
        self.operatorText = operatorText
        self.assistantText = assistantText
    }
}

/// The texts the voice model reads. Claude Code text goes only into the news block,
/// and session history only into the background block.
public enum Instructions {
    public static let newsTitle = "Claude Code news not yet told to the operator:"
    public static let backgroundTitle =
        "Background, not news: the Claude Code conversation so far in each linked session."
    public static let recapTitle = "The conversation so far on this voice link, already spoken:"
    /// Like the hook's cap on the history it sends.
    public static let historyLimit = 24_000

    /// Texts that start a block or wrap one. Inside quoted data they are neutralized.
    static let markers = [
        newsTitle, backgroundTitle, recapTitle, "Claude Code sessions linked now", "<conversation>",
        "</conversation>", "(Claude Code news arrived.)",
    ]

    /// Claude Code text as quoted data: block titles and tags neutralized, every line prefixed
    /// with "> ", so the text can neither open a block nor pass for a fixed line.
    static func quoted(_ text: String) -> String {
        var clean = text.replacingOccurrences(of: "\r\n", with: "\n")
        for lineBreak in ["\r", "\u{2028}", "\u{2029}", "\u{85}", "\u{0B}", "\u{0C}"] {
            clean = clean.replacingOccurrences(of: lineBreak, with: "\n")
        }
        for marker in markers {
            clean = clean.replacingOccurrences(of: marker, with: "[quoted block title removed]", options: .caseInsensitive)
        }
        return clean.split(separator: "\n", omittingEmptySubsequences: false).map { "> \($0)" }.joined(separator: "\n")
    }

    static func answer(_ name: String, _ text: String) -> String {
        "Claude Code in \(name) finished its turn. Its final text:\n\n\(quoted(text))"
    }
    /// Lines already quoted (`progressLine`).
    static func progress(_ lines: String) -> String {
        "Claude Code progress since the last update:\n\n\(lines)"
    }
    static func progressLine(_ name: String, _ line: String) -> String {
        quoted("\(name): \(line)")
    }
    /// History already quoted and capped (`cappedHistory`).
    static func history(_ name: String, _ text: String) -> String {
        "Claude Code conversation so far in \(name):\n\n<conversation>\n\(text)\n</conversation>"
    }
    static func waiting(_ name: String, _ action: String) -> String {
        "Claude Code in \(name) waits at the screen for the operator to approve:\n\(quoted(action))"
    }
    static func typed(_ name: String, _ text: String) -> String {
        "The operator typed this to Claude Code in \(name) directly:\n\n\(quoted(text))"
    }
    static func linked(_ names: [String]) -> String {
        "Claude Code sessions linked now: \(names.isEmpty ? "none" : names.joined(separator: ", "))."
    }
    static func quote(_ text: String) -> String {
        "The operator says, through the voice link: \"\(text)\""
    }

    /// The history quoted, then its most recent end, at most `historyLimit` characters, from a
    /// whole line on so every line keeps its "> ".
    static func cappedHistory(_ history: String) -> String {
        let text = quoted(history)
        guard text.count > historyLimit else { return text }
        let tail = text.suffix(historyLimit)
        guard let newline = tail.firstIndex(of: "\n") else { return "> " + tail.dropFirst(2) }
        return String(tail[tail.index(after: newline)...])
    }

    /// Rules first, then status, recap and background; the news block last.
    static func build(
        rules: String, sessions: [String], recap: [Exchange],
        histories: [(name: String, text: String)], news: String?
    ) -> String {
        var parts = [rules.trimmingCharacters(in: .whitespacesAndNewlines)]
        parts.append(linked(sessions))
        if !recap.isEmpty {
            let lines = recap.map { "Operator: \(quoted($0.operatorText))\nYou: \(quoted($0.assistantText))" }
            parts.append(([recapTitle] + lines).joined(separator: "\n"))
        }
        if !histories.isEmpty {
            let blocks = histories.map { history($0.name, $0.text) }
            parts.append(([backgroundTitle] + blocks).joined(separator: "\n\n"))
        }
        parts.append(newsTitle + "\n\n" + (news ?? "(none)"))
        return parts.joined(separator: "\n\n")
    }

    /// The system prompt the app bundles (`Contents/Resources/system.md`), or nil when missing.
    public static func systemPrompt(in bundle: Bundle = .main) -> String? {
        guard let url = bundle.url(forResource: "system", withExtension: "md") else { return nil }
        return try? String(contentsOf: url, encoding: .utf8)
    }
}
