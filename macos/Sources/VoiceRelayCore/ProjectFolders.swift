import Foundation

/// Opens a new terminal with Claude Code in a folder; with `resume`, its last conversation there.
/// The app's implementation ports `terminal.py`; tests record the calls.
public protocol SessionOpener: Sendable {
    func open(folder: URL, resume: Bool) throws
}

/// The folder a spoken project name points to, or why there is none (said to the voice model).
enum FolderChoice: Equatable {
    case found(URL)
    case reason(String)
}

/// Ports `terminal.choose`: the one folder in the roots named so, or that contains the name.
func chooseFolder(_ name: String, roots: [URL]) -> FolderChoice {
    let listed = 20
    let candidates = projectFolders(in: roots)
    if candidates.isEmpty {
        return .reason("no projects folder is set and no linked session shows where the projects are. "
            + "Tell the operator to set the projects folder on the settings page.")
    }
    let wanted = sessionKey(name)
    var found = candidates.filter { sessionKey($0.lastPathComponent) == wanted }
    if found.isEmpty && !wanted.isEmpty {
        found = candidates.filter { sessionKey($0.lastPathComponent).contains(wanted) }
    }
    if found.count == 1 { return .found(found[0]) }
    let names = (found.isEmpty ? candidates : found).prefix(listed).map(\.lastPathComponent).joined(separator: ", ")
    if !found.isEmpty {
        return .reason("\(found.count) folders match \(name): \(names). Ask the operator which one.")
    }
    return .reason("no project folder is named \(name). The folders: \(names).")
}

/// The visible subfolders of the roots, resolved, once each, sorted by name.
private func projectFolders(in roots: [URL]) -> [URL] {
    let manager = FileManager.default
    var seen = Set<String>()
    var folders: [URL] = []
    for root in roots {
        guard let children = try? manager.contentsOfDirectory(
            at: root, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles])
        else { continue }
        for child in children where (try? child.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true {
            let folder = child.resolvingSymlinksInPath().standardizedFileURL
            if seen.insert(folder.path).inserted { folders.append(folder) }
        }
    }
    return folders.sorted { $0.lastPathComponent.lowercased() < $1.lastPathComponent.lowercased() }
}

/// Ports `terminal.trusted`: true when Claude Code trusts the folder or one above it, so it opens
/// with no question. The trust lives in `.claude.json` of the Claude Code config.
func claudeTrusts(_ folder: URL, config: URL = claudeConfig()) -> Bool {
    guard let data = try? Data(contentsOf: config),
          let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
          let projects = object["projects"] as? [String: Any]
    else { return false }
    var path = folder.resolvingSymlinksInPath().standardizedFileURL.path
    while true {
        if let project = projects[path] as? [String: Any], project["hasTrustDialogAccepted"] as? Bool == true {
            return true
        }
        if path == "/" || path.isEmpty { return false }
        path = (path as NSString).deletingLastPathComponent
    }
}

func claudeConfig() -> URL {
    if let home = ProcessInfo.processInfo.environment["CLAUDE_CONFIG_DIR"], !home.isEmpty {
        return URL(fileURLWithPath: home).appendingPathComponent(".claude.json")
    }
    return FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".claude.json")
}
