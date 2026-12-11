import Foundation

/// The voice side of the link, ported from `bridge.py`: the tools the voice model calls, the
/// Claude Code news it hears, and the safety gates, kept in code rather than left to the prompt.
///
/// News lifecycle: `handle(_:)` keeps news from the bridge and says how urgent it is. `takeNews()`
/// moves what is due into the news block that `instructions()` renders, and returns the block; call
/// it only when the news trigger follows. The block keeps that news, and adds later takes to it,
/// until `newsTold()` (call it once the news response ended). News not yet due or not yet taken
/// stays kept, also while the line is closed or muted.
///
/// Turns: call `record(_:)` once per operator turn, with the final transcript. A risky task waits
/// for a yes in a later turn than the one that asked for it, and a later "no" turn drops it.
public actor Brain {
    /// The hook's final text for a turn the operator stopped.
    public static let stoppedAnswer = "(The operator stopped this turn before it finished.)"
    public static let recapLimit = 12
    static let confirmFirst = "confirm first: read the task back and ask for a yes"
    static let newsRefusal = "not run: tools are off while reporting news"
    static let approveOnScreen = "not sent: speech recognition is off, so a spoken yes cannot be checked. "
        + "Tell the operator to approve on screen."

    public static let tools: [ToolSpec] = BrainTools.all

    private enum Kind { case answer, waiting, typed }
    private struct Item {
        let id: String
        let kind: Kind
        let text: String
    }

    private let registry: SessionRegistry
    /// The hook's id of each session's waiting permission prompt; a decision names it.
    private var prompts: [String: String] = [:]
    private var settings: AppSettings
    private let opener: any SessionOpener
    private var rules: String
    private let clock: any Clock

    /// A risky task read back to the operator, waiting for their yes or a click.
    public private(set) var pendingRisky: PendingTask?
    /// The last `recapLimit` exchanges, oldest first.
    public private(set) var recap: [Exchange] = []

    private var items: [Item] = []
    private var progress: [(id: String, line: String)] = []
    private var lastNarrated: ContinuousClock.Instant?
    private var news: String?
    private var histories: [String: String] = [:]
    private var names: [String: String] = [:]
    private var turn = 0
    /// On-device speech recognition works: the operator's words reach `callTool`. Without it a
    /// spoken yes cannot be checked, so risky tasks and approvals wait for a click.
    public private(set) var hearing = true
    private var stopping: Set<String> = []
    private var restarting: Set<String> = []

    public init(
        registry: SessionRegistry, settings: AppSettings, opener: any SessionOpener, rules: String,
        clock: any Clock = SystemClock()
    ) {
        self.registry = registry
        self.settings = settings
        self.opener = opener
        self.rules = rules
        self.clock = clock
    }

    // MARK: - Instructions and news

    /// New settings apply from the next narration check or folder lookup.
    public func updateSettings(_ settings: AppSettings) {
        self.settings = settings
    }

    public func setHearing(_ on: Bool) {
        hearing = on
    }

    /// New rules apply from the next `instructions()` call (next line open or update).
    public func updateRules(_ rules: String) {
        self.rules = rules
    }

    /// The session instructions: rules, linked sessions, recap, background history, then the news block.
    public func instructions() async -> String {
        let sessions = await registry.all()
        let backgrounds = sessions.compactMap { info in
            histories[info.id].map { (name: info.name, text: $0) }
        }
        return Instructions.build(
            rules: rules, sessions: sessions.map(\.name), recap: recap, histories: backgrounds, news: news)
    }

    /// Keeps the event's news and says how soon to tell it.
    public func handle(_ event: BridgeEvent) async -> NewsUrgency {
        switch event {
        case .linked(let info):
            names[info.id] = info.name
            await registry.wantHistory(id: info.id)
            return .none
        case .unlinked(let id):
            drop(id, kinds: [.waiting])
            prompts[id] = nil
            histories[id] = nil
            stopping.remove(id)
            restarting.remove(id)
            if pendingRisky?.target == .session(id) { pendingRisky = nil }
            return .none
        case .progress(let id, let line):
            progress.append((id, Instructions.progressLine(await name(of: id), line)))
            return .soon
        case .answer(let id, let text):
            let stopped = stopping.contains(id) && text == Self.stoppedAnswer
            let restart = restarting.contains(id)
            stopping.remove(id)
            restarting.remove(id)
            drop(id, kinds: [.waiting])
            if stopped {
                // The operator asked for the stop and heard it confirmed; a new task may wait to run.
                if restart { await registry.setRunning(id: id, true) }
                return .none
            }
            items.append(Item(id: id, kind: .answer, text: Instructions.answer(await name(of: id), text)))
            return .now
        case .waiting(let id, let action, let prompt):
            prompts[id] = prompt
            drop(id, kinds: [])
            items.append(Item(id: id, kind: .waiting, text: Instructions.waiting(await name(of: id), action)))
            return .now
        case .cleared(let id, let prompt):
            if prompts[id] == prompt {
                prompts[id] = nil
                drop(id, kinds: [.waiting])
            }
            return .none
        case .typed(let id, let text):
            items.append(Item(id: id, kind: .typed, text: Instructions.typed(await name(of: id), text)))
            return .none
        case .context(let id, let history):
            histories[id] = Instructions.cappedHistory(history)
            return .none
        case .openPanel, .openSettings, .quit:
            return .none
        }
    }

    /// Moves the news that is due into the news block and returns the whole block, or nil when no
    /// news is due. Answers, waiting and typed text are always due; progress once `narrationSeconds`
    /// passed since the last narration (the first batch at once).
    public func takeNews() -> String? {
        var parts = items.map(\.text)
        items.removeAll()
        if let due = narrationDue, clock.now >= due {
            parts.append(Instructions.progress(progress.map(\.line).joined(separator: "\n")))
            progress.removeAll()
            lastNarrated = clock.now
        }
        guard !parts.isEmpty else { return nil }
        news = ((news.map { [$0] } ?? []) + parts).joined(separator: "\n\n")
        return news
    }

    /// Empties the news block: the operator heard it.
    public func newsTold() {
        news = nil
    }

    /// When the kept progress is due, or nil when none is kept.
    public var narrationDue: ContinuousClock.Instant? {
        guard !progress.isEmpty else { return nil }
        guard let lastNarrated else { return clock.now }
        return lastNarrated.advanced(by: .seconds(settings.narrationSeconds))
    }

    /// Ends an operator turn: adds it to the recap (keeps the last `recapLimit`). A risky task lives
    /// only for the one turn after its read-back: a later turn that did not release it drops it.
    public func record(_ exchange: Exchange) {
        if let pending = pendingRisky, pending.turn < turn { pendingRisky = nil }
        turn += 1
        recap.append(exchange)
        if recap.count > Self.recapLimit { recap.removeFirst(recap.count - Self.recapLimit) }
    }

    /// The voice's reply to the last recorded turn, for the recap.
    public func noteReply(_ text: String) {
        guard !recap.isEmpty else { return }
        recap[recap.count - 1].assistantText = text
    }

    // MARK: - Tools

    /// Runs a tool the voice model called and returns the result it reads. `operatorWords` is the
    /// operator's transcript of the turn the call answers; risky tasks and approvals check it.
    public func callTool(name: String, arguments: String, duringNews: Bool, operatorWords: String) async -> String {
        if duringNews { return Self.newsRefusal }
        let trimmed = arguments.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let args = trimmed.isEmpty ? [:]
            : (try? JSONSerialization.jsonObject(with: Data(trimmed.utf8))) as? [String: Any]
        else { return "not run: the arguments are not a JSON object" }
        switch name {
        case "send_task": return await sendTask(args, words: operatorWords)
        case "abort": return await abort(args)
        case "open_session": return await openSession(args)
        case "approve": return await approve(args, words: operatorWords)
        default: return "not run: no tool is named \(name)"
        }
    }

    /// The operator's click on a pending risky task: send it, or drop it.
    public func confirmPending(_ allow: Bool) async -> String {
        guard let pending = pendingRisky else { return "not sent: no task waits for a yes" }
        pendingRisky = nil
        return allow ? await deliver(pending) : "not sent: the operator said no"
    }

    /// Answers a session's permission prompt (a voice approval or a click).
    /// The decision names the prompt (`allow:<id>`), so it answers that prompt and no later one.
    /// A prompt that went to the screen is no longer waiting, and gets nothing; nor does a prompt
    /// with no id, which the hook would not match. True when the decision was sent.
    @discardableResult
    public func decide(session id: String, allow: Bool) async -> Bool {
        guard await registry.all().first(where: { $0.id == id })?.waiting == true,
              let prompt = prompts[id], !prompt.isEmpty
        else { return false }
        prompts[id] = nil
        let verdict = allow ? "allow" : "deny"
        await registry.send(id: id, Command(kind: .decision, text: "\(verdict):\(prompt)"))
        await registry.setWaiting(id: id, false)
        drop(id, kinds: [.waiting])
        return true
    }

    private func sendTask(_ args: [String: Any], words: String) async -> String {
        let text = string(args, "text")
        let spoken = string(args, "session")
        guard !text.isEmpty else { return "not sent: the task has no text" }
        // Taken before any await, so a second call in the same response cannot also pass.
        let pending = pendingRisky
        pendingRisky = nil
        if let pending, pending.isSame(text), await aims(spoken, at: pending) {
            guard hearing else {
                if pendingRisky == nil { pendingRisky = pending }
                return Self.approveOnScreen
            }
            if saidNo(words) { return "not sent: the operator said no" }
            guard saidYes(words), turn == pending.turn + 1 else {
                if pendingRisky == nil { pendingRisky = pending }
                return Self.confirmFirst
            }
            return await deliver(pending)
        }
        // No pending task, or a different one: a stale read-back is dropped, the new task judged fresh.
        let id: String
        switch await registry.find(spoken) {
        case .success(let found): id = found
        case .failure(let error): return "not sent: \(error)"
        }
        if isRisky(text) {
            pendingRisky = PendingTask(text: text, target: .session(id), turn: turn)
            return confirmFirst
        }
        return await send(text, to: id)
    }

    private func abort(_ args: [String: Any]) async -> String {
        let id: String
        switch await registry.find(string(args, "session")) {
        case .success(let found): id = found
        case .failure(let error): return "not sent: \(error)"
        }
        stopping.insert(id)
        await registry.send(id: id, Command(kind: .abort))
        let sent = "abort sent to \(await name(of: id))"
        let then = string(args, "then")
        if then.isEmpty { return sent }
        if isRisky(then) {
            pendingRisky = PendingTask(text: then, target: .session(id), turn: turn)
            return "\(sent). The new instructions are not sent: \(confirmFirst)"
        }
        restarting.insert(id)
        await registry.send(id: id, Command(kind: .task, text: Instructions.quote(then)))
        await registry.setRunning(id: id, true)
        return "\(sent), and the new instructions after it"
    }

    private func openSession(_ args: [String: Any]) async -> String {
        let task = string(args, "task")
        let resume = args["resume"] as? Bool == true
        let folder: URL
        switch chooseFolder(string(args, "folder"), roots: await roots()) {
        case .found(let found): folder = found
        case .reason(let reason): return "not opened: \(reason)"
        }
        do {
            try opener.open(folder: folder, resume: resume)
        } catch {
            return "not opened: \(error)"
        }
        let what = resume ? "Claude Code and its last conversation" : "Claude Code"
        var result = "opened a new terminal with \(what) in \(folder.lastPathComponent). "
            + "It links in a few seconds as \(folder.lastPathComponent)."
        if !claudeTrusts(folder) {
            result += " Claude Code never ran in this folder: it asks at the screen to trust the folder first."
        }
        if task.isEmpty { return result }
        if isRisky(task) {
            pendingRisky = PendingTask(text: task, target: .folder(folder.path), turn: turn)
            return "\(result) The task is not sent: \(confirmFirst)"
        }
        await registry.hold(folder: folder.path, text: Instructions.quote(task))
        return result + " The task goes to it once it links."
    }

    private func approve(_ args: [String: Any], words: String) async -> String {
        let allow = args["allow"] as? Bool == true
        let spoken = string(args, "session")
        let sessions = await registry.all()
        let waiting = sessions.filter(\.waiting)
        var target: SessionInfo?
        if !spoken.isEmpty {
            if case .success(let id) = await registry.find(spoken) {
                target = waiting.first { $0.id == id }
            }
        } else if waiting.count == 1 {
            target = waiting[0]
        } else if waiting.count > 1 {
            let names = waiting.map(\.name).joined(separator: ", ")
            return "not sent: \(waiting.count) sessions wait for approval: \(names). Ask the operator which one."
        }
        // A permission prompt that waits comes first; else the approval is for the task read back.
        if let target {
            guard hearing else { return Self.approveOnScreen }
            if allow && (saidNo(words) || !saidYes(words)) {
                return "not sent: to allow, the operator must say yes in their own words"
            }
            guard await decide(session: target.id, allow: allow) else {
                return "not sent: this prompt cannot be answered by voice. Tell the operator to answer it on screen."
            }
            return "\(allow ? "approved" : "denied") in \(target.name)"
        }
        guard let pending = pendingRisky else {
            return "not sent: no permission prompt waits and no task waits for a yes"
        }
        guard hearing else { return Self.approveOnScreen }
        pendingRisky = nil
        if !allow || saidNo(words) { return "not sent: the operator said no" }
        guard saidYes(words), turn == pending.turn + 1, await aims(spoken, at: pending) else {
            if pendingRisky == nil { pendingRisky = pending }
            return Self.confirmFirst
        }
        return await deliver(pending)
    }

    // MARK: - Private

    /// What a risky task returns: ask for a spoken yes, or for a click when no yes can be heard.
    private var confirmFirst: String {
        hearing ? Self.confirmFirst : Self.approveOnScreen
    }

    /// Sends a confirmed task where it was aimed.
    private func deliver(_ pending: PendingTask) async -> String {
        switch pending.target {
        case .session(let id):
            return await send(pending.text, to: id)
        case .folder(let path):
            if let session = await registry.all().first(where: { $0.folder == path }) {
                return await send(pending.text, to: session.id)
            }
            await registry.hold(folder: path, text: Instructions.quote(pending.text))
            return "the task goes to the new session in \(URL(fileURLWithPath: path).lastPathComponent) once it links"
        }
    }

    private func send(_ text: String, to id: String) async -> String {
        guard let info = await registry.all().first(where: { $0.id == id }) else {
            return "not sent: that session is no longer linked"
        }
        await registry.send(id: id, Command(kind: .task, text: Instructions.quote(text)))
        await registry.setRunning(id: id, true)
        let after = info.running ? ", Claude Code starts it after the current turn" : ""
        return "sent to \(info.name)\(after)"
    }

    /// True when a confirming call names the pending task's session, or none.
    private func aims(_ spoken: String, at pending: PendingTask) async -> Bool {
        guard case .session(let id) = pending.target, !spoken.isEmpty else { return true }
        return await registry.find(spoken) == .success(id)
    }

    /// The projects folder, and the folders above the linked sessions' folders.
    private func roots() async -> [URL] {
        var roots: [URL] = []
        let projects = settings.projectsFolder.trimmingCharacters(in: .whitespaces)
        if !projects.isEmpty {
            roots.append(URL(fileURLWithPath: (projects as NSString).expandingTildeInPath))
        }
        for session in await registry.all() where !session.folder.isEmpty {
            roots.append(URL(fileURLWithPath: session.folder).deletingLastPathComponent())
        }
        return roots
    }

    /// Drops the session's kept progress, and its untold news of the given kinds.
    private func drop(_ id: String, kinds: Set<Kind>) {
        progress.removeAll { $0.id == id }
        items.removeAll { $0.id == id && kinds.contains($0.kind) }
    }

    private func name(of id: String) async -> String {
        await registry.all().first { $0.id == id }?.name ?? names[id] ?? id
    }

    private func string(_ args: [String: Any], _ key: String) -> String {
        (args[key] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

/// The tools the voice model may call, as `bridge.py` declares them, plus `approve`.
enum BrainTools {
    private static let session: [String: any Sendable] = [
        "type": "string",
        "description": "The name of the Claude Code session. Leave empty when one session is linked.",
    ]

    static let sendTask = ToolSpec(
        name: "send_task",
        description: "Sends what the operator said to one Claude Code session, as a quote. "
            + "Pass their words as said. Fix only speech recognition errors and drop filler "
            + "sounds such as uh and um. The answer arrives later as Claude Code news. "
            + "A task that is hard to undo returns \"confirm first\": read it back, and after the "
            + "operator's yes call send_task again with the same text.",
        parameters: [
            "type": "object",
            "properties": [
                "text": ["type": "string", "description": "The operator's words."] as [String: any Sendable],
                "session": session,
            ] as [String: any Sendable],
            "required": ["text"],
        ]
    )

    static let abort = ToolSpec(
        name: "abort",
        description: "Stops the Claude Code turn that runs now in one session.",
        parameters: [
            "type": "object",
            "properties": [
                "session": session,
                "then": [
                    "type": "string",
                    "description": "What the operator wants instead, in their words, when they gave it. "
                        + "It goes to the session right after the stop.",
                ] as [String: any Sendable],
            ] as [String: any Sendable],
            "required": [String](),
        ]
    )

    static let openSession = ToolSpec(
        name: "open_session",
        description: "Opens a new terminal window with Claude Code in a project folder, and links it to the "
            + "voice link. A task given here goes to it once it links.",
        parameters: [
            "type": "object",
            "properties": [
                "folder": ["type": "string", "description": "The project folder name the operator said."]
                    as [String: any Sendable],
                "task": [
                    "type": "string",
                    "description": "Work the operator asked the new session to do, in their words. Not "
                        + "the description of which session to open.",
                ] as [String: any Sendable],
                "resume": [
                    "type": "boolean",
                    "description": "True to continue the last conversation in the folder, when the "
                        + "operator asks for an earlier session; false for a new conversation.",
                ] as [String: any Sendable],
            ] as [String: any Sendable],
            "required": ["folder"],
        ]
    )

    static let approve = ToolSpec(
        name: "approve",
        description: "Answers the permission prompt a Claude Code session waits at, with the operator's "
            + "decision. Allow only when the operator said yes in their own words in this turn; deny when "
            + "they said no. When no prompt waits, it answers the task you read back for a yes.",
        parameters: [
            "type": "object",
            "properties": [
                "session": session,
                "allow": ["type": "boolean", "description": "True to allow, false to deny."]
                    as [String: any Sendable],
            ] as [String: any Sendable],
            "required": ["allow"],
        ]
    )

    static let all = [sendTask, abort, openSession, approve]
}
