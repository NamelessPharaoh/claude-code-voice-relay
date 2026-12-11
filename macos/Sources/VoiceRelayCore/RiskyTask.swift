import Foundation

/// Words that make a task hard to undo. A task with any of them waits for the operator's spoken yes.
/// Matched as whole words, so "rm -rf", "git push --force", "drop table" and "reset --hard" all hit,
/// and "format the form" does not.
let riskyWords: Set<String> = [
    "commit", "commits", "committed", "committing",
    "push", "pushes", "pushed", "pushing",
    "merge", "merges", "merged", "merging",
    "delete", "deletes", "deleted", "deleting",
    "remove", "removes", "removed", "removing", "rm",
    "reset", "resets", "resetting",
    "force", "forced", "forcing",
    "deploy", "deploys", "deployed", "deploying",
    "drop", "drops", "dropped", "dropping",
    "publish", "publishes", "published", "publishing",
    "sudo",
]

private let yesWords: Set<String> = ["yes", "yeah", "yep", "approve"]
private let yesPhrases: [[String]] = [["go", "ahead"], ["do", "it"]]
/// Negation and deferral. Any of them in a turn means no, even beside a yes: fail closed.
private let noWords: Set<String> = [
    "no", "nope", "not", "don't", "dont", "didn't", "didnt", "never", "later", "wait", "stop", "cancel", "hold",
]

/// Lowercased words; an apostrophe stays inside a word, so "don't" is one word.
func spokenWords(_ text: String) -> [String] {
    text.lowercased()
        .replacingOccurrences(of: "\u{2019}", with: "'")
        .split { !($0.isLetter || $0.isNumber || $0 == "'") }
        .map { String($0).trimmingCharacters(in: CharacterSet(charactersIn: "'")) }
        .filter { !$0.isEmpty }
}

/// True when the task holds a word that makes it hard to undo.
public func isRisky(_ text: String) -> Bool {
    spokenWords(text).contains(where: riskyWords.contains)
}

/// True when the operator's words say yes: yes, yeah, yep, approve, go ahead, do it.
public func saidYes(_ words: String) -> Bool {
    let tokens = spokenWords(words)
    if tokens.contains(where: yesWords.contains) { return true }
    return yesPhrases.contains { phrase in
        tokens.indices.dropLast(phrase.count - 1).contains { Array(tokens[$0..<$0 + phrase.count]) == phrase }
    }
}

/// True when the operator's words hold a negation or deferral (no, not, never, later, wait, stop,
/// cancel, hold, any "n't"). Checked before a yes, and wins over it.
public func saidNo(_ words: String) -> Bool {
    spokenWords(words).contains { noWords.contains($0) || $0.hasSuffix("n't") }
}

/// A risky task read back to the operator, waiting for their yes.
public struct PendingTask: Equatable, Sendable {
    public enum Target: Equatable, Sendable {
        /// A linked session, by id.
        case session(String)
        /// A folder just opened; the task goes to the session that links from it.
        case folder(String)
    }

    public var text: String
    public var target: Target
    /// The operator turn that asked for it (see `Brain.record`). The yes must come in a later turn.
    var turn: Int

    /// True when `text` is this task, said again: case, spaces and punctuation do not count.
    func isSame(_ other: String) -> Bool {
        spokenWords(text) == spokenWords(other)
    }
}
