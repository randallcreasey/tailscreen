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
            contentRect: NSRect(x: 160, y: 160, width: 920, height: 600),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        window.title = "TailScreen"
        window.appearance = TSTheme.darkAppearance
        window.backgroundColor = TSTheme.background
        window.titlebarAppearsTransparent = true
        window.minSize = NSSize(width: 760, height: 480)
        window.contentViewController = browserController
        window.center()
        window.makeKeyAndOrderFront(nil)
        self.browserWindow = window
        // Debug: TAILSCREEN_SNAPSHOT=/path.png renders the browser window to
        // a PNG after peers load (screenshot verification without TCC).
        if let path = ProcessInfo.processInfo.environment["TAILSCREEN_SNAPSHOT"] {
            DispatchQueue.main.asyncAfter(deadline: .now() + 4) { [weak window] in
                guard let view = window?.contentView,
                      let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return }
                view.cacheDisplay(in: view.bounds, to: rep)
                try? rep.representation(using: .png, properties: [:])?
                    .write(to: URL(fileURLWithPath: path))
            }
        }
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

    /// Deliberately avoids binding Cmd+W, Cmd+Q, Cmd+M so VNC sessions
    /// receive those Command shortcuts. Cmd+H is the exception: Hide is a
    /// standard local app shortcut Randall uses constantly, so the canvas
    /// lets Cmd+H / Cmd+Option+H through to this menu (see
    /// VNCCanvasView.performKeyEquivalent). The Edit menu below is safe: the VNC
    /// canvas consumes key equivalents in performKeyEquivalent while it is
    /// first responder, so Cmd+C/V/X/A only reach the menu in text fields
    /// (search, host settings, and the password prompt, where paste must work).
    private func setupMenuBar() {
        let mainMenu = NSMenu()

        let appMenuItem = NSMenuItem()
        mainMenu.addItem(appMenuItem)
        let appMenu = NSMenu()
        appMenu.addItem(withTitle: "Show Tailscale Devices", action: #selector(showBrowserWindowAction(_:)), keyEquivalent: "")
        appMenu.addItem(withTitle: "Refresh Tailscale Devices", action: #selector(refreshPeersAction(_:)), keyEquivalent: "")
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "Hide TailScreen", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        let hideOthersItem = NSMenuItem(title: "Hide Others", action: #selector(NSApplication.hideOtherApplications(_:)), keyEquivalent: "h")
        hideOthersItem.keyEquivalentModifierMask = [.command, .option]
        appMenu.addItem(hideOthersItem)
        appMenu.addItem(withTitle: "Show All", action: #selector(NSApplication.unhideAllApplications(_:)), keyEquivalent: "")
        appMenu.addItem(.separator())
        let quitItem = NSMenuItem(title: "Quit TailScreen", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        quitItem.keyEquivalentModifierMask = [.command, .option]
        appMenu.addItem(quitItem)
        appMenuItem.submenu = appMenu

        // Standard Edit menu so Cmd+C/V/X/A work in text fields and the
        // password dialog. Canvas key-equivalent handling runs first during
        // a VNC session, so remote shortcuts are unaffected.
        let editMenuItem = NSMenuItem()
        mainMenu.addItem(editMenuItem)
        let editMenu = NSMenu(title: "Edit")
        editMenu.addItem(withTitle: "Undo", action: Selector(("undo:")), keyEquivalent: "z")
        let redoItem = NSMenuItem(title: "Redo", action: Selector(("redo:")), keyEquivalent: "z")
        redoItem.keyEquivalentModifierMask = [.command, .shift]
        editMenu.addItem(redoItem)
        editMenu.addItem(.separator())
        editMenu.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        editMenu.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        editMenu.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        editMenu.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editMenuItem.submenu = editMenu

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
