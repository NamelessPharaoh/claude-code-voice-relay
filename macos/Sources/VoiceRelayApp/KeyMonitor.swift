import AppKit
import VoiceRelayCore

/// Watches the configured hotkey globally (and in this app) and reports
/// press, release, and another key pressed while it is down (a chord such
/// as Fn+arrow). Global monitoring needs Accessibility permission.
@MainActor
final class KeyMonitor {
    private let hotkey: Hotkey
    private let onPress: @MainActor () -> Void
    private let onRelease: @MainActor () -> Void
    private let onChord: @MainActor () -> Void
    private var monitors: [Any] = []
    private var isDown = false

    private static let fnKeyCode: UInt16 = 63

    init(
        hotkey: Hotkey,
        onPress: @escaping @MainActor () -> Void,
        onRelease: @escaping @MainActor () -> Void,
        onChord: @escaping @MainActor () -> Void
    ) {
        self.hotkey = hotkey
        self.onPress = onPress
        self.onRelease = onRelease
        self.onChord = onChord
    }

    func start() {
        guard monitors.isEmpty else { return }
        let mask: NSEvent.EventTypeMask = [.flagsChanged, .keyDown, .keyUp]
        let global = NSEvent.addGlobalMonitorForEvents(matching: mask) { [weak self] event in
            // Global handlers arrive on the main thread.
            MainActor.assumeIsolated { self?.handle(event) }
        }
        let local = NSEvent.addLocalMonitorForEvents(matching: mask) { [weak self] event in
            MainActor.assumeIsolated { self?.handle(event) }
            return event
        }
        monitors = [global, local].compactMap { $0 }
        hasGlobalMonitor = global != nil
    }

    /// Stops watching. A key that is down counts as released, so talking cannot get stuck on.
    func stop() {
        monitors.forEach { NSEvent.removeMonitor($0) }
        monitors = []
        hasGlobalMonitor = false
        if isDown {
            isDown = false
            onRelease()
        }
    }

    /// The monitor for other apps is installed. It gets events only with `canListenGlobally`.
    private(set) var hasGlobalMonitor = false

    /// True when macOS delivers keys pressed in other apps to an NSEvent global monitor,
    /// which needs Accessibility for this app.
    static var canListenGlobally: Bool { AXIsProcessTrusted() }

    /// Shows the system Accessibility prompt, which links to System Settings.
    static func requestAccessibility() {
        // The string value of kAXTrustedCheckOptionPrompt; the global is not concurrency-safe.
        _ = AXIsProcessTrustedWithOptions(["AXTrustedCheckOptionPrompt": true] as CFDictionary)
    }

    /// Input Monitoring: secondary, some macOS versions also ask for it for key events.
    static var hasInputMonitoring: Bool { CGPreflightListenEventAccess() }

    /// Shows the system prompt for Input Monitoring, once; later it only lists the app there.
    static func requestListenAccess() {
        _ = CGRequestListenEventAccess()
    }

    private func handle(_ event: NSEvent) {
        if isDown, event.type == .keyDown, !event.isARepeat, !isHotkey(event) {
            onChord()
            return
        }
        switch hotkey {
        case .fn:
            guard event.type == .flagsChanged, event.keyCode == Self.fnKeyCode else { return }
            update(down: event.modifierFlags.contains(.function))
        case .modifier(let raw):
            guard event.type == .flagsChanged else { return }
            let wanted = NSEvent.ModifierFlags(rawValue: raw)
            update(down: event.modifierFlags.contains(wanted))
        case .key(let keyCode, let modifiers):
            guard event.keyCode == keyCode else { return }
            switch event.type {
            case .keyDown:
                let wanted = NSEvent.ModifierFlags(rawValue: modifiers)
                let held = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
                guard !event.isARepeat, held.contains(wanted) else { return }
                update(down: true)
            case .keyUp:
                update(down: false)
            default:
                return
            }
        }
    }

    /// True for a key event of the hotkey itself.
    private func isHotkey(_ event: NSEvent) -> Bool {
        if case .key(let keyCode, _) = hotkey { return event.keyCode == keyCode }
        return false
    }

    /// Fires only on real transitions, so key repeat and duplicate events
    /// from the global and local monitors do not double up.
    private func update(down: Bool) {
        guard down != isDown else { return }
        isDown = down
        if down { onPress() } else { onRelease() }
    }
}
