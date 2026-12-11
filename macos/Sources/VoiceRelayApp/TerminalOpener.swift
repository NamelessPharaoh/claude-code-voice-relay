import Foundation
import VoiceRelayCore

/// Opens a terminal running Claude Code in a folder; ports `terminal.open_claude` for macOS.
/// VOICE_RELAY_LINK tells the hook in it to link.
struct TerminalOpener: SessionOpener {
    struct Failure: Error, CustomStringConvertible {
        let description: String
    }

    /// A command that runs its last argument with `sh -c`, for example `kitty`. Empty means Terminal.
    /// Split on spaces; quoted arguments are not supported.
    var terminalCommand: String

    func open(folder: URL, resume: Bool) throws {
        let claude = resume ? "claude --continue" : "claude"
        let command = "cd \(shellQuoted(folder.path)) && VOICE_RELAY_LINK=1 exec \(claude)"
        let custom = terminalCommand.split(whereSeparator: \.isWhitespace).map(String.init)
        if !custom.isEmpty {
            try run(custom + ["sh", "-c", command], wait: false)
            return
        }
        // A .command file opens in the default terminal and removes itself.
        let folder = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".config/voice-relay")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let script = folder.appendingPathComponent("open-\(UUID().uuidString.prefix(8).lowercased()).command")
        try "#!/bin/sh\nrm -f -- \"$0\"\n\(command)\n".write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: script.path)
        try run(["open", script.path], wait: true)
    }

    private func run(_ arguments: [String], wait: Bool) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = arguments
        do {
            try process.run()
        } catch {
            throw Failure(description: "\(arguments[0]): expected a command that starts, got \(error.localizedDescription)")
        }
        guard wait else { return }
        process.waitUntilExit()
        if process.terminationStatus != 0 {
            throw Failure(description: "\(arguments[0]): expected exit code 0, got \(process.terminationStatus)")
        }
    }

    private func shellQuoted(_ text: String) -> String {
        "'" + text.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }
}
