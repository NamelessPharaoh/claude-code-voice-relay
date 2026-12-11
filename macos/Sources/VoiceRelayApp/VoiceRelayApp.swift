import AppKit
import SwiftUI
import VoiceRelayCore

/// A menu bar app (LSUIElement), shown in the Dock too when Settings say so. The status item, panel and windows are AppKit-owned, so the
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
        model.dockChanged = { [weak self] show in self?.applyDock(show) }
        NSApp.mainMenu = makeMainMenu()
        applyDock(model.settings.showInDock)
        model.stateChanged = { [weak self] in
            guard let self, let model = self.model else { return }
            if let button = self.statusItem.button { MenuBarIcon.apply(model.icon, to: button) }
            self.pill.update()
        }
        model.start()
    }

    /// A Dock click opens the panel, or brings back an open window.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
        if !hasVisibleWindows { showPanel() }
        return true
    }

    private func applyDock(_ show: Bool) {
        NSApp.setActivationPolicy(show ? .regular : .accessory)
        // Leaving the Dock hides the app's windows; keep an open Settings window in front.
        if !show, settingsWindow?.isVisible == true { present(settingsWindow) }
    }

    /// Shown only while the app is in the Dock. Edit also makes paste work in text fields.
    private func makeMainMenu() -> NSMenu {
        let main = NSMenu()
        let appMenu = NSMenu()
        appMenu.addItem(withTitle: "Settings…", action: #selector(openSettings), keyEquivalent: ",").target = self
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "Quit voice-relay", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        let editMenu = NSMenu(title: "Edit")
        editMenu.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        editMenu.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        editMenu.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        editMenu.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        for submenu in [appMenu, editMenu] {
            let item = NSMenuItem()
            item.submenu = submenu
            main.addItem(item)
        }
        return main
    }

    @objc private func openSettings() { showSettings() }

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
