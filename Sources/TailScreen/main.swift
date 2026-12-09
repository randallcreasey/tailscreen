import AppKit
import TailScreenCore

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var browserWindow: NSWindow?
    private let browserViewModel = BrowserViewModel()
    private var sessionControllers: [ObjectIdentifier: SessionWindowController] = [:]

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.regular)
        setupMenuBar()
        showBrowserWindow()
        NSApp.activate(ignoringOtherApps: true)
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag {
            showBrowserWindow()
        }
        return true
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }

    @objc private func showBrowserWindowAction(_ sender: Any?) {
        showBrowserWindow()
    }

    @objc private func refreshPeersAction(_ sender: Any?) {
        browserViewModel.refresh()
    }

    private func showBrowserWindow() {
        if let browserWindow {
            browserWindow.makeKeyAndOrderFront(nil)
            return
        }

        let browserController = BrowserViewController(viewModel: browserViewModel) { [weak self] profile in
            self?.openSession(profile: profile)
        }
        let window = NSWindow(
            contentRect: NSRect(x: 160, y: 160, width: 780, height: 520),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.title = "TailScreen — Tailscale VNC"
        window.contentViewController = browserController
        window.center()
        window.makeKeyAndOrderFront(nil)
        self.browserWindow = window
    }

    private func openSession(profile: HostProfile) {
        let controller = SessionWindowController(profile: profile)
        let key = ObjectIdentifier(controller)
        controller.onWindowClosed = { [weak self] in
            self?.sessionControllers.removeValue(forKey: key)
        }
        sessionControllers[key] = controller
        controller.showWindow(nil)
        controller.window?.makeKeyAndOrderFront(nil)
    }

    /// Deliberately avoids binding Cmd+W, Cmd+Q, Cmd+H, Cmd+M, Cmd+C, Cmd+V, Cmd+X, Cmd+A
    /// so VNC sessions receive all Command shortcuts without macOS menu interference.
    private func setupMenuBar() {
        let mainMenu = NSMenu()

        let appMenuItem = NSMenuItem()
        mainMenu.addItem(appMenuItem)
        let appMenu = NSMenu()
        appMenu.addItem(withTitle: "Show Tailscale Devices", action: #selector(showBrowserWindowAction(_:)), keyEquivalent: "")
        appMenu.addItem(withTitle: "Refresh Tailscale Devices", action: #selector(refreshPeersAction(_:)), keyEquivalent: "")
        appMenu.addItem(.separator())
        let quitItem = NSMenuItem(title: "Quit TailScreen", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        quitItem.keyEquivalentModifierMask = [.command, .option]
        appMenu.addItem(quitItem)
        appMenuItem.submenu = appMenu

        let windowMenuItem = NSMenuItem()
        mainMenu.addItem(windowMenuItem)
        let windowMenu = NSMenu(title: "Window")
        let closeItem = NSMenuItem(title: "Close Window", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        closeItem.keyEquivalentModifierMask = [.command, .option]
        windowMenu.addItem(closeItem)
        let fullScreenItem = NSMenuItem(title: "Toggle Full Screen", action: #selector(NSWindow.toggleFullScreen(_:)), keyEquivalent: "f")
        fullScreenItem.keyEquivalentModifierMask = [.command, .control]
        windowMenu.addItem(fullScreenItem)
        windowMenuItem.submenu = windowMenu

        NSApp.mainMenu = mainMenu
        NSApp.windowsMenu = windowMenu
    }
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.run()
