import AppKit
import TailScreenCore

// AppKit rewrite of the original SwiftUI browser (SwiftUI macros require Xcode;
// this Mac has Command Line Tools only). Same view model logic and UX.

public struct DeviceRowModel: Identifiable, Sendable {
    public let id: String
    public let peer: TailscalePeer?
    public var profile: HostProfile
    public var online: Bool
    public var os: String
    public var dnsName: String
    public var vncReachable: Bool?

    public var isCustom: Bool { peer == nil }
}

@MainActor
public final class BrowserViewModel {
    public var rows: [DeviceRowModel] = [] { didSet { onChange?() } }
    public var searchText: String = "" { didSet { onChange?() } }
    public var onlineOnly: Bool = false { didSet { onChange?() } }
    public var vncOnly: Bool = false { didSet { onChange?() } }
    public var isLoading: Bool = false { didSet { onChange?() } }
    public var errorMessage: String? { didSet { onChange?() } }

    public var onChange: (() -> Void)?

    public init() {}

    public var filteredRows: [DeviceRowModel] {
        rows.filter { row in
            if onlineOnly && !row.online { return false }
            if vncOnly && row.vncReachable != true { return false }
            let q = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if q.isEmpty { return true }
            return row.profile.displayName.lowercased().contains(q)
                || row.profile.address.lowercased().contains(q)
                || row.dnsName.lowercased().contains(q)
                || row.os.lowercased().contains(q)
        }
    }

    public func refresh() {
        guard !isLoading else { return }
        isLoading = true
        errorMessage = nil

        Task {
            do {
                let peers = try await TailscaleService.fetchPeers()
                let saved = HostSettingsStore.shared.allProfiles()

                var newRows: [DeviceRowModel] = peers.map { peer in
                    let existing = saved[peer.id]
                    let profile = existing ?? HostProfile(
                        id: peer.id,
                        displayName: peer.displayName,
                        address: peer.bestAddress,
                        port: 5900,
                        username: "",
                        keyMode: HostSettingsStore.defaultKeyMode(forOS: peer.os),
                        autoClipboard: true,
                        captureSystemKeys: true,
                        fitToWindow: true,
                        isCustom: false
                    )
                    return DeviceRowModel(
                        id: peer.id,
                        peer: peer,
                        profile: profile,
                        online: peer.online,
                        os: peer.os,
                        dnsName: peer.dnsName,
                        vncReachable: nil
                    )
                }

                let peerIDs = Set(peers.map(\.id))
                for (_, prof) in saved where prof.isCustom && !peerIDs.contains(prof.id) {
                    newRows.append(DeviceRowModel(
                        id: prof.id,
                        peer: nil,
                        profile: prof,
                        online: true,
                        os: "custom",
                        dnsName: prof.address,
                        vncReachable: nil
                    ))
                }

                self.rows = newRows
                self.isLoading = false
                await self.probeVNCReachability()
            } catch {
                self.errorMessage = error.localizedDescription
                self.isLoading = false
            }
        }
    }

    private func probeVNCReachability() async {
        let snapshot = rows
        await withTaskGroup(of: (String, Bool).self) { group in
            for row in snapshot where row.online {
                let id = row.id
                let addr = row.profile.address
                let port = row.profile.port
                group.addTask {
                    let ok = await TailscaleService.probeTCP(host: addr, port: port, timeout: 0.75)
                    return (id, ok)
                }
            }
            for await (id, ok) in group {
                if let idx = self.rows.firstIndex(where: { $0.id == id }) {
                    self.rows[idx].vncReachable = ok
                }
            }
        }
    }

    public func updateProfile(_ profile: HostProfile) {
        HostSettingsStore.shared.save(profile)
        if let idx = rows.firstIndex(where: { $0.id == profile.id }) {
            rows[idx].profile = profile
        } else {
            rows.append(DeviceRowModel(
                id: profile.id,
                peer: nil,
                profile: profile,
                online: true,
                os: "custom",
                dnsName: profile.address,
                vncReachable: nil
            ))
        }
        Task {
            let ok = await TailscaleService.probeTCP(host: profile.address, port: profile.port, timeout: 0.75)
            if let idx = self.rows.firstIndex(where: { $0.id == profile.id }) {
                self.rows[idx].vncReachable = ok
            }
        }
    }

    public func removeCustom(id: String) {
        HostSettingsStore.shared.removeCustomProfile(id: id)
        rows.removeAll { $0.id == id && $0.isCustom }
    }
}

// MARK: - Browser view controller
// Tailscale-app layout: dark sidebar with nav filters, device cards on the right.

@MainActor
public final class BrowserViewController: NSViewController, NSTableViewDataSource, NSTableViewDelegate, NSSearchFieldDelegate {
    private enum NavFilter: Int, CaseIterable {
        case devices, online, vncReady
        var title: String {
            switch self {
            case .devices: return "Devices"
            case .online: return "Online"
            case .vncReady: return "VNC Ready"
            }
        }
        var symbol: String {
            // Blue line icons, like the Tailscale sidebar (Devices / Exit Nodes).
            switch self {
            case .devices: return "laptopcomputer.and.iphone"
            case .online: return "antenna.radiowaves.left.and.right"
            case .vncReady: return "bolt.horizontal.circle"
            }
        }
    }

    private let viewModel: BrowserViewModel
    private let onConnect: (HostProfile) -> Void

    private let searchField = NSSearchField()
    private let addButton = NSButton(title: "Add Host", target: nil, action: nil)
    private let refreshButton = NSButton(title: "Refresh", target: nil, action: nil)
    private let spinner = NSProgressIndicator()
    private let errorBanner = NSView()
    private let errorLabel = NSTextField(labelWithString: "")
    private let tableView = NSTableView()
    private let headerLabel = TSTheme.label("Devices", size: 20, weight: .semibold)
    private let subtitleLabel = TSTheme.label("", size: 12, color: TSTheme.secondaryText)
    private var navButtons: [NSButton] = []
    private var navFilter: NavFilter = .devices
    private var settingsController: HostSettingsWindowController?

    public init(viewModel: BrowserViewModel, onConnect: @escaping (HostProfile) -> Void) {
        self.viewModel = viewModel
        self.onConnect = onConnect
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    public override func loadView() {
        let root = ThemedBackgroundView(frame: NSRect(x: 0, y: 0, width: 920, height: 600))
        root.fillColor = TSTheme.background
        root.appearance = TSTheme.darkAppearance

        // --- Sidebar ---
        let sidebar = ThemedBackgroundView()
        sidebar.fillColor = TSTheme.sidebar
        sidebar.edge = .maxX
        sidebar.translatesAutoresizingMaskIntoConstraints = false

        let appTitle = TSTheme.label("TailScreen", size: 15, weight: .semibold)
        let appSubtitle = TSTheme.label("Tailscale VNC", size: 11, color: TSTheme.secondaryText)
        let titleStack = NSStackView(views: [appTitle, appSubtitle])
        titleStack.orientation = .vertical
        titleStack.alignment = .leading
        titleStack.spacing = 1
        titleStack.edgeInsets = NSEdgeInsets(top: 0, left: 8, bottom: 0, right: 0)

        // Sidebar rows match the Tailscale app: blue line icon, white/gray
        // text, subtle dark-gray rounded selection — no bright blue fill.
        func sidebarIcon(_ symbol: String) -> NSImage? {
            // Hierarchical blue keeps the line-icon look (a flat palette
            // color fills the symbol solid). Pad horizontally so the icon
            // sits inset from the selection rect's edge, like Tailscale's.
            let config = NSImage.SymbolConfiguration(pointSize: 15, weight: .regular)
                .applying(NSImage.SymbolConfiguration(hierarchicalColor: TSTheme.sidebarIcon))
            guard let image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?
                .withSymbolConfiguration(config) else { return nil }
            let padded = NSImage(size: NSSize(width: image.size.width + 16, height: image.size.height))
            padded.lockFocus()
            image.draw(at: NSPoint(x: 8, y: 0), from: .zero, operation: .sourceOver, fraction: 1)
            padded.unlockFocus()
            padded.isTemplate = false
            return padded
        }
        func styleSidebarRow(_ button: NSButton, title: String) {
            button.attributedTitle = NSAttributedString(
                string: "  " + title,
                attributes: [
                    .font: NSFont.systemFont(ofSize: 14, weight: .regular),
                    .foregroundColor: TSTheme.sidebarSecondaryText
                ]
            )
            button.imagePosition = .imageLeading
            button.alignment = .left
            button.isBordered = false
            button.wantsLayer = true
            button.layer?.cornerRadius = 8
        }

        navButtons = NavFilter.allCases.map { filter in
            let button = NSButton(title: filter.title, target: self, action: #selector(navClicked(_:)))
            button.tag = filter.rawValue
            button.image = sidebarIcon(filter.symbol)
            styleSidebarRow(button, title: filter.title)
            button.heightAnchor.constraint(equalToConstant: 36).isActive = true
            return button
        }

        addButton.image = sidebarIcon("plus")
        addButton.target = self
        addButton.action = #selector(addHost)
        styleSidebarRow(addButton, title: "Add Host")
        addButton.heightAnchor.constraint(equalToConstant: 32).isActive = true

        refreshButton.image = sidebarIcon("arrow.clockwise")
        refreshButton.target = self
        refreshButton.action = #selector(refreshClicked)
        styleSidebarRow(refreshButton, title: "Refresh")
        refreshButton.heightAnchor.constraint(equalToConstant: 32).isActive = true

        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.isDisplayedWhenStopped = false

        let sidebarSpacer = NSView()
        sidebarSpacer.setContentHuggingPriority(.defaultLow, for: .vertical)
        var sidebarViews: [NSView] = [titleStack]
        sidebarViews.append(contentsOf: navButtons)
        sidebarViews.append(contentsOf: [sidebarSpacer, addButton, refreshButton])
        let sidebarStack = NSStackView(views: sidebarViews)
        sidebarStack.orientation = .vertical
        sidebarStack.alignment = .leading
        sidebarStack.spacing = 4
        sidebarStack.edgeInsets = NSEdgeInsets(top: 46, left: 12, bottom: 14, right: 12)
        sidebarStack.setCustomSpacing(20, after: titleStack)
        sidebarStack.translatesAutoresizingMaskIntoConstraints = false
        sidebar.addSubview(sidebarStack)
        for button in navButtons + [addButton, refreshButton] {
            button.widthAnchor.constraint(equalTo: sidebarStack.widthAnchor, constant: -24).isActive = true
        }
        NSLayoutConstraint.activate([
            sidebarStack.topAnchor.constraint(equalTo: sidebar.topAnchor),
            sidebarStack.leadingAnchor.constraint(equalTo: sidebar.leadingAnchor),
            sidebarStack.trailingAnchor.constraint(equalTo: sidebar.trailingAnchor),
            sidebarStack.bottomAnchor.constraint(equalTo: sidebar.bottomAnchor)
        ])

        // --- Main pane ---
        searchField.placeholderString = "Search"
        searchField.delegate = self
        searchField.bezelStyle = .roundedBezel
        searchField.controlSize = .large
        searchField.translatesAutoresizingMaskIntoConstraints = false

        let headerStack = NSStackView(views: [headerLabel, subtitleLabel, spinner])
        headerStack.orientation = .horizontal
        headerStack.alignment = .centerY
        headerStack.spacing = 10

        // Error banner
        errorBanner.wantsLayer = true
        errorBanner.layer?.backgroundColor = NSColor.systemRed.withAlphaComponent(0.16).cgColor
        errorBanner.layer?.cornerRadius = 8
        errorBanner.translatesAutoresizingMaskIntoConstraints = false
        errorLabel.font = .systemFont(ofSize: 12)
        errorLabel.textColor = TSTheme.primaryText
        errorLabel.lineBreakMode = .byWordWrapping
        errorLabel.maximumNumberOfLines = 2
        let retryButton = NSButton(title: "Retry", target: self, action: #selector(refreshClicked))
        retryButton.controlSize = .small
        TSTheme.stylePillButton(retryButton)
        let errorStack = NSStackView(views: [errorLabel, retryButton])
        errorStack.orientation = .horizontal
        errorStack.spacing = 10
        errorStack.edgeInsets = NSEdgeInsets(top: 8, left: 12, bottom: 8, right: 12)
        errorStack.translatesAutoresizingMaskIntoConstraints = false
        errorBanner.addSubview(errorStack)
        NSLayoutConstraint.activate([
            errorStack.topAnchor.constraint(equalTo: errorBanner.topAnchor),
            errorStack.leadingAnchor.constraint(equalTo: errorBanner.leadingAnchor),
            errorStack.trailingAnchor.constraint(equalTo: errorBanner.trailingAnchor),
            errorStack.bottomAnchor.constraint(equalTo: errorBanner.bottomAnchor)
        ])
        errorBanner.isHidden = true

        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("device"))
        column.resizingMask = .autoresizingMask
        tableView.addTableColumn(column)
        tableView.headerView = nil
        tableView.rowHeight = 62
        tableView.dataSource = self
        tableView.delegate = self
        tableView.doubleAction = #selector(rowDoubleClicked)
        tableView.target = self
        tableView.style = .plain
        tableView.backgroundColor = .clear
        tableView.selectionHighlightStyle = .none
        tableView.intercellSpacing = NSSize(width: 0, height: 0)

        let scroll = NSScrollView()
        scroll.documentView = tableView
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.drawsBackground = false
        scroll.translatesAutoresizingMaskIntoConstraints = false

        let mainPane = NSView()
        mainPane.translatesAutoresizingMaskIntoConstraints = false
        headerStack.translatesAutoresizingMaskIntoConstraints = false
        mainPane.addSubview(headerStack)
        mainPane.addSubview(searchField)
        mainPane.addSubview(errorBanner)
        mainPane.addSubview(scroll)
        NSLayoutConstraint.activate([
            headerStack.topAnchor.constraint(equalTo: mainPane.topAnchor, constant: 40),
            headerStack.leadingAnchor.constraint(equalTo: mainPane.leadingAnchor, constant: 20),
            headerStack.trailingAnchor.constraint(lessThanOrEqualTo: mainPane.trailingAnchor, constant: -20),

            searchField.topAnchor.constraint(equalTo: headerStack.bottomAnchor, constant: 12),
            searchField.leadingAnchor.constraint(equalTo: mainPane.leadingAnchor, constant: 20),
            searchField.trailingAnchor.constraint(equalTo: mainPane.trailingAnchor, constant: -20),

            errorBanner.topAnchor.constraint(equalTo: searchField.bottomAnchor, constant: 10),
            errorBanner.leadingAnchor.constraint(equalTo: mainPane.leadingAnchor, constant: 20),
            errorBanner.trailingAnchor.constraint(equalTo: mainPane.trailingAnchor, constant: -20),

            scroll.topAnchor.constraint(equalTo: errorBanner.bottomAnchor, constant: 6),
            scroll.leadingAnchor.constraint(equalTo: mainPane.leadingAnchor, constant: 10),
            scroll.trailingAnchor.constraint(equalTo: mainPane.trailingAnchor, constant: -10),
            scroll.bottomAnchor.constraint(equalTo: mainPane.bottomAnchor, constant: -10)
        ])

        root.addSubview(sidebar)
        root.addSubview(mainPane)
        NSLayoutConstraint.activate([
            sidebar.topAnchor.constraint(equalTo: root.topAnchor),
            sidebar.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            sidebar.bottomAnchor.constraint(equalTo: root.bottomAnchor),
            sidebar.widthAnchor.constraint(equalToConstant: 216),

            mainPane.topAnchor.constraint(equalTo: root.topAnchor),
            mainPane.leadingAnchor.constraint(equalTo: sidebar.trailingAnchor),
            mainPane.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            mainPane.bottomAnchor.constraint(equalTo: root.bottomAnchor)
        ])

        view = root
        updateNavSelection()
    }

    public override func viewDidLoad() {
        super.viewDidLoad()
        viewModel.onChange = { [weak self] in self?.render() }
        render()
        if viewModel.rows.isEmpty {
            viewModel.refresh()
        }
    }

    private func render() {
        tableView.reloadData()
        refreshButton.isEnabled = !viewModel.isLoading
        if viewModel.isLoading {
            spinner.startAnimation(nil)
        } else {
            spinner.stopAnimation(nil)
        }
        let online = viewModel.rows.filter(\.online).count
        let vnc = viewModel.rows.filter { $0.vncReachable == true }.count
        subtitleLabel.stringValue = viewModel.rows.isEmpty
            ? ""
            : "\(online) online · \(vnc) VNC ready"
        if let err = viewModel.errorMessage {
            errorLabel.stringValue = err
            errorBanner.isHidden = false
        } else {
            errorBanner.isHidden = true
        }
    }

    private func updateNavSelection() {
        for button in navButtons {
            guard let filter = NavFilter(rawValue: button.tag) else { continue }
            let selected = filter == navFilter
            // Tailscale sidebar: subtle dark-gray rounded rect when selected,
            // white text; unselected rows are plain with light-gray text.
            // The blue line icon stays blue either way (palette-tinted image,
            // so don't set contentTintColor — it would tint text and icon).
            button.layer?.backgroundColor = selected
                ? TSTheme.sidebarSelection.cgColor
                : NSColor.clear.cgColor
            button.attributedTitle = NSAttributedString(
                string: "  " + filter.title,
                attributes: [
                    .font: NSFont.systemFont(ofSize: 14, weight: selected ? .medium : .regular),
                    .foregroundColor: selected ? TSTheme.sidebarText : TSTheme.sidebarSecondaryText
                ]
            )
        }
        headerLabel.stringValue = navFilter.title
    }

    // MARK: Actions

    @objc private func navClicked(_ sender: NSButton) {
        guard let filter = NavFilter(rawValue: sender.tag) else { return }
        navFilter = filter
        viewModel.onlineOnly = filter == .online
        viewModel.vncOnly = filter == .vncReady
        updateNavSelection()
    }

    @objc private func refreshClicked() {
        viewModel.refresh()
    }

    @objc private func addHost() {
        let profile = HostProfile(
            id: "custom-\(UUID().uuidString)",
            displayName: "",
            address: "",
            port: 5900,
            username: "",
            keyMode: .hybrid,
            isCustom: true
        )
        presentSettings(profile: profile, isNewCustom: true)
    }

    @objc private func rowDoubleClicked() {
        let row = tableView.clickedRow
        let rows = viewModel.filteredRows
        guard row >= 0, row < rows.count, rows[row].online else { return }
        onConnect(rows[row].profile)
    }

    private func presentSettings(profile: HostProfile, isNewCustom: Bool) {
        guard let window = view.window else { return }
        let controller = HostSettingsWindowController(
            profile: profile,
            isNewCustom: isNewCustom,
            onSave: { [weak self] updated in
                self?.viewModel.updateProfile(updated)
                self?.dismissSettings()
            },
            onDelete: (!isNewCustom && profile.isCustom) ? { [weak self] in
                self?.viewModel.removeCustom(id: profile.id)
                self?.dismissSettings()
            } : nil,
            onCancel: { [weak self] in self?.dismissSettings() }
        )
        settingsController = controller
        if let sheet = controller.window {
            window.beginSheet(sheet)
        }
    }

    private func dismissSettings() {
        if let sheet = settingsController?.window, let parent = sheet.sheetParent {
            parent.endSheet(sheet)
        }
        settingsController = nil
    }

    public func controlTextDidChange(_ obj: Notification) {
        viewModel.searchText = searchField.stringValue
    }

    // MARK: NSTableView

    public func numberOfRows(in tableView: NSTableView) -> Int {
        viewModel.filteredRows.count
    }

    public func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? {
        CardRowView()
    }

    public func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let rows = viewModel.filteredRows
        guard row < rows.count else { return nil }
        let cellID = NSUserInterfaceItemIdentifier("DeviceCell")
        let cell = (tableView.makeView(withIdentifier: cellID, owner: self) as? DeviceCellView) ?? DeviceCellView()
        cell.identifier = cellID
        cell.configure(
            row: rows[row],
            onSettings: { [weak self] profile in
                self?.presentSettings(profile: profile, isNewCustom: false)
            },
            onConnect: { [weak self] profile in
                self?.onConnect(profile)
            }
        )
        return cell
    }
}

// MARK: - Device cell

@MainActor
final class DeviceCellView: NSTableCellView {
    private let iconView = NSImageView()
    private let dotView = NSView()
    private let nameLabel = NSTextField(labelWithString: "")
    private let detailLabel = NSTextField(labelWithString: "")
    private let keyModeLabel = NSTextField(labelWithString: "")
    private let settingsButton = NSButton()
    private let connectButton = NSButton(title: "Connect", target: nil, action: nil)
    private var profile: HostProfile?
    private var onSettings: ((HostProfile) -> Void)?
    private var onConnect: ((HostProfile) -> Void)?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)

        iconView.translatesAutoresizingMaskIntoConstraints = false
        dotView.wantsLayer = true
        dotView.layer?.cornerRadius = 4.5
        dotView.translatesAutoresizingMaskIntoConstraints = false

        nameLabel.font = .systemFont(ofSize: 14, weight: .semibold)
        nameLabel.lineBreakMode = .byTruncatingTail
        detailLabel.font = .monospacedSystemFont(ofSize: 11, weight: .regular)
        detailLabel.textColor = TSTheme.secondaryText
        detailLabel.lineBreakMode = .byTruncatingTail
        keyModeLabel.font = .systemFont(ofSize: 11)
        keyModeLabel.textColor = TSTheme.secondaryText
        keyModeLabel.alignment = .right
        keyModeLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        connectButton.widthAnchor.constraint(equalToConstant: 86).isActive = true
        connectButton.setContentCompressionResistancePriority(.required, for: .horizontal)

        settingsButton.image = NSImage(systemSymbolName: "slider.horizontal.3", accessibilityDescription: "Host settings")
        settingsButton.isBordered = false
        settingsButton.contentTintColor = TSTheme.secondaryText
        settingsButton.toolTip = "Configure host port, key mode, and saved credentials"
        settingsButton.target = self
        settingsButton.action = #selector(settingsClicked)

        TSTheme.stylePillButton(connectButton)
        connectButton.keyEquivalent = ""
        connectButton.target = self
        connectButton.action = #selector(connectClicked)

        let textStack = NSStackView(views: [nameLabel, detailLabel])
        textStack.orientation = .vertical
        textStack.alignment = .leading
        textStack.spacing = 2
        textStack.translatesAutoresizingMaskIntoConstraints = false

        addSubview(iconView)
        addSubview(dotView)
        addSubview(textStack)
        addSubview(keyModeLabel)
        addSubview(settingsButton)
        addSubview(connectButton)

        for v in [keyModeLabel, settingsButton, connectButton] {
            v.translatesAutoresizingMaskIntoConstraints = false
        }

        NSLayoutConstraint.activate([
            iconView.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 22),
            iconView.centerYAnchor.constraint(equalTo: centerYAnchor),
            iconView.widthAnchor.constraint(equalToConstant: 30),
            iconView.heightAnchor.constraint(equalToConstant: 30),

            dotView.widthAnchor.constraint(equalToConstant: 9),
            dotView.heightAnchor.constraint(equalToConstant: 9),
            dotView.trailingAnchor.constraint(equalTo: iconView.trailingAnchor),
            dotView.bottomAnchor.constraint(equalTo: iconView.bottomAnchor),

            textStack.leadingAnchor.constraint(equalTo: iconView.trailingAnchor, constant: 12),
            textStack.centerYAnchor.constraint(equalTo: centerYAnchor),

            keyModeLabel.leadingAnchor.constraint(greaterThanOrEqualTo: textStack.trailingAnchor, constant: 12),
            keyModeLabel.centerYAnchor.constraint(equalTo: centerYAnchor),

            settingsButton.leadingAnchor.constraint(equalTo: keyModeLabel.trailingAnchor, constant: 10),
            settingsButton.centerYAnchor.constraint(equalTo: centerYAnchor),
            settingsButton.widthAnchor.constraint(equalToConstant: 28),

            connectButton.leadingAnchor.constraint(equalTo: settingsButton.trailingAnchor, constant: 8),
            connectButton.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -22),
            connectButton.centerYAnchor.constraint(equalTo: centerYAnchor)
        ])
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func configure(row: DeviceRowModel, onSettings: @escaping (HostProfile) -> Void, onConnect: @escaping (HostProfile) -> Void) {
        profile = row.profile
        self.onSettings = onSettings
        self.onConnect = onConnect

        iconView.image = NSImage(systemSymbolName: Self.iconName(for: row.os), accessibilityDescription: nil)
        iconView.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 22, weight: .regular)
        iconView.contentTintColor = row.online ? TSTheme.primaryText : TSTheme.tertiaryText
        dotView.layer?.backgroundColor = (row.online ? TSTheme.green : NSColor.systemGray.withAlphaComponent(0.5)).cgColor

        var name = row.profile.displayName
        if !row.os.isEmpty && row.os != "custom" {
            name += "  ·  \(row.os)"
        }
        if row.vncReachable == true {
            name += "  ·  VNC :\(row.profile.port)"
        }
        nameLabel.stringValue = name
        nameLabel.textColor = row.online ? TSTheme.primaryText : TSTheme.secondaryText

        var detail = "\(row.profile.address):\(row.profile.port)"
        if !row.dnsName.isEmpty && row.dnsName != row.profile.address {
            detail += "   \(row.dnsName)"
        }
        detailLabel.stringValue = detail

        keyModeLabel.stringValue = row.profile.keyMode.shortTitle
        connectButton.isEnabled = row.online
    }

    override var backgroundStyle: NSView.BackgroundStyle {
        didSet {
            let emphasized = backgroundStyle == .emphasized
            nameLabel.textColor = emphasized ? .white : TSTheme.primaryText
            detailLabel.textColor = emphasized ? NSColor(calibratedWhite: 1, alpha: 0.75) : TSTheme.secondaryText
            keyModeLabel.textColor = emphasized ? NSColor(calibratedWhite: 1, alpha: 0.75) : TSTheme.secondaryText
            iconView.contentTintColor = emphasized ? .white : TSTheme.primaryText
            settingsButton.contentTintColor = emphasized ? .white : TSTheme.secondaryText
        }
    }

    @objc private func settingsClicked() {
        if let profile { onSettings?(profile) }
    }

    @objc private func connectClicked() {
        if let profile { onConnect?(profile) }
    }

    private static func iconName(for os: String) -> String {
        switch os.lowercased() {
        case "linux": return "server.rack"
        case "macos", "darwin": return "desktopcomputer"
        case "ios": return "iphone"
        default: return "network"
        }
    }
}

// MARK: - Host settings sheet

@MainActor
final class HostSettingsWindowController: NSWindowController {
    private var profile: HostProfile
    private let isNewCustom: Bool
    private let onSave: (HostProfile) -> Void
    private let onDelete: (() -> Void)?
    private let onCancel: () -> Void

    private let nameField = NSTextField()
    private let addressField = NSTextField()
    private let portField = NSTextField()
    private let usernameField = NSTextField()
    private let keyModePopup = NSPopUpButton()
    private let keyModeHelp = NSTextField(labelWithString: "")
    private let clipboardCheck = NSButton(checkboxWithTitle: "Auto-sync Clipboard", target: nil, action: nil)
    private let captureCheck = NSButton(checkboxWithTitle: "Capture Cmd+Tab / Cmd+Space (requires Accessibility)", target: nil, action: nil)
    private let fitCheck = NSButton(checkboxWithTitle: "Fit Screen to Window", target: nil, action: nil)
    private let saveButton = NSButton(title: "Save", target: nil, action: nil)

    init(
        profile: HostProfile,
        isNewCustom: Bool,
        onSave: @escaping (HostProfile) -> Void,
        onDelete: (() -> Void)?,
        onCancel: @escaping () -> Void
    ) {
        self.profile = profile
        self.isNewCustom = isNewCustom
        self.onSave = onSave
        self.onDelete = onDelete
        self.onCancel = onCancel

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 500, height: 420),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        window.title = isNewCustom ? "Add Custom VNC Host" : "Host Settings — \(profile.displayName)"
        window.appearance = TSTheme.darkAppearance
        window.backgroundColor = TSTheme.panel
        super.init(window: window)
        buildLayout()
        populate()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    private func labeledRow(_ title: String, _ field: NSView) -> NSStackView {
        let label = NSTextField(labelWithString: title)
        label.font = .systemFont(ofSize: 12)
        label.alignment = .right
        label.widthAnchor.constraint(equalToConstant: 150).isActive = true
        field.setContentHuggingPriority(.defaultLow, for: .horizontal)
        let row = NSStackView(views: [label, field])
        row.orientation = .horizontal
        row.spacing = 10
        row.alignment = .centerY
        return row
    }

    private func buildLayout() {
        guard let window else { return }
        let root = NSView()
        window.contentView = root

        let title = NSTextField(labelWithString: isNewCustom ? "Add Custom VNC Host" : "Host Settings — \(profile.displayName)")
        title.font = .systemFont(ofSize: 16, weight: .semibold)
        title.textColor = TSTheme.primaryText

        var rows: [NSView] = [title]
        if isNewCustom || profile.isCustom {
            nameField.placeholderString = "Name"
            addressField.placeholderString = "Host / IP"
            addressField.delegate = self
            rows.append(labeledRow("Name", nameField))
            rows.append(labeledRow("Host / IP", addressField))
        }
        rows.append(labeledRow("VNC Port", portField))
        usernameField.placeholderString = "optional"
        rows.append(labeledRow("Default Username", usernameField))

        keyModePopup.removeAllItems()
        keyModePopup.addItems(withTitles: KeyMode.allCases.map(\.shortTitle))
        keyModePopup.target = self
        keyModePopup.action = #selector(keyModeChanged)
        rows.append(labeledRow("Command Key Mode", keyModePopup))

        keyModeHelp.font = .systemFont(ofSize: 11)
        keyModeHelp.textColor = TSTheme.secondaryText
        keyModeHelp.lineBreakMode = .byWordWrapping
        keyModeHelp.maximumNumberOfLines = 3
        rows.append(keyModeHelp)

        rows.append(clipboardCheck)
        rows.append(captureCheck)
        rows.append(fitCheck)

        // Buttons
        let clearButton = NSButton(title: "Clear Saved Password", target: self, action: #selector(clearPassword))
        clearButton.isHidden = isNewCustom
        let deleteButton = NSButton(title: "Delete", target: self, action: #selector(deleteClicked))
        deleteButton.contentTintColor = .systemRed
        deleteButton.isHidden = onDelete == nil
        let cancelButton = NSButton(title: "Cancel", target: self, action: #selector(cancelClicked))
        saveButton.target = self
        saveButton.action = #selector(saveClicked)
        saveButton.keyEquivalent = "\r"

        let spacer = NSView()
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        let buttonRow = NSStackView(views: [clearButton, deleteButton, spacer, cancelButton, saveButton])
        buttonRow.orientation = .horizontal
        buttonRow.spacing = 10
        rows.append(buttonRow)

        let stack = NSStackView(views: rows)
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 12
        stack.edgeInsets = NSEdgeInsets(top: 18, left: 18, bottom: 18, right: 18)
        stack.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: root.topAnchor),
            stack.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            stack.bottomAnchor.constraint(equalTo: root.bottomAnchor)
        ])
        for row in rows {
            row.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -36).isActive = true
        }
    }

    private func populate() {
        nameField.stringValue = profile.displayName
        addressField.stringValue = profile.address
        portField.stringValue = String(profile.port)
        usernameField.stringValue = profile.username
        if let idx = KeyMode.allCases.firstIndex(of: profile.keyMode) {
            keyModePopup.selectItem(at: idx)
        }
        keyModeHelp.stringValue = profile.keyMode.helpText
        clipboardCheck.state = profile.autoClipboard ? .on : .off
        captureCheck.state = profile.captureSystemKeys ? .on : .off
        fitCheck.state = profile.fitToWindow ? .on : .off
        updateSaveEnabled()
    }

    private func updateSaveEnabled() {
        if isNewCustom || profile.isCustom {
            saveButton.isEnabled = !addressField.stringValue.trimmingCharacters(in: .whitespaces).isEmpty
        } else {
            saveButton.isEnabled = true
        }
    }

    @objc private func keyModeChanged() {
        let idx = keyModePopup.indexOfSelectedItem
        guard idx >= 0, idx < KeyMode.allCases.count else { return }
        keyModeHelp.stringValue = KeyMode.allCases[idx].helpText
    }

    @objc private func clearPassword() {
        KeychainStore.deletePassword(account: "\(profile.id):\(profile.port)")
    }

    @objc private func deleteClicked() { onDelete?() }
    @objc private func cancelClicked() { onCancel() }

    @objc private func saveClicked() {
        var updated = profile
        if isNewCustom || profile.isCustom {
            updated.displayName = nameField.stringValue.trimmingCharacters(in: .whitespaces)
            updated.address = addressField.stringValue.trimmingCharacters(in: .whitespaces)
        }
        updated.port = UInt16(portField.stringValue.trimmingCharacters(in: .whitespaces)) ?? 5900
        updated.username = usernameField.stringValue.trimmingCharacters(in: .whitespaces)
        let idx = keyModePopup.indexOfSelectedItem
        if idx >= 0, idx < KeyMode.allCases.count {
            updated.keyMode = KeyMode.allCases[idx]
        }
        updated.autoClipboard = clipboardCheck.state == .on
        updated.captureSystemKeys = captureCheck.state == .on
        updated.fitToWindow = fitCheck.state == .on
        if updated.displayName.isEmpty {
            updated.displayName = updated.address
        }
        onSave(updated)
    }
}

extension HostSettingsWindowController: NSTextFieldDelegate {
    func controlTextDidChange(_ obj: Notification) {
        updateSaveEnabled()
    }
}
