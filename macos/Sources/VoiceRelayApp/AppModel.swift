import AVFoundation
import AppKit
import Observation
import OSLog
import VoiceRelayCore

private let log = Logger(subsystem: "dev.voice-relay.app", category: "app")

/// A linked Claude Code session as the panel shows it.
struct SessionCard: Identifiable, Equatable {
    enum State: Equatable { case idle, working, waiting }
    let id: String
    var name: String
    var folder: String
    var state: State
    /// The last progress line, the action waiting for an OK, or the start of the last answer.
    var detail: String
    /// When the session entered `state`.
    var since: Date
}

struct ConversationLine: Identifiable, Equatable {
    enum Speaker { case you, agent }
    let id = UUID()
    let speaker: Speaker
    var text: String
}

/// Something that keeps voice-relay from working, and how to fix it.
struct Problem: Identifiable, Equatable {
    var id: String { message }
    let message: String
    let fix: String
}

/// What the floating pill shows.
enum PillContent: Equatable {
    case talk(phase: LineController.Phase, caption: String)
    case approval(SessionCard)
    case confirmTask(String)
}

/// Settings and API key the Sendable closures read at call time (the line factory, the opener).
final class CurrentConfig: @unchecked Sendable {
    private let lock = NSLock()
    private var storedSettings: AppSettings
    private var storedKey: String?

    init(settings: AppSettings, apiKey: String?) {
        storedSettings = settings
        storedKey = apiKey
    }

    var settings: AppSettings {
        get { lock.withLock { storedSettings } }
        set { lock.withLock { storedSettings = newValue } }
    }

    var apiKey: String? {
        get { lock.withLock { storedKey } }
        set { lock.withLock { storedKey = newValue } }
    }
}

/// Opens terminals with the terminal command currently set.
struct CurrentOpener: SessionOpener {
    let config: CurrentConfig

    func open(folder: URL, resume: Bool) throws {
        try TerminalOpener(terminalCommand: config.settings.terminalCommand).open(folder: folder, resume: resume)
    }
}

/// The line used while no API key is stored: opening it fails with the fix, with no network.
struct MissingKeyLine: Line {
    let events = AsyncStream<ServerEvent> { $0.finish() }
    func open(instructions: String, tools: [ToolSpec], voice: String) async throws {
        throw RealtimeError.server("No ElevenLabs API key: add it in Settings")
    }
    func update(instructions: String) async throws {}
    func appendAudio(_ pcm: Data) async {}
    func commitAudio() async {}
    func respond() async {}
    func nudgeNews() async {}
    func sendToolResult(callId: String, output: String) async {}
    func cancelResponse() async {}
    func close() async {}
}

/// Owns every component and connects them: the talk key, the audio, the line, the brain, the
/// bridge and the UI state. All UI reads come from here.
@MainActor
@Observable
final class AppModel {
    static let keyName = "ELEVENLABS_API_KEY"
    static let conversationLimit = 2 * Brain.recapLimit

    private(set) var settings: AppSettings
    private(set) var icon = IconState(kind: .idle, linkedSessions: 0)
    private(set) var sessions: [SessionCard] = []
    private(set) var conversation: [ConversationLine] = []
    private(set) var line = LineStatus(phase: .closed, caption: "", error: nil)
    private(set) var muted = false
    private(set) var keyMissing: Bool
    private(set) var problems: [Problem] = []
    /// A risky task the voice read back, waiting for a yes or a click.
    private(set) var pendingTask: String?
    /// The result of the last button, when it did not work.
    private(set) var notice: String?
    private(set) var pill: PillContent?
    let port: Int

    /// Set by the app delegate.
    @ObservationIgnored var showPanel: () -> Void = {}
    @ObservationIgnored var showSettings: () -> Void = {}
    @ObservationIgnored var showFirstRun: () -> Void = {}
    @ObservationIgnored var stateChanged: () -> Void = {}

    @ObservationIgnored private let config: CurrentConfig
    @ObservationIgnored private let keys = KeychainStore()
    @ObservationIgnored private let registry = SessionRegistry()
    @ObservationIgnored private let brain: Brain
    @ObservationIgnored private let controller: LineController
    @ObservationIgnored private let engine = AudioEngine()
    @ObservationIgnored private let transcriber = SpeechTranscriber()
    @ObservationIgnored private let actions: AsyncStream<TalkAction>.Continuation
    @ObservationIgnored private var talkKey: TalkKey
    @ObservationIgnored private var keyMonitor: KeyMonitor?
    @ObservationIgnored private var bridge: BridgeServer?
    @ObservationIgnored private var bridgeProblem: Problem?
    @ObservationIgnored private var timer: Timer?
    @ObservationIgnored private var ticks = 0
    @ObservationIgnored private var tickRunning = false
    @ObservationIgnored private var refreshRunning = false
    @ObservationIgnored private var details: [String: (state: SessionCard.State, detail: String, since: Date)] = [:]
    @ObservationIgnored private var agentLine: UUID?
    @ObservationIgnored private var pillDismissed = false

    /// Talk key and transcript events, in the order they happened.
    private enum TalkAction {
        case start, stop
        case transcript(String)
    }

    init() {
        let settings = AppSettings.load(from: AppSettings.defaultURL)
        let apiKey = keys.get(Self.keyName).flatMap { $0.isEmpty ? nil : $0 }
        let config = CurrentConfig(settings: settings, apiKey: apiKey)
        self.settings = settings
        self.config = config
        keyMissing = apiKey == nil
        port = bridgePort()
        talkKey = TalkKey(doubleTapWindow: .milliseconds(350))

        brain = Brain(registry: registry, settings: settings, opener: CurrentOpener(config: config), rules: Self.rules(settings))

        let (actionStream, actions) = AsyncStream<TalkAction>.makeStream()
        let (chunkStream, chunks) = AsyncStream<Data>.makeStream()
        self.actions = actions
        let audio = LineAudio(engine: engine, transcriber: transcriber, chunks: chunks) { text in
            actions.yield(.transcript(text))
        }
        controller = LineController(
            line: {
                guard let key = config.apiKey else { return MissingKeyLine() }
                return RealtimeConnection(transport: URLSessionSocket(), apiKey: key, model: config.settings.model,
                    speed: config.settings.speed)
            },
            brain: brain, settings: settings, audio: audio, chimes: LineChimes(engine: engine))

        let controller = self.controller
        // One consumer each, so key actions and microphone chunks reach the line in order.
        Task { [weak self] in
            for await action in actionStream {
                switch action {
                case .start: await controller.talkStarted()
                case .stop: await controller.talkStopped()
                case .transcript(let text):
                    self?.addLine(.you, text)
                    await controller.operatorTranscript(text)
                }
            }
        }
        Task.detached {
            for await chunk in chunkStream { await controller.audio(chunk) }
        }
    }

    /// The rules file from settings, with `~` expanded; nil when none is set.
    private static func rulesFileURL(_ settings: AppSettings) -> URL? {
        let path = settings.rulesFile.trimmingCharacters(in: .whitespaces)
        guard !path.isEmpty else { return nil }
        return URL(fileURLWithPath: (path as NSString).expandingTildeInPath)
    }

    /// The bundled system prompt, plus the settings rules file when one is set. The file adds
    /// to system.md rather than replacing it, so the bundled safety rules always apply.
    private static func rules(_ settings: AppSettings) -> String {
        var parts: [String] = []
        if let prompt = Instructions.systemPrompt(in: .main) {
            parts.append(prompt)
        } else {
            log.error("system.md is missing from the app bundle; the voice runs without its rules")
        }
        if let url = rulesFileURL(settings) {
            if let text = try? String(contentsOf: url, encoding: .utf8) {
                if !text.isEmpty { parts.append(text) }
            } else {
                log.error("The rules file could not be read; the voice runs with the bundled rules only")
            }
        }
        return parts.joined(separator: "\n\n")
    }

    // MARK: - Start

    func start() {
        startKeyMonitor()
        let timer = Timer(timeInterval: 0.1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
        checkProblems()
        if !problems.isEmpty || keyMissing { showFirstRun() }
        Task { await startBridge() }
    }

    private func startBridge() async {
        let token: String
        do {
            token = try bridgeToken()
        } catch {
            bridgeProblem = Problem(
                message: "The bridge token could not be read or written: \(error.localizedDescription)",
                fix: "Check that ~/.config/voice-relay is writable, then quit and reopen voice-relay.")
            checkProblems()
            return
        }
        let (stream, events) = AsyncStream<BridgeEvent>.makeStream()
        let server = BridgeServer(port: port, token: token, registry: registry, events: events)
        do {
            guard await takePort(port, token: token) else { throw BridgeServer.BridgeError.notStarted }
            try await server.start()
            bridge = server
        } catch {
            bridgeProblem = Problem(
                message: "Claude Code cannot reach voice-relay: port \(port) is taken by another program.",
                fix: "Quit the program on port \(port), or set VOICE_RELAY_PORT, then reopen voice-relay.")
            checkProblems()
            return
        }
        for await event in stream { await handle(event) }
    }

    // MARK: - Bridge events

    private func handle(_ event: BridgeEvent) async {
        switch event {
        case .openPanel:
            showPanel()
            return
        case .openSettings:
            showSettings()
            return
        case .quit:
            NSApplication.shared.terminate(nil)
            return
        case .progress(let id, let line):
            setDetail(id, line)
        case .waiting(let id, let action):
            setDetail(id, action)
        case .answer(let id, let text):
            setDetail(id, text.split(separator: "\n").first.map(String.init) ?? "")
        case .unlinked(let id):
            details[id] = nil
        case .linked, .typed, .context:
            break
        }
        let urgency = await brain.handle(event)
        guard urgency != .none else { return }
        let controller = self.controller
        Task { await controller.news(urgency) }
    }

    private func setDetail(_ id: String, _ text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        var entry = details[id] ?? (state: .idle, detail: "", since: Date())
        entry.detail = trimmed
        details[id] = entry
    }

    // MARK: - Talk key

    private func startKeyMonitor() {
        // A talk key without a modifier would fire on every press in every app; checkProblems says so.
        guard settings.hotkey.isAllowed else {
            keyMonitor = nil
            return
        }
        let monitor = KeyMonitor(
            hotkey: settings.hotkey,
            onPress: { [weak self] in self?.keyPressed() },
            onRelease: { [weak self] in self?.keyReleased() })
        monitor.start()
        keyMonitor = monitor
    }

    private func keyPressed() {
        guard config.apiKey != nil else {
            // No key, no line: show how to add one instead of opening the microphone.
            showFirstRun()
            return
        }
        if talkKey.press(at: .now) == .startTalking { actions.yield(.start) }
    }

    private func keyReleased() {
        if talkKey.release(at: .now) == .stopTalking { actions.yield(.stop) }
    }

    /// Ends talking now, whatever the key state (the pill's close button, a hotkey change).
    func endTalking() {
        guard talkKey.state != .idle else { return }
        talkKey = TalkKey(doubleTapWindow: .milliseconds(350))
        actions.yield(.stop)
    }

    // MARK: - Timer

    private func tick() {
        if talkKey.tick(at: .now) == .stopTalking { actions.yield(.stop) }
        let controller = self.controller
        if !tickRunning {
            // `tick` can await an open for seconds: skip ticks until it returns.
            tickRunning = true
            Task {
                await controller.tick()
                self.tickRunning = false
            }
        }
        if !refreshRunning {
            refreshRunning = true
            Task {
                await self.refresh()
                self.refreshRunning = false
            }
        }
        ticks += 1
        if ticks % 20 == 0 { checkProblems() }
        if ticks % 100 == 0 { Task { await self.pruneSessions() } }
    }

    /// Drops sessions that stopped polling, and tells the brain they are gone.
    private func pruneSessions() async {
        let before = Set(await registry.all().map(\.id))
        guard await registry.prune() else { return }
        let after = Set(await registry.all().map(\.id))
        for id in before.subtracting(after) {
            details[id] = nil
            _ = await brain.handle(.unlinked(id))
        }
    }

    private func refresh() async {
        let status = await controller.status
        let infos = await registry.all()
        let risky = await brain.pendingRisky?.text
        let now = Date()
        var cards: [SessionCard] = []
        for info in infos {
            let state: SessionCard.State = info.waiting ? .waiting : info.running ? .working : .idle
            var entry = details[info.id] ?? (state: state, detail: "", since: now)
            if entry.state != state {
                entry.state = state
                entry.since = now
            }
            details[info.id] = entry
            cards.append(SessionCard(
                id: info.id, name: info.name, folder: info.folder, state: state, detail: entry.detail,
                since: entry.since))
        }
        var nextIcon = summarize(sessions: infos, line: status, keyMissing: keyMissing)
        if !problems.isEmpty {
            nextIcon.kind = .problem
        } else if risky != nil, nextIcon.kind != .problem {
            // Not over a line error, which `summarize` already made a problem.
            nextIcon.kind = .needsOK
        }
        noteCaption(status.caption)
        if line != status { line = status }
        if sessions != cards { sessions = cards }
        if pendingTask != risky { pendingTask = risky }
        let pillChanged = updatePill()
        let iconChanged = icon != nextIcon
        if iconChanged { icon = nextIcon }
        if iconChanged || pillChanged { stateChanged() }
    }

    /// The pill: a waiting permission first, then a task to confirm, then the live line.
    private func updatePill() -> Bool {
        var next: PillContent?
        if let waiting = sessions.first(where: { $0.state == .waiting }) {
            next = .approval(waiting)
        } else if let pendingTask {
            next = .confirmTask(pendingTask)
        } else if line.phase.isLive {
            next = pillDismissed ? nil : .talk(phase: line.phase, caption: line.caption)
        } else {
            pillDismissed = false
        }
        let visibilityChanged = (pill == nil) != (next == nil)
        let kindChanged: Bool
        switch (pill, next) {
        case (.talk, .talk), (nil, nil): kindChanged = false
        case (.approval(let a), .approval(let b)): kindChanged = a.id != b.id || a.detail != b.detail
        case (.confirmTask(let a), .confirmTask(let b)): kindChanged = a != b
        default: kindChanged = true
        }
        if pill != next { pill = next }
        return visibilityChanged || kindChanged
    }

    /// Hides the talk pill until the line closes.
    func dismissPill() {
        pillDismissed = true
        endTalking()
    }

    // MARK: - Conversation

    /// The agent's caption grows while it speaks; a new reply starts a new line.
    private func noteCaption(_ caption: String) {
        guard !caption.isEmpty else {
            agentLine = nil
            return
        }
        if let id = agentLine, let index = conversation.firstIndex(where: { $0.id == id }),
           caption.hasPrefix(conversation[index].text) {
            if conversation[index].text != caption { conversation[index].text = caption }
            return
        }
        agentLine = addLine(.agent, caption)
    }

    @discardableResult
    private func addLine(_ speaker: ConversationLine.Speaker, _ text: String) -> UUID {
        let line = ConversationLine(speaker: speaker, text: text)
        conversation.append(line)
        if conversation.count > Self.conversationLimit {
            conversation.removeFirst(conversation.count - Self.conversationLimit)
        }
        return line.id
    }

    // MARK: - Problems

    func checkProblems() {
        var found: [Problem] = []
        if keyMissing {
            found.append(Problem(
                message: "No ElevenLabs API key.", fix: "Add it in Settings › ElevenLabs API key."))
        }
        if AVCaptureDevice.authorizationStatus(for: .audio) == .denied {
            found.append(Problem(
                message: "voice-relay may not use the microphone.",
                fix: "System Settings › Privacy & Security › Microphone: turn on voice-relay."))
        }
        if !settings.hotkey.isAllowed {
            found.append(Problem(
                message: "The talk key has no modifier, so it is off.",
                fix: "Settings › Talk key: add Shift, Control, Option or Command, or use F13 to F20."))
        } else if !KeyMonitor.canListenGlobally || keyMonitor?.hasGlobalMonitor == false {
            found.append(Problem(
                message: "voice-relay cannot see the talk key in other apps.",
                fix: "System Settings › Privacy & Security › Accessibility: turn on voice-relay, "
                    + "then quit and reopen voice-relay."))
        }
        if let url = Self.rulesFileURL(settings), !FileManager.default.isReadableFile(atPath: url.path) {
            found.append(Problem(
                message: "The rules file cannot be read, so only the bundled rules apply.",
                fix: "Settings › Rules file: choose a readable file, or clear it."))
        }
        if settings.hotkey == .fn && !GlobeKeyCheck.isDoNothing() {
            found.append(Problem(
                message: "The Fn (Globe) key also opens something else.",
                fix: "System Settings › Keyboard › Press 🌐 key to: Do Nothing. Or pick another talk key."))
        }
        if let bridgeProblem { found.append(bridgeProblem) }
        if problems != found { problems = found }
    }

    // MARK: - Panel and settings actions

    func setMuted(_ on: Bool) {
        muted = on
        let controller = self.controller
        Task { await controller.setMuted(on) }
    }

    func stop(_ card: SessionCard) {
        let arguments = (try? JSONSerialization.data(withJSONObject: ["session": card.name]))
            .map { String(decoding: $0, as: UTF8.self) } ?? "{}"
        Task {
            let result = await brain.callTool(name: "abort", arguments: arguments, duringNews: false, operatorWords: "")
            notice = result.hasPrefix("not sent") ? "Stop \(card.name): \(result)" : nil
        }
    }

    func decide(_ card: SessionCard, allow: Bool) {
        Task { await brain.decide(session: card.id, allow: allow) }
    }

    func confirmTask(_ allow: Bool) {
        Task {
            let result = await brain.confirmPending(allow)
            notice = result.hasPrefix("not sent") && allow ? result : nil
        }
    }

    func open(_ card: SessionCard) {
        guard !card.folder.isEmpty else { return }
        do {
            try CurrentOpener(config: config).open(folder: URL(fileURLWithPath: card.folder), resume: false)
            notice = nil
        } catch {
            notice = "Open \(card.name): \(error)"
        }
    }

    /// Saves and applies settings. Model, voice, speed and rules apply from the next line open
    /// or update; narration timing, the projects folder and the talk key at once.
    func save(_ new: AppSettings) {
        guard new != settings else { return }
        let hotkeyChanged = new.hotkey != settings.hotkey
        let rules = new.rulesFile != settings.rulesFile ? Self.rules(new) : nil
        settings = new
        config.settings = new
        do {
            try new.save(to: AppSettings.defaultURL)
        } catch {
            notice = "Settings not saved: \(error.localizedDescription)"
        }
        let controller = self.controller, brain = self.brain
        Task {
            await brain.updateSettings(new)
            if let rules { await brain.updateRules(rules) }
            await controller.updateSettings(new)
        }
        if hotkeyChanged {
            keyMonitor?.stop()
            endTalking()
            startKeyMonitor()
        }
        checkProblems()
    }

    /// Stores the API key in the Keychain (an empty key removes it). Never logged.
    func saveKey(_ key: String) throws {
        let trimmed = key.trimmingCharacters(in: .whitespacesAndNewlines)
        try keys.set(Self.keyName, trimmed.isEmpty ? nil : trimmed)
        config.apiKey = trimmed.isEmpty ? nil : trimmed
        keyMissing = trimmed.isEmpty
        checkProblems()
    }

    var transcriberAvailable: Bool { transcriber.isAvailable }
}
