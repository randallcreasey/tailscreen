import Foundation
import AppKit
import TailScreenCore

@MainActor
public final class SessionViewModel {
    public var profile: HostProfile { didSet { onChange?() } }
    public var statusText: String = "Connecting…" { didSet { onChange?() } }
    public var isConnected: Bool = false { didSet { onChange?() } }
    public var resolutionText: String = "" { didSet { onChange?() } }
    public var clipboardNote: String = "" { didSet { onChange?() } }
    public var errorBanner: String? { didSet { onChange?() } }
    public var onChange: (() -> Void)?

    public init(profile: HostProfile) {
        self.profile = profile
    }
}

public final class SessionWindowController: NSWindowController, NSWindowDelegate, RFBClientDelegate {
    private let viewModel: SessionViewModel
    private let canvasView: VNCCanvasView
    private let scrollView = NSScrollView()
    private var toolbarView: SessionToolbarView?
    private var rfbClient: RFBClient?

    private var clipboardTimer: Timer?
    private var lastPasteboardCount: Int = NSPasteboard.general.changeCount
    private var lastSentClipboardText: String?
    private var usedStoredCredentials = false
    private var storedCredentialRejected = false
    private var reconnectAttempts = 0
    private var pendingReconnect: DispatchWorkItem?
    private let credLock = NSLock()
    private var isClosed = false

    public var onWindowClosed: (() -> Void)?

    public init(profile: HostProfile) {
        self.viewModel = SessionViewModel(profile: profile)
        self.canvasView = VNCCanvasView(keyMode: profile.keyMode)
        self.canvasView.fitToWindow = profile.fitToWindow

        let window = NSWindow(
            contentRect: NSRect(x: 120, y: 120, width: 1280, height: 820),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.title = "\(profile.displayName) — TailScreen"
        window.minSize = NSSize(width: 720, height: 480)
        window.collectionBehavior = [.fullScreenPrimary]
        window.appearance = TSTheme.darkAppearance
        window.backgroundColor = TSTheme.background

        super.init(window: window)
        window.delegate = self

        setupLayout()
        wireCanvasCallbacks()
        startClipboardPolling()
        connectClient()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    private func setupLayout() {
        guard let window else { return }

        let toolbarView = SessionToolbarView(
            viewModel: viewModel,
            onKeyModeChanged: { [weak self] mode in
                guard let self else { return }
                self.canvasView.releaseAllKeys()
                self.canvasView.keyMapper.mode = mode
                self.viewModel.profile.keyMode = mode
                HostSettingsStore.shared.save(self.viewModel.profile)
                self.refocusCanvas()
            },
            onToggleAutoClipboard: { [weak self] enabled in
                guard let self else { return }
                self.viewModel.profile.autoClipboard = enabled
                HostSettingsStore.shared.save(self.viewModel.profile)
                if enabled {
                    self.viewModel.clipboardNote = "Clipboard on"
                    self.pushLocalClipboard(force: true)
                } else {
                    self.viewModel.clipboardNote = "Clipboard off"
                }
                self.refocusCanvas()
            },
            onSendClipboard: { [weak self] in
                self?.pushLocalClipboard(force: true)
                self?.refocusCanvas()
            },
            onToggleCaptureSystemKeys: { [weak self] enabled in
                guard let self else { return }
                if enabled {
                    let ok = SystemKeyInterceptor.shared.startIfPermitted(prompt: true)
                    self.viewModel.profile.captureSystemKeys = ok
                    if !ok {
                        self.viewModel.errorBanner = "Grant Accessibility permission in System Settings → Privacy & Security → Accessibility to capture Cmd+Tab / Cmd+Space."
                    } else {
                        self.viewModel.errorBanner = nil
                    }
                } else {
                    self.viewModel.profile.captureSystemKeys = false
                }
                HostSettingsStore.shared.save(self.viewModel.profile)
                self.updateSystemKeyCapture()
                self.refocusCanvas()
            },
            onToggleFitToWindow: { [weak self] fit in
                guard let self else { return }
                self.viewModel.profile.fitToWindow = fit
                self.canvasView.fitToWindow = fit
                HostSettingsStore.shared.save(self.viewModel.profile)
                self.updateCanvasSizeForFitMode()
                self.refocusCanvas()
            },
            onToggleFullScreen: { [weak self] in
                self?.window?.toggleFullScreen(nil)
                self?.refocusCanvas()
            },
            onReconnect: { [weak self] in
                self?.reconnect()
            },
            onDismissBanner: { [weak self] in
                self?.viewModel.errorBanner = nil
                self?.refocusCanvas()
            }
        )
        toolbarView.translatesAutoresizingMaskIntoConstraints = false
        self.toolbarView = toolbarView
        viewModel.onChange = { [weak toolbarView] in toolbarView?.refresh() }

        scrollView.translatesAutoresizingMaskIntoConstraints = false
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.backgroundColor = TSTheme.background
        scrollView.drawsBackground = true
        scrollView.documentView = canvasView

        let root = NSView()
        root.addSubview(toolbarView)
        root.addSubview(scrollView)

        NSLayoutConstraint.activate([
            toolbarView.topAnchor.constraint(equalTo: root.topAnchor),
            toolbarView.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            toolbarView.trailingAnchor.constraint(equalTo: root.trailingAnchor),

            scrollView.topAnchor.constraint(equalTo: toolbarView.bottomAnchor),
            scrollView.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            scrollView.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            scrollView.bottomAnchor.constraint(equalTo: root.bottomAnchor)
        ])

        window.contentView = root
        updateCanvasSizeForFitMode()
    }

    private func wireCanvasCallbacks() {
        canvasView.onKeyEvent = { [weak self] keySym, down in
            self?.rfbClient?.sendKeyEvent(keySym: keySym, down: down)
        }
        canvasView.onPointerEvent = { [weak self] x, y, mask in
            self?.rfbClient?.sendPointerEvent(x: x, y: y, buttonMask: mask)
        }
    }

    private func refocusCanvas() {
        window?.makeFirstResponder(canvasView)
    }

    public func reconnect() {
        pendingReconnect?.cancel()
        pendingReconnect = nil
        reconnectAttempts = 0
        rfbClient?.disconnect()
        rfbClient = nil
        usedStoredCredentials = false
        viewModel.errorBanner = nil
        viewModel.isConnected = false
        viewModel.statusText = "Reconnecting…"
        connectClient()
    }

    private func connectClient() {
        let profile = viewModel.profile
        viewModel.statusText = "Connecting to \(profile.address):\(profile.port)…"

        let client = RFBClient(host: profile.address, port: profile.port) { [weak self] needsUsername in
            self?.resolveCredentials(profile: profile, needsUsername: needsUsername)
        }
        client.delegate = self
        self.rfbClient = client
        client.connect()
    }

    // Called synchronously from the RFB client's network thread.
    nonisolated private func resolveCredentials(profile: HostProfile, needsUsername: Bool) -> RFBCredentials? {
        let account = "\(profile.id):\(profile.port)"
        credLock.lock()
        let alreadyTriedStored = usedStoredCredentials
        credLock.unlock()
        if !alreadyTriedStored, !storedCredentialRejected, let savedPass = KeychainStore.loadPassword(account: account) {
            let savedUser = profile.username.isEmpty ? NSUserName() : profile.username
            if !needsUsername || !savedUser.isEmpty {
                credLock.lock()
                usedStoredCredentials = true
                credLock.unlock()
                return RFBCredentials(username: savedUser, password: savedPass)
            }
        }

        final class CredBox: @unchecked Sendable {
            var value: RFBCredentials?
        }
        let resultBox = CredBox()
        let sem = DispatchSemaphore(value: 0)
        DispatchQueue.main.async { [weak self] in
            guard let self, let window = self.window else {
                sem.signal()
                return
            }
            self.promptForCredentials(
                on: window,
                needsUsername: needsUsername,
                defaultUsername: profile.username.isEmpty ? NSUserName() : profile.username
            ) { creds in
                resultBox.value = creds
                sem.signal()
            }
        }
        sem.wait()
        return resultBox.value
    }

    @MainActor
    private func promptForCredentials(
        on window: NSWindow,
        needsUsername: Bool,
        defaultUsername: String,
        completion: @escaping (RFBCredentials?) -> Void
    ) {
        let alert = NSAlert()
        alert.messageText = "Authenticate to \(viewModel.profile.displayName)"
        alert.informativeText = needsUsername
            ? "Enter the username and password for \(viewModel.profile.address):\(viewModel.profile.port)."
            : "Enter the VNC password for \(viewModel.profile.address):\(viewModel.profile.port)."
        alert.addButton(withTitle: "Connect")
        alert.addButton(withTitle: "Cancel")

        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 8
        stack.frame = NSRect(x: 0, y: 0, width: 280, height: needsUsername ? 94 : 62)

        let userField = NSTextField(string: defaultUsername)
        userField.placeholderString = "Username"
        userField.frame = NSRect(x: 0, y: 0, width: 280, height: 24)

        let passField = NSSecureTextField()
        passField.placeholderString = "Password"
        passField.frame = NSRect(x: 0, y: 0, width: 280, height: 24)

        let rememberCheck = NSButton(checkboxWithTitle: "Remember password in Keychain", target: nil, action: nil)
        rememberCheck.state = .on

        if needsUsername {
            stack.addArrangedSubview(userField)
        }
        stack.addArrangedSubview(passField)
        stack.addArrangedSubview(rememberCheck)
        alert.accessoryView = stack
        alert.window.appearance = TSTheme.darkAppearance
        alert.window.initialFirstResponder = passField

        alert.beginSheetModal(for: window) { [weak self] response in
            guard response == .alertFirstButtonReturn else {
                completion(nil)
                return
            }
            let username = needsUsername ? userField.stringValue.trimmingCharacters(in: .whitespaces) : ""
            let password = passField.stringValue
            if let self {
                if needsUsername && !username.isEmpty {
                    self.viewModel.profile.username = username
                    HostSettingsStore.shared.save(self.viewModel.profile)
                }
                let account = "\(self.viewModel.profile.id):\(self.viewModel.profile.port)"
                if rememberCheck.state == .on {
                    KeychainStore.savePassword(password, account: account)
                } else {
                    KeychainStore.deletePassword(account: account)
                }
            }
            completion(RFBCredentials(username: username, password: password))
        }
    }

    // MARK: - Clipboard

    private func startClipboardPolling() {
        clipboardTimer?.invalidate()
        clipboardTimer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.checkLocalPasteboard()
            }
        }
    }

    @MainActor
    private func checkLocalPasteboard() {
        guard viewModel.isConnected, viewModel.profile.autoClipboard else { return }
        let pb = NSPasteboard.general
        guard pb.changeCount != lastPasteboardCount else { return }
        lastPasteboardCount = pb.changeCount
        guard let text = pb.string(forType: .string), !text.isEmpty else { return }
        if text == lastSentClipboardText { return }
        lastSentClipboardText = text
        rfbClient?.sendClientClipboard(text)
        viewModel.clipboardNote = "Sent ↑"
    }

    @MainActor
    private func pushLocalClipboard(force: Bool) {
        guard viewModel.isConnected else { return }
        let pb = NSPasteboard.general
        lastPasteboardCount = pb.changeCount
        guard let text = pb.string(forType: .string), !text.isEmpty else { return }
        if !force && text == lastSentClipboardText { return }
        lastSentClipboardText = text
        rfbClient?.sendClientClipboard(text)
        viewModel.clipboardNote = "Sent ↑"
    }

    // MARK: - RFBClientDelegate

    public func rfbDidConnect(desktopName: String, width: Int, height: Int) {
        viewModel.isConnected = true
        viewModel.errorBanner = nil
        viewModel.statusText = "Connected"
        viewModel.resolutionText = "\(width)×\(height)"
        window?.title = "\(viewModel.profile.displayName) (\(desktopName)) — TailScreen"
        updateCanvasSize(width: width, height: height)
        refocusCanvas()
        reconnectAttempts = 0
        storedCredentialRejected = false
        if viewModel.profile.autoClipboard {
            pushLocalClipboard(force: true)
        } else {
            viewModel.clipboardNote = "Clipboard off"
        }
        updateSystemKeyCapture()
    }

    public func rfbDidUpdateFramebuffer(_ image: CGImage, width: Int, height: Int) {
        viewModel.resolutionText = "\(width)×\(height)"
        canvasView.updateFramebuffer(image, width: width, height: height)
        updateCanvasSize(width: width, height: height)
    }

    public func rfbDidReceiveServerClipboard(_ text: String) {
        guard viewModel.profile.autoClipboard else { return }
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(text, forType: .string)
        lastPasteboardCount = pb.changeCount
        lastSentClipboardText = text
        viewModel.clipboardNote = "Synced ↓"
    }

    public func rfbDidUpdateCursor(_ image: CGImage, hotX: Int, hotY: Int) {
        let size = NSSize(width: image.width, height: image.height)
        let nsImg = NSImage(cgImage: image, size: size)
        let hot = NSPoint(x: max(0, min(image.width - 1, hotX)), y: max(0, min(image.height - 1, hotY)))
        canvasView.updateCursor(NSCursor(image: nsImg, hotSpot: hot))
    }

    public func rfbDidDisconnect(error: Error?) {
        viewModel.isConnected = false
        canvasView.releaseAllKeys()
        updateSystemKeyCapture()
        guard let error else {
            viewModel.statusText = "Disconnected"
            return
        }
        viewModel.statusText = "Disconnected"
        viewModel.errorBanner = error.localizedDescription
        if case RFBError.authenticationFailed = error {
            // Do NOT delete the saved password: auth can fail because the
            // server crashed mid-handshake (wayvnc/neatvnc RA2), not because
            // the password is wrong. Skip the stored credential on the next
            // attempt so the user is prompted; a successful manual entry
            // overwrites the Keychain item in place.
            storedCredentialRejected = true
            // Auto-retry instead of forcing manual Reconnect clicks: the
            // retry prompts for credentials (stored one is now skipped).
            // Cap attempts so a genuinely wrong password cannot loop the
            // prompt forever; the banner stays up after the last attempt.
            scheduleReconnect(maxAttempts: 3)
            return
        }
        // Transient failures (server restart, network drop): retry with
        // backoff instead of making the user hammer Reconnect.
        scheduleReconnect(maxAttempts: 5)
    }

    private func scheduleReconnect(maxAttempts: Int) {
        guard !isClosed, reconnectAttempts < maxAttempts else { return }
        reconnectAttempts += 1
        let delay = min(16.0, pow(2.0, Double(reconnectAttempts)))
        viewModel.statusText = "Reconnecting in \(Int(delay))s… (attempt \(reconnectAttempts)/\(maxAttempts))"
        let work = DispatchWorkItem { [weak self] in
            guard let self, !self.isClosed, !self.viewModel.isConnected else { return }
            self.rfbClient?.disconnect()
            self.rfbClient = nil
            self.usedStoredCredentials = false
            self.connectClient()
        }
        pendingReconnect = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    // MARK: - Window Sizing & Focus

    private var lastRemoteSize = NSSize(width: 1280, height: 800)

    private func updateCanvasSize(width: Int, height: Int) {
        let newSize = NSSize(width: width, height: height)
        if newSize != lastRemoteSize {
            lastRemoteSize = newSize
            updateCanvasSizeForFitMode()
        }
    }

    private func updateCanvasSizeForFitMode() {
        if viewModel.profile.fitToWindow {
            canvasView.autoresizingMask = [.width, .height]
            canvasView.frame = scrollView.contentView.bounds
        } else {
            canvasView.autoresizingMask = []
            canvasView.frame = NSRect(origin: .zero, size: lastRemoteSize)
        }
    }

    public func windowDidResize(_ notification: Notification) {
        if viewModel.profile.fitToWindow {
            canvasView.frame = scrollView.contentView.bounds
        }
    }

    public func windowDidBecomeKey(_ notification: Notification) {
        refocusCanvas()
        updateSystemKeyCapture()
    }

    public func windowDidResignKey(_ notification: Notification) {
        canvasView.releaseAllKeys()
        SystemKeyInterceptor.shared.onInterceptedEvent = nil
    }

    public func windowWillClose(_ notification: Notification) {
        guard !isClosed else { return }
        isClosed = true
        clipboardTimer?.invalidate()
        clipboardTimer = nil
        pendingReconnect?.cancel()
        pendingReconnect = nil
        canvasView.releaseAllKeys()
        SystemKeyInterceptor.shared.onInterceptedEvent = nil
        rfbClient?.disconnect()
        rfbClient = nil
        onWindowClosed?()
    }

    private func updateSystemKeyCapture() {
        guard !isClosed,
              let window,
              window.isKeyWindow,
              viewModel.isConnected,
              viewModel.profile.captureSystemKeys else {
            if SystemKeyInterceptor.shared.onInterceptedEvent != nil {
                SystemKeyInterceptor.shared.onInterceptedEvent = nil
            }
            return
        }

        if SystemKeyInterceptor.shared.startIfPermitted(prompt: false) {
            SystemKeyInterceptor.shared.onInterceptedEvent = { [weak self] event in
                guard let self, let win = self.window, win.isKeyWindow else { return false }
                return self.canvasView.forwardKeyEvent(event)
            }
        } else {
            SystemKeyInterceptor.shared.onInterceptedEvent = nil
        }
    }
}

// MARK: - Session toolbar (AppKit; replaces the SwiftUI original)

@MainActor
final class SessionToolbarView: NSView {
    private let viewModel: SessionViewModel
    private let onKeyModeChanged: (KeyMode) -> Void
    private let onToggleAutoClipboard: (Bool) -> Void
    private let onSendClipboard: () -> Void
    private let onToggleCaptureSystemKeys: (Bool) -> Void
    private let onToggleFitToWindow: (Bool) -> Void
    private let onToggleFullScreen: () -> Void
    private let onReconnect: () -> Void
    private let onDismissBanner: () -> Void

    private let dotView = NSView()
    private let nameLabel = NSTextField(labelWithString: "")
    private let resolutionLabel = NSTextField(labelWithString: "")
    private let keyModePopup = NSPopUpButton()
    private let clipboardToggle = NSButton(title: "Clipboard", target: nil, action: nil)
    private let pushClipButton = NSButton(title: "Push Clip", target: nil, action: nil)
    private let clipboardNoteLabel = NSTextField(labelWithString: "")
    private let captureToggle = NSButton(title: "Capture Cmd+Tab/Space", target: nil, action: nil)
    private let fitToggle = NSButton(title: "Fit", target: nil, action: nil)
    private let bannerView = NSView()
    private let bannerLabel = NSTextField(labelWithString: "")

    init(
        viewModel: SessionViewModel,
        onKeyModeChanged: @escaping (KeyMode) -> Void,
        onToggleAutoClipboard: @escaping (Bool) -> Void,
        onSendClipboard: @escaping () -> Void,
        onToggleCaptureSystemKeys: @escaping (Bool) -> Void,
        onToggleFitToWindow: @escaping (Bool) -> Void,
        onToggleFullScreen: @escaping () -> Void,
        onReconnect: @escaping () -> Void,
        onDismissBanner: @escaping () -> Void
    ) {
        self.viewModel = viewModel
        self.onKeyModeChanged = onKeyModeChanged
        self.onToggleAutoClipboard = onToggleAutoClipboard
        self.onSendClipboard = onSendClipboard
        self.onToggleCaptureSystemKeys = onToggleCaptureSystemKeys
        self.onToggleFitToWindow = onToggleFitToWindow
        self.onToggleFullScreen = onToggleFullScreen
        self.onReconnect = onReconnect
        self.onDismissBanner = onDismissBanner
        super.init(frame: .zero)
        buildLayout()
        refresh()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    private func toggleButton(_ button: NSButton, action: Selector) {
        button.setButtonType(.pushOnPushOff)
        TSTheme.stylePillButton(button)
        button.controlSize = .small
        button.target = self
        button.action = action
    }

    private func buildLayout() {
        wantsLayer = true
        layer?.backgroundColor = TSTheme.sidebar.cgColor
        let hairline = ThemedBackgroundView()
        hairline.fillColor = .clear
        hairline.edge = .minY
        hairline.translatesAutoresizingMaskIntoConstraints = false
        addSubview(hairline)
        NSLayoutConstraint.activate([
            hairline.leadingAnchor.constraint(equalTo: leadingAnchor),
            hairline.trailingAnchor.constraint(equalTo: trailingAnchor),
            hairline.bottomAnchor.constraint(equalTo: bottomAnchor),
            hairline.heightAnchor.constraint(equalToConstant: 1)
        ])

        dotView.wantsLayer = true
        dotView.layer?.cornerRadius = 4.5
        dotView.widthAnchor.constraint(equalToConstant: 9).isActive = true
        dotView.heightAnchor.constraint(equalToConstant: 9).isActive = true

        nameLabel.font = .systemFont(ofSize: 13, weight: .semibold)
        nameLabel.textColor = TSTheme.primaryText
        nameLabel.lineBreakMode = .byTruncatingTail
        resolutionLabel.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular)
        resolutionLabel.textColor = TSTheme.secondaryText

        keyModePopup.removeAllItems()
        keyModePopup.addItems(withTitles: KeyMode.allCases.map(\.shortTitle))
        keyModePopup.controlSize = .small
        keyModePopup.target = self
        keyModePopup.action = #selector(keyModeChanged)
        keyModePopup.widthAnchor.constraint(lessThanOrEqualToConstant: 230).isActive = true

        toggleButton(clipboardToggle, action: #selector(clipboardToggled))
        clipboardToggle.image = NSImage(systemSymbolName: "doc.on.clipboard", accessibilityDescription: nil)
        clipboardToggle.imagePosition = .imageLeading

        TSTheme.stylePillButton(pushClipButton)
        pushClipButton.controlSize = .small
        pushClipButton.target = self
        pushClipButton.action = #selector(pushClipClicked)

        clipboardNoteLabel.font = .systemFont(ofSize: 10)
        clipboardNoteLabel.textColor = TSTheme.secondaryText

        toggleButton(captureToggle, action: #selector(captureToggled))
        captureToggle.toolTip = "Intercept macOS Cmd+Tab, Cmd+Space, Cmd+Q, Cmd+H and send them to the remote machine (requires Accessibility permission)."
        toggleButton(fitToggle, action: #selector(fitToggled))

        let fullScreenButton = NSButton()
        fullScreenButton.image = NSImage(systemSymbolName: "arrow.up.left.and.arrow.down.right", accessibilityDescription: "Full Screen")
        fullScreenButton.controlSize = .small
        fullScreenButton.target = self
        fullScreenButton.action = #selector(fullScreenClicked)
        fullScreenButton.toolTip = "Toggle Full Screen (Ctrl+Cmd+F)"

        let reconnectButton = NSButton(title: "Reconnect", target: self, action: #selector(reconnectClicked))
        TSTheme.stylePillButton(reconnectButton)
        reconnectButton.controlSize = .small

        let spacer = NSView()
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)

        let bar = NSStackView(views: [
            dotView, nameLabel, resolutionLabel, spacer,
            keyModePopup, clipboardToggle, pushClipButton, clipboardNoteLabel,
            captureToggle, fitToggle, fullScreenButton, reconnectButton
        ])
        bar.orientation = .horizontal
        bar.spacing = 10
        bar.alignment = .centerY
        bar.edgeInsets = NSEdgeInsets(top: 9, left: 14, bottom: 9, right: 14)
        bar.translatesAutoresizingMaskIntoConstraints = false

        // Error banner
        bannerView.wantsLayer = true
        bannerView.layer?.backgroundColor = NSColor.systemRed.withAlphaComponent(0.18).cgColor
        bannerView.translatesAutoresizingMaskIntoConstraints = false
        bannerLabel.font = .systemFont(ofSize: 11)
        bannerLabel.lineBreakMode = .byWordWrapping
        bannerLabel.maximumNumberOfLines = 2
        let bannerReconnect = NSButton(title: "Reconnect", target: self, action: #selector(reconnectClicked))
        bannerReconnect.controlSize = .mini
        let bannerDismiss = NSButton(title: "Dismiss", target: self, action: #selector(dismissClicked))
        bannerDismiss.controlSize = .mini
        let bannerStack = NSStackView(views: [bannerLabel, bannerReconnect, bannerDismiss])
        bannerStack.orientation = .horizontal
        bannerStack.spacing = 10
        bannerStack.edgeInsets = NSEdgeInsets(top: 5, left: 12, bottom: 5, right: 12)
        bannerStack.translatesAutoresizingMaskIntoConstraints = false
        bannerView.addSubview(bannerStack)
        NSLayoutConstraint.activate([
            bannerStack.topAnchor.constraint(equalTo: bannerView.topAnchor),
            bannerStack.leadingAnchor.constraint(equalTo: bannerView.leadingAnchor),
            bannerStack.trailingAnchor.constraint(equalTo: bannerView.trailingAnchor),
            bannerStack.bottomAnchor.constraint(equalTo: bannerView.bottomAnchor)
        ])
        bannerView.isHidden = true

        addSubview(bar)
        addSubview(bannerView)
        NSLayoutConstraint.activate([
            bar.topAnchor.constraint(equalTo: topAnchor),
            bar.leadingAnchor.constraint(equalTo: leadingAnchor),
            bar.trailingAnchor.constraint(equalTo: trailingAnchor),

            bannerView.topAnchor.constraint(equalTo: bar.bottomAnchor),
            bannerView.leadingAnchor.constraint(equalTo: leadingAnchor),
            bannerView.trailingAnchor.constraint(equalTo: trailingAnchor),
            bannerView.bottomAnchor.constraint(equalTo: bottomAnchor)
        ])
    }

    func refresh() {
        dotView.layer?.backgroundColor = (viewModel.isConnected ? TSTheme.green : NSColor.systemOrange).cgColor
        nameLabel.stringValue = viewModel.profile.displayName
        resolutionLabel.stringValue = viewModel.resolutionText
        resolutionLabel.isHidden = viewModel.resolutionText.isEmpty
        if let idx = KeyMode.allCases.firstIndex(of: viewModel.profile.keyMode) {
            keyModePopup.selectItem(at: idx)
        }
        keyModePopup.toolTip = viewModel.profile.keyMode.helpText
        clipboardToggle.state = viewModel.profile.autoClipboard ? .on : .off
        pushClipButton.isEnabled = viewModel.isConnected
        clipboardNoteLabel.stringValue = viewModel.clipboardNote
        clipboardNoteLabel.isHidden = viewModel.clipboardNote.isEmpty
        captureToggle.state = viewModel.profile.captureSystemKeys ? .on : .off
        fitToggle.state = viewModel.profile.fitToWindow ? .on : .off
        fitToggle.title = viewModel.profile.fitToWindow ? "Fit" : "1:1"
        if let banner = viewModel.errorBanner {
            bannerLabel.stringValue = banner
            bannerView.isHidden = false
        } else {
            bannerView.isHidden = true
        }
    }

    @objc private func keyModeChanged() {
        let idx = keyModePopup.indexOfSelectedItem
        guard idx >= 0, idx < KeyMode.allCases.count else { return }
        onKeyModeChanged(KeyMode.allCases[idx])
    }

    @objc private func clipboardToggled() { onToggleAutoClipboard(clipboardToggle.state == .on) }
    @objc private func pushClipClicked() { onSendClipboard() }
    @objc private func captureToggled() { onToggleCaptureSystemKeys(captureToggle.state == .on) }
    @objc private func fitToggled() { onToggleFitToWindow(fitToggle.state == .on) }
    @objc private func fullScreenClicked() { onToggleFullScreen() }
    @objc private func reconnectClicked() { onReconnect() }
    @objc private func dismissClicked() { onDismissBanner() }
}
