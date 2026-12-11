import Foundation

/// Ties the operator's transcripts to their talk turns. The transcript comes from on-device speech
/// recognition, not from the socket, so it can arrive before or after the turn's commit, or after
/// the next press. Each committed turn is recorded into the brain once, in order; a transcript
/// counts only for its own turn, and one that comes after its turn was recorded is dropped.
/// Pure state: `LineController` makes the brain calls it returns.
struct TurnLog {
    /// The newest press. Each press is a turn id, committed or not.
    private(set) var latest = 0
    /// The newest committed turn (0: none yet).
    private(set) var committed = 0
    /// The newest turn recorded into the brain.
    private(set) var recorded = 0
    /// The words of `recorded`: what tool calls of the committed turn check, once it is recorded.
    private(set) var words = ""
    /// Transcripts of presses not committed yet.
    private var heard: [Int: String] = [:]
    /// The reply to the committed turn, when it ended before the turn was recorded.
    private var reply: String?

    /// The committed turn's transcript has not been recorded yet.
    var unheard: Bool { committed > recorded }

    /// A new press: its turn id.
    mutating func press() -> Int {
        latest += 1
        return latest
    }

    /// The final transcript of turn `turn`. Returns the exchange to record now, if any.
    mutating func transcript(_ text: String, turn: Int) -> Exchange? {
        guard turn > recorded else { return nil }  // late: its turn was recorded without it
        if turn == committed { return settle(text) }
        if turn > committed { heard[turn] = text }
        return nil
    }

    /// Commits the newest press. Returns the exchanges to record, in order: the previous committed
    /// turn when it was never heard (with no words), then this turn when its transcript came first.
    mutating func commit() -> [Exchange] {
        var records: [Exchange] = []
        if unheard, let missed = settle("") { records.append(missed) }
        committed = latest
        if let text = heard[committed], let now = settle(text) { records.append(now) }
        heard = heard.filter { $0.key > committed }
        return records
    }

    /// The wait for the committed turn's transcript is over: it counts as heard with no words.
    mutating func giveUp() -> Exchange? {
        unheard ? settle("") : nil
    }

    /// The reply chain of the committed turn ended with `text`. True when the turn is recorded and
    /// the brain's last exchange takes the reply now; else it goes into the turn's record.
    mutating func replyEnded(_ text: String) -> Bool {
        guard unheard else { return true }
        reply = text
        return false
    }

    private mutating func settle(_ text: String) -> Exchange? {
        guard unheard else { return nil }
        recorded = committed
        words = text
        defer { reply = nil }
        return Exchange(operatorText: text, assistantText: reply ?? "")
    }
}
