import Foundation

public enum Hotkey: Codable, Equatable, Sendable {
    case fn
    case modifier(UInt)
    case key(keyCode: UInt16, modifiers: UInt)
}

public struct AppSettings: Codable, Equatable, Sendable {
    public var hotkey: Hotkey
    public var model: String
    public var voice: String
    public var speed: Double
    public var narrationSeconds: Double
    public var idleGraceSeconds: Double
    /// Not used: the hook holds a prompt for at most its own budget. Kept so old files and saves
    /// keep the field; not shown in Settings.
    public var permissionHoldSeconds: Double
    public var chimes: Bool
    /// Empty means no projects folder is set.
    public var projectsFolder: String
    /// Empty means the system terminal.
    public var terminalCommand: String
    /// Extra rules added after the bundled system.md. Empty means none.
    public var rulesFile: String
    /// Show the app in the Dock and the app switcher as well as the menu bar.
    public var showInDock: Bool

    public static let defaults = AppSettings(
        hotkey: .fn,
        model: "eleven_realtime_v1_mini",
        voice: "brian",
        speed: 1.0,
        narrationSeconds: 30,
        idleGraceSeconds: 10,
        permissionHoldSeconds: 30,
        chimes: true,
        projectsFolder: "",
        terminalCommand: "",
        rulesFile: "",
        showInDock: false
    )

    public static var defaultURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".config/voice-relay/app.json")
    }

    public init(
        hotkey: Hotkey, model: String, voice: String, speed: Double,
        narrationSeconds: Double, idleGraceSeconds: Double, permissionHoldSeconds: Double,
        chimes: Bool, projectsFolder: String, terminalCommand: String, rulesFile: String = "",
        showInDock: Bool = false
    ) {
        self.hotkey = hotkey
        self.model = model
        self.voice = voice
        self.speed = speed
        self.narrationSeconds = narrationSeconds
        self.idleGraceSeconds = idleGraceSeconds
        self.permissionHoldSeconds = permissionHoldSeconds
        self.chimes = chimes
        self.projectsFolder = projectsFolder
        self.terminalCommand = terminalCommand
        self.rulesFile = rulesFile
        self.showInDock = showInDock
    }

    private enum CodingKeys: String, CodingKey {
        case hotkey, model, voice, speed, narrationSeconds, idleGraceSeconds
        case permissionHoldSeconds, chimes, projectsFolder, terminalCommand, rulesFile
        case showInDock
    }

    /// Missing fields fall back to defaults; unknown fields are ignored.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = AppSettings.defaults
        hotkey = try c.decodeIfPresent(Hotkey.self, forKey: .hotkey) ?? d.hotkey
        model = try c.decodeIfPresent(String.self, forKey: .model) ?? d.model
        voice = try c.decodeIfPresent(String.self, forKey: .voice) ?? d.voice
        speed = try c.decodeIfPresent(Double.self, forKey: .speed) ?? d.speed
        narrationSeconds = try c.decodeIfPresent(Double.self, forKey: .narrationSeconds) ?? d.narrationSeconds
        idleGraceSeconds = try c.decodeIfPresent(Double.self, forKey: .idleGraceSeconds) ?? d.idleGraceSeconds
        permissionHoldSeconds = try c.decodeIfPresent(Double.self, forKey: .permissionHoldSeconds) ?? d.permissionHoldSeconds
        chimes = try c.decodeIfPresent(Bool.self, forKey: .chimes) ?? d.chimes
        projectsFolder = try c.decodeIfPresent(String.self, forKey: .projectsFolder) ?? d.projectsFolder
        terminalCommand = try c.decodeIfPresent(String.self, forKey: .terminalCommand) ?? d.terminalCommand
        rulesFile = try c.decodeIfPresent(String.self, forKey: .rulesFile) ?? d.rulesFile
        showInDock = try c.decodeIfPresent(Bool.self, forKey: .showInDock) ?? d.showInDock
    }

    /// Returns defaults when the file is missing or unreadable.
    public static func load(from url: URL) -> AppSettings {
        guard let data = try? Data(contentsOf: url),
              let settings = try? JSONDecoder().decode(AppSettings.self, from: data)
        else { return defaults }
        return settings
    }

    public func save(to url: URL) throws {
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(self).write(to: url, options: .atomic)
    }
}
