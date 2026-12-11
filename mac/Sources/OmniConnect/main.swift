import AppKit
import SwiftUI

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate, NSWindowDelegate {
    let model = AppModel()
    let nav = SettingsNav()
    private var statusItem: NSStatusItem!
    private var statusLine: NSMenuItem!
    private var settingsWindow: NSWindow?
    private var logsWindow: NSWindow?
    private var iconTimer: Timer?

    func applicationDidFinishLaunching(_ note: Notification) {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        statusItem.button?.toolTip = "Omni Connect"
        let menu = NSMenu()
        menu.delegate = self
        statusLine = NSMenuItem(title: "Starting…", action: nil, keyEquivalent: "")
        statusLine.isEnabled = false
        menu.addItem(statusLine)
        menu.addItem(.separator())
        menu.addItem(item("Connect a phone…", #selector(connectPhone), ""))
        menu.addItem(item("Open Omni Connect…", #selector(openSettings), ","))
        menu.addItem(item("Show logs", #selector(showLogs), ""))
        menu.addItem(.separator())
        menu.addItem(item("Quit (your phone stays connected)", #selector(quit), "q"))
        statusItem.menu = menu
        updateIcon()

        model.begin()
        NotificationCenter.default.addObserver(forName: .omniShowLogs, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.showLogs() }
        }
        iconTimer = Timer.scheduledTimer(withTimeInterval: 3, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.updateIcon() }
        }

        let args = ProcessInfo.processInfo.arguments
        if args.contains("--settings") { openSettings() }
        if args.contains("--pair") { connectPhone() }
        if let i = args.firstIndex(of: "--page"), i + 1 < args.count, let page = SettingsSection(rawValue: args[i + 1]) { show(page) }
        // First run: no password yet → open the window on the login section.
        Task {
            guard await model.waitForServer() else { return }
            if let h = try? await model.api.hello(), h.login == false {
                show(.phone)
            }
        }
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        // The server is a background service and keeps running after the app quits.
        return .terminateNow
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        openSettings(); return false
    }

    private func item(_ title: String, _ sel: Selector, _ key: String) -> NSMenuItem {
        let i = NSMenuItem(title: title, action: sel, keyEquivalent: key)
        i.target = self
        return i
    }

    // MARK: menu

    func menuWillOpen(_ menu: NSMenu) {
        model.tick()
        statusLine.title = model.summaryText
        updateIcon()
    }

    private func updateIcon() {
        let name: String
        switch model.summary {
        case .running: name = "iphone.radiowaves.left.and.right"
        case .starting, .tailscaleOff: name = "iphone"
        case .notRunning: name = "iphone.slash"
        }
        let img = NSImage(systemSymbolName: name, accessibilityDescription: "Omni Connect")
        img?.isTemplate = true
        statusItem.button?.image = img
        statusItem.button?.appearsDisabled = model.summary != .running
        statusLine?.title = model.summaryText
    }

    @objc private func connectPhone() {
        show(.phone)
        Task { await model.newCode() }
    }

    @objc private func openSettings() { show(nil) }

    private func show(_ section: SettingsSection?) {
        if settingsWindow == nil {
            let host = NSHostingController(rootView: SettingsView(model: model, server: model.server, nav: nav))
            let w = NSWindow(contentViewController: host)
            w.title = "Omni Connect"
            w.styleMask = [.titled, .closable, .miniaturizable, .resizable]
            w.setContentSize(NSSize(width: 820, height: 640))
            w.titlebarAppearsTransparent = true
            w.styleMask.insert(.fullSizeContentView)
            w.isReleasedWhenClosed = false
            w.delegate = self
            w.center()
            w.setFrameAutosaveName("OmniConnectWindow")
            settingsWindow = w
        }
        if let section { nav.page = section }
        model.settingsVisible = true
        NSApp.activate(ignoringOtherApps: true)
        settingsWindow?.makeKeyAndOrderFront(nil)
        // Only the login section should start in a password field (it brings up the Passwords bubble,
        // which would otherwise float over the QR code).
        if model.status?.hasPassword != false {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self] in self?.settingsWindow?.makeFirstResponder(nil) }
        }
        Task { _ = await model.waitForServer(); await model.refresh() }
    }

    @objc private func showLogs() {
        if logsWindow == nil {
            let w = NSWindow(contentViewController: NSHostingController(rootView: LogsView(server: model.server)))
            w.title = "Omni Connect — Server log"
            w.styleMask = [.titled, .closable, .miniaturizable, .resizable]
            w.setContentSize(NSSize(width: 760, height: 460))
            w.isReleasedWhenClosed = false
            w.center()
            w.setFrameAutosaveName("OmniConnectLogs")
            logsWindow = w
        }
        NSApp.activate(ignoringOtherApps: true)
        logsWindow?.makeKeyAndOrderFront(nil)
    }

    @objc private func quit() { NSApp.terminate(nil) }

    func windowWillClose(_ notification: Notification) {
        if (notification.object as? NSWindow) === settingsWindow { model.settingsVisible = false }
    }
}

// Headless mode used by the background service (see ServeMode): runs the server, no menu-bar icon.
if CommandLine.arguments.contains("--serve") { exit(ServeMode.run()) }

MainActor.assumeIsolated {
    let app = NSApplication.shared
    let delegate = AppDelegate()
    app.delegate = delegate
    app.setActivationPolicy(.accessory)
    withExtendedLifetime(delegate) { app.run() }
}
