import AppKit
import SwiftUI
import VoiceRelayCore

/// A menu bar app (LSUIElement). The status item, panel and windows are AppKit-owned, so the
/// bridge's `/desktop/open` can show the panel or settings, which `MenuBarExtra` and the
/// `Settings` scene cannot do from outside a view.
@main
@MainActor
enum VoiceRelayApp {
    static func main() {
        let app = NSApplication.shared
        let delegate = AppDelegate()
        app.delegate = delegate
        app.setActivationPolicy(.accessory)
        withExtendedLifetime(delegate) { app.run() }
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var model: AppModel!
    private var statusItem: NSStatusItem!
    private let popover = NSPopover()
    private var pill: PillWindow!
    private var settingsWindow: NSWindow?
    private var firstRunWindow: NSWindow?

    func applicationDidFinishLaunching(_ notification: Notification) {
        let model = AppModel()
        self.model = model

        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let button = statusItem.button {
            MenuBarIcon.apply(model.icon, to: button)
            button.target = self
            button.action = #selector(togglePanel)
        }
        popover.behavior = .transient
        popover.animates = false
        let panel = NSHostingController(rootView: PanelView(model: model))
        panel.sizingOptions = .preferredContentSize
        popover.contentViewController = panel

        pill = PillWindow(model: model)
        model.showPanel = { [weak self] in self?.showPanel() }
        model.showSettings = { [weak self] in self?.showSettings() }
        model.showFirstRun = { [weak self] in self?.showFirstRun() }
        model.stateChanged = { [weak self] in
            guard let self, let model = self.model else { return }
            if let button = self.statusItem.button { MenuBarIcon.apply(model.icon, to: button) }
            self.pill.update()
        }
        model.start()
    }

    @objc private func togglePanel() {
        if popover.isShown {
            popover.performClose(nil)
        } else {
            showPanel()
        }
    }

    private func showPanel() {
        guard let button = statusItem.button, !popover.isShown else { return }
        model.checkProblems()
        NSApp.activate()
        popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
    }

    private func showSettings() {
        popover.performClose(nil)
        if settingsWindow == nil {
            settingsWindow = makeWindow(title: "voice-relay Settings", view: SettingsView(model: model))
        }
        present(settingsWindow)
    }

    private func showFirstRun() {
        if firstRunWindow == nil {
            let view = FirstRunView(model: model) { [weak self] in self?.firstRunWindow?.close() }
            firstRunWindow = makeWindow(title: "Set up voice-relay", view: view)
        }
        present(firstRunWindow)
    }

    private func makeWindow(title: String, view: some View) -> NSWindow {
        let window = NSWindow(contentViewController: NSHostingController(rootView: view))
        window.title = title
        window.styleMask = [.titled, .closable]
        window.isReleasedWhenClosed = false
        window.center()
        return window
    }

    private func present(_ window: NSWindow?) {
        NSApp.activate()
        window?.makeKeyAndOrderFront(nil)
    }
}
