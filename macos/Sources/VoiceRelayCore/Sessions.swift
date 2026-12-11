import Foundation

/// What the bridge hands a linked Claude Code session. The JSON is what the hook expects.
public struct Command: Codable, Equatable, Sendable {
    public enum Kind: String, Codable, Sendable {
        case task, abort, context, decision
    }

    public var kind: Kind
    public var text: String

    public init(kind: Kind, text: String = "") {
        self.kind = kind
        self.text = text
    }
}

public struct SessionInfo: Equatable, Sendable {
    public var id: String
    public var name: String
    public var folder: String
    public var running: Bool
    public var waiting: Bool
    /// A permission prompt fell through to the screen and no news came since: Claude Code is
    /// stopped there, and only a click at the screen goes on. Not voice-decidable, unlike `waiting`.
    public var atScreen: Bool

    public init(
        id: String, name: String, folder: String, running: Bool = false, waiting: Bool = false,
        atScreen: Bool = false
    ) {
        self.id = id
        self.name = name
        self.folder = folder
        self.running = running
        self.waiting = waiting
        self.atScreen = atScreen
    }
}

/// Why no session was found. `description` is the text the voice agent is told.
public enum FindError: Error, Equatable, CustomStringConvertible, Sendable {
    case none
    case ambiguous([String])
    case unknown(name: String, linked: [String])

    public var description: String {
        switch self {
        case .none:
            return "no Claude Code session polls the bridge. Tell the operator to run /voice-relay."
        case .ambiguous(let names):
            return "\(names.count) sessions are linked: \(names.joined(separator: ", ")). Ask the operator which one."
        case .unknown(let name, let linked):
            return "no linked session is named \(name). The linked sessions: \(linked.joined(separator: ", "))."
        }
    }
}

/// Matches a spoken name to a folder name: case, spaces and punctuation do not count.
func sessionKey(_ name: String) -> String {
    name.lowercased().unicodeScalars
        .filter { CharacterSet.alphanumerics.contains($0) }
        .map(String.init)
        .joined()
}

/// The linked Claude Code sessions, by session id: one command queue each.
/// A task held for a folder goes to the next session linked from it.
public actor SessionRegistry {
    public static let liveWindow: Duration = .seconds(5)
    /// Longer than a long-poll, so only a gone session goes stale.
    public static let staleAfter: Duration = .seconds(90)
    /// Time for a new terminal to open and its session to link.
    public static let holdFor: Duration = .seconds(300)

    private struct Waiter {
        let token: UUID
        let continuation: CheckedContinuation<Command?, Never>
        let timer: Task<Void, Never>
    }

    private final class Entry {
        var info: SessionInfo
        var queue: [Command] = []
        var waiters: [Waiter] = []
        var polls = 0
        var polled: ContinuousClock.Instant
        var historyWanted = false

        init(info: SessionInfo, polled: ContinuousClock.Instant) {
            self.info = info
            self.polled = polled
        }

        func isLive(at now: ContinuousClock.Instant) -> Bool {
            polls > 0 || now - polled < SessionRegistry.liveWindow
        }

        func isStale(at now: ContinuousClock.Instant) -> Bool {
            polls == 0 && now - polled > SessionRegistry.staleAfter
        }
    }

    private let clock: any Clock
    private var entries: [String: Entry] = [:]
    private var order: [String] = []
    private var held: [String: (text: String, at: ContinuousClock.Instant)] = [:]

    public init(clock: any Clock = SystemClock()) {
        self.clock = clock
    }

    public func link(id: String, name: String, folder: String) -> (session: SessionInfo, isNew: Bool) {
        if let entry = entries[id] {
            entry.polled = clock.now
            return (entry.info, false)
        }
        let cleaned = String(name.split(whereSeparator: \.isWhitespace).joined(separator: " ").prefix(40))
        let info = SessionInfo(
            id: id,
            name: uniqueName(cleaned.isEmpty ? "session" : cleaned),
            folder: folder.isEmpty ? "" : Self.resolve(folder)
        )
        entries[id] = Entry(info: info, polled: clock.now)
        order.append(id)
        return (info, true)
    }

    @discardableResult
    public func unlink(id: String) -> Bool {
        guard let entry = entries[id] else { return false }
        remove(id, entry)
        return true
    }

    /// Keeps `text` for the next session linked from `folder`.
    public func hold(folder: String, text: String) {
        held[Self.resolve(folder)] = (text, clock.now)
    }

    /// Sends the task held for the session's folder, unless it waited past `holdFor`:
    /// a session the operator opens by hand an hour later must not run it.
    @discardableResult
    public func release(id: String) -> Bool {
        guard let entry = entries[id], !entry.info.folder.isEmpty,
              let task = held.removeValue(forKey: entry.info.folder),
              clock.now - task.at < Self.holdFor else { return false }
        entry.info.running = true
        deliver(Command(kind: .task, text: task.text), to: entry)
        return true
    }

    /// Drops sessions with no poll for `staleAfter`. True when any went.
    @discardableResult
    public func prune() -> Bool {
        let now = clock.now
        let gone = order.filter { entries[$0]?.isStale(at: now) == true }
        for id in gone { remove(id, entries[id]!) }
        return !gone.isEmpty
    }

    public func all() -> [SessionInfo] {
        order.compactMap { entries[$0]?.info }
    }

    /// Finds the named live session, or the only one. Else says why not.
    public func find(_ spoken: String) -> Result<String, FindError> {
        let now = clock.now
        let live = order.compactMap { entries[$0] }.filter { $0.isLive(at: now) }
        let names = live.map(\.info.name)
        guard !live.isEmpty else { return .failure(.none) }
        if spoken.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return live.count == 1 ? .success(live[0].info.id) : .failure(.ambiguous(names))
        }
        if let match = live.first(where: { sessionKey($0.info.name) == sessionKey(spoken) }) {
            return .success(match.info.id)
        }
        return .failure(.unknown(name: spoken, linked: names))
    }

    public func send(id: String, _ command: Command) {
        guard let entry = entries[id] else { return }
        deliver(command, to: entry)
    }

    /// Asks the session for its history, once until it takes the request.
    public func wantHistory(id: String) {
        guard let entry = entries[id], !entry.historyWanted else { return }
        entry.historyWanted = true
        deliver(Command(kind: .context), to: entry)
    }

    public func setRunning(id: String, _ running: Bool) {
        entries[id]?.info.running = running
    }

    public func setWaiting(id: String, _ waiting: Bool) {
        entries[id]?.info.waiting = waiting
    }

    public func setAtScreen(id: String, _ atScreen: Bool) {
        entries[id]?.info.atScreen = atScreen
    }

    /// The next command for the session, or nil after `timeout` (or if it unlinks).
    public func next(id: String, timeout: Duration) async -> Command? {
        guard let entry = entries[id] else { return nil }
        entry.polls += 1
        let command: Command?
        if entry.queue.isEmpty {
            let token = UUID()
            command = await withTaskCancellationHandler {
                await withCheckedContinuation { continuation in
                    let timer = Task { [weak self] in
                        try? await Task.sleep(for: timeout)
                        await self?.expire(id: id, token: token)
                    }
                    entry.waiters.append(Waiter(token: token, continuation: continuation, timer: timer))
                }
            } onCancel: {
                Task { await self.expire(id: id, token: token) }
            }
        } else {
            command = entry.queue.removeFirst()
        }
        entry.polls -= 1
        entry.polled = clock.now
        if command?.kind == .context { entry.historyWanted = false }
        return command
    }

    // MARK: - Private

    private func deliver(_ command: Command, to entry: Entry) {
        if entry.waiters.isEmpty {
            entry.queue.append(command)
        } else {
            let waiter = entry.waiters.removeFirst()
            waiter.timer.cancel()
            waiter.continuation.resume(returning: command)
        }
    }

    private func expire(id: String, token: UUID) {
        guard let entry = entries[id], let index = entry.waiters.firstIndex(where: { $0.token == token }) else { return }
        let waiter = entry.waiters.remove(at: index)
        waiter.timer.cancel()
        waiter.continuation.resume(returning: nil)
    }

    private func remove(_ id: String, _ entry: Entry) {
        entries[id] = nil
        order.removeAll { $0 == id }
        for waiter in entry.waiters {
            waiter.timer.cancel()
            waiter.continuation.resume(returning: nil)
        }
        entry.waiters.removeAll()
    }

    private func uniqueName(_ name: String) -> String {
        let taken = Set(entries.values.map(\.info.name))
        var unique = name
        var count = 1
        while taken.contains(unique) {
            count += 1
            unique = "\(name) \(count)"
        }
        return unique
    }

    private static func resolve(_ folder: String) -> String {
        URL(fileURLWithPath: folder).resolvingSymlinksInPath().standardizedFileURL.path
    }
}
