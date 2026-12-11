import AppKit
import Carbon.HIToolbox
import SwiftUI
import VoiceRelayCore

/// Every `AppSettings` field and the API key. Changes apply and save as they are made.
struct SettingsView: View {
    let model: AppModel
    @State private var draft: AppSettings

    init(model: AppModel) {
        self.model = model
        _draft = State(initialValue: model.settings)
    }

    var body: some View {
        Form {
            Section("Talk") {
                HotkeyPicker(hotkey: $draft.hotkey)
                Toggle("Chimes when the line opens and closes", isOn: $draft.chimes)
                secondsStepper("Close the line after quiet for", value: $draft.idleGraceSeconds, range: 3...120)
            }
            Section("Voice") {
                Picker("Model", selection: $draft.model) {
                    Text("Mini (eleven_realtime_v1_mini)").tag("eleven_realtime_v1_mini")
                    Text("Max (eleven_realtime_v1_max)").tag("eleven_realtime_v1_max")
                }
                TextField("Voice", text: $draft.voice, prompt: Text("brian"))
                Stepper(value: $draft.speed, in: 0.5...2.0, step: 0.05) {
                    LabeledContent("Speed", value: String(format: "%.2f×", draft.speed))
                }
            }
            Section("Claude Code") {
                secondsStepper("Tell progress at most every", value: $draft.narrationSeconds, range: 10...600)
                secondsStepper("Hold a permission prompt for", value: $draft.permissionHoldSeconds, range: 5...300)
                HStack {
                    TextField("Projects folder", text: $draft.projectsFolder, prompt: Text("~/Developer"))
                    Button("Choose…") { chooseFolder() }
                }
                TextField("Terminal command", text: $draft.terminalCommand, prompt: Text("Terminal"))
                HStack {
                    TextField("Rules file", text: $draft.rulesFile, prompt: Text("None: bundled rules only"))
                    Button("Choose…") { chooseRulesFile() }
                }
                Text("Added after the bundled rules, which always apply. Used from the next line.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section("ElevenLabs API key") {
                APIKeyField(model: model)
            }
        }
        .formStyle(.grouped)
        .frame(width: 460)
        .fixedSize(horizontal: false, vertical: true)
        .onChange(of: draft) { _, new in model.save(new) }
    }

    private func secondsStepper(_ title: String, value: Binding<Double>, range: ClosedRange<Double>) -> some View {
        Stepper(value: value, in: range, step: 1) {
            LabeledContent(title, value: "\(Int(value.wrappedValue)) s")
        }
    }

    private func chooseFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        if panel.runModal() == .OK, let url = panel.url { draft.projectsFolder = url.path }
    }

    private func chooseRulesFile() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = false
        panel.canChooseFiles = true
        panel.allowsMultipleSelection = false
        if panel.runModal() == .OK, let url = panel.url { draft.rulesFile = url.path }
    }
}

/// Stores the key in the Keychain. The stored key is never shown.
struct APIKeyField: View {
    let model: AppModel
    @State private var entry = ""
    @State private var failure: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                SecureField("Key", text: $entry, prompt: Text(model.keyMissing ? "Paste your ElevenLabs API key" : "Replace the stored key"))
                Button("Save") { store(entry) }.disabled(entry.trimmingCharacters(in: .whitespaces).isEmpty)
                if !model.keyMissing {
                    Button("Remove") { store("") }
                }
            }
            Text(model.keyMissing ? "No key stored." : "A key is stored in the Keychain.")
                .font(.caption).foregroundStyle(.secondary)
            if let failure { Text(failure).font(.caption).foregroundStyle(.red) }
        }
    }

    private func store(_ key: String) {
        do {
            try model.saveKey(key)
            entry = ""
            failure = nil
        } catch {
            failure = "Not saved in the Keychain: \(error)"
        }
    }
}

/// Fn, a modifier on its own, or a recorded shortcut.
struct HotkeyPicker: View {
    @Binding var hotkey: Hotkey
    @State private var monitor: Any?
    @State private var rejected: String?

    private enum Choice: Hashable { case fn, control, option, command, shortcut }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Picker("Talk key", selection: choice) {
                Text("Fn (Globe)").tag(Choice.fn)
                Text("Control ⌃").tag(Choice.control)
                Text("Option ⌥").tag(Choice.option)
                Text("Command ⌘").tag(Choice.command)
                Text("Shortcut…").tag(Choice.shortcut)
            }
            if case .key = hotkey {
                HStack {
                    Text("Shortcut: \(hotkey.displayName)").font(.callout.monospaced())
                    Spacer()
                    Button(monitor == nil ? "Record" : "Press the keys…") { record() }
                }
            }
            if let rejected {
                Text(rejected).font(.caption).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true)
            }
        }
        .onDisappear { stopRecording() }
    }

    private var choice: Binding<Choice> {
        Binding {
            switch hotkey {
            case .fn: return .fn
            case .modifier(let raw) where raw == NSEvent.ModifierFlags.control.rawValue: return .control
            case .modifier(let raw) where raw == NSEvent.ModifierFlags.option.rawValue: return .option
            case .modifier(let raw) where raw == NSEvent.ModifierFlags.command.rawValue: return .command
            case .modifier, .key: return .shortcut
            }
        } set: { new in
            switch new {
            case .fn: hotkey = .fn
            case .control: hotkey = .modifier(NSEvent.ModifierFlags.control.rawValue)
            case .option: hotkey = .modifier(NSEvent.ModifierFlags.option.rawValue)
            case .command: hotkey = .modifier(NSEvent.ModifierFlags.command.rawValue)
            case .shortcut:
                // A key on its own (Space) would talk while typing: start from ⌥Space.
                if case .key = hotkey { return }
                hotkey = .key(keyCode: UInt16(kVK_Space), modifiers: NSEvent.ModifierFlags.option.rawValue)
            }
        }
    }

    private func record() {
        guard monitor == nil else { return }
        rejected = nil
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            if event.keyCode != UInt16(kVK_Escape) {
                let modifiers = event.modifierFlags.intersection([.command, .option, .control, .shift])
                let recorded = Hotkey.key(keyCode: event.keyCode, modifiers: modifiers.rawValue)
                if recorded.isAllowed {
                    hotkey = recorded
                } else {
                    // The talk key is watched in every app: a bare key would fire on every press of it.
                    rejected = "\(recorded.displayName) alone would talk every time you type it. "
                        + "Hold Shift, Control, Option or Command with it, or use F13 to F20."
                }
            }
            stopRecording()
            return nil
        }
    }

    private func stopRecording() {
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
    }
}

extension Hotkey {
    /// How the panel and settings name the key, for example "Fn", "⌥" or "⌥Space".
    var displayName: String {
        switch self {
        case .fn: return "Fn"
        case .modifier(let raw): return Self.symbols(raw)
        case .key(let keyCode, let modifiers): return Self.symbols(modifiers) + Self.keyName(keyCode)
        }
    }

    private static func symbols(_ raw: UInt) -> String {
        let flags = NSEvent.ModifierFlags(rawValue: raw)
        var text = ""
        if flags.contains(.control) { text += "⌃" }
        if flags.contains(.option) { text += "⌥" }
        if flags.contains(.shift) { text += "⇧" }
        if flags.contains(.command) { text += "⌘" }
        return text
    }

    private static func keyName(_ keyCode: UInt16) -> String {
        let named: [Int: String] = [
            kVK_Space: "Space", kVK_Return: "Return", kVK_Tab: "Tab", kVK_Delete: "Delete",
            kVK_Escape: "Esc", kVK_F1: "F1", kVK_F2: "F2", kVK_F3: "F3", kVK_F4: "F4", kVK_F5: "F5",
            kVK_F6: "F6", kVK_F7: "F7", kVK_F8: "F8", kVK_F9: "F9", kVK_F10: "F10", kVK_F11: "F11",
            kVK_F12: "F12",
        ]
        if let name = named[Int(keyCode)] { return name }
        return typedCharacter(keyCode)?.uppercased() ?? "key \(keyCode)"
    }

    /// The character the key types on the current keyboard layout, without modifiers.
    private static func typedCharacter(_ keyCode: UInt16) -> String? {
        guard let source = TISCopyCurrentKeyboardLayoutInputSource()?.takeRetainedValue(),
              let property = TISGetInputSourceProperty(source, kTISPropertyUnicodeKeyLayoutData)
        else { return nil }
        let layout = Unmanaged<CFData>.fromOpaque(property).takeUnretainedValue() as Data
        var deadKeys: UInt32 = 0
        var characters = [UniChar](repeating: 0, count: 4)
        var length = 0
        let status = layout.withUnsafeBytes { bytes -> OSStatus in
            guard let base = bytes.baseAddress else { return OSStatus(paramErr) }
            return UCKeyTranslate(
                base.assumingMemoryBound(to: UCKeyboardLayout.self), keyCode, UInt16(kUCKeyActionDisplay), 0,
                UInt32(LMGetKbdType()), OptionBits(kUCKeyTranslateNoDeadKeysBit), &deadKeys, characters.count,
                &length, &characters)
        }
        guard status == noErr, length > 0 else { return nil }
        return String(utf16CodeUnits: characters, count: length)
    }
}
