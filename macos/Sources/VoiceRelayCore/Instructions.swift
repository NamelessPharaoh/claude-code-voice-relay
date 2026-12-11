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

    static func answer(_ name: String, _ text: String) -> String {
        "Claude Code in \(name) finished its turn. Its final text:\n\n\(text)"
    }
    static func progress(_ lines: String) -> String {
        "Claude Code progress since the last update:\n\n\(lines)"
    }
    static func history(_ name: String, _ text: String) -> String {
        "Claude Code conversation so far in \(name):\n\n<conversation>\n\(text)\n</conversation>"
    }
    static func waiting(_ name: String, _ action: String) -> String {
        "Claude Code in \(name) waits at the screen for the operator to approve: \(action)"
    }
    static func typed(_ name: String, _ text: String) -> String {
        "The operator typed this to Claude Code in \(name) directly:\n\n\(text)"
    }
    static func linked(_ names: [String]) -> String {
        "Claude Code sessions linked now: \(names.isEmpty ? "none" : names.joined(separator: ", "))."
    }
    static func quote(_ text: String) -> String {
        "The operator says, through the voice link: \"\(text)\""
    }

    /// The most recent end of the history, at most `historyLimit` characters.
    static func capped(_ history: String) -> String {
        history.count > historyLimit ? String(history.suffix(historyLimit)) : history
    }

    /// Rules first, then status, recap and background; the news block last.
    static func build(
        rules: String, sessions: [String], recap: [Exchange],
        histories: [(name: String, text: String)], news: String?
    ) -> String {
        var parts = [rules.trimmingCharacters(in: .whitespacesAndNewlines)]
        parts.append(linked(sessions))
        if !recap.isEmpty {
            let lines = recap.map { "Operator: \($0.operatorText)\nYou: \($0.assistantText)" }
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
