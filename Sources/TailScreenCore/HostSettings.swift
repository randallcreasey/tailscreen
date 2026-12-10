import Foundation

public enum KeyMode: String, Codable, CaseIterable, Identifiable, Sendable {
    case omarchy = "omarchy"
    case hybrid = "hybrid"
    case macToCtrl = "macToCtrl"
    case nativeMac = "nativeMac"

    public var id: String { rawValue }

    public var shortTitle: String {
        switch self {
        case .omarchy: return "Omarchy (Cmd→Super)"
        case .hybrid: return "Hybrid (Copy/Paste→Ctrl)"
        case .macToCtrl: return "Linux (Cmd→Ctrl)"
        case .nativeMac: return "Mac (Cmd→Meta)"
        }
    }

    public var helpText: String {
        switch self {
        case .omarchy:
            return "Command acts as Super (Cmd+W closes Omarchy windows, Cmd+Enter opens terminal). Use Ctrl+C/V inside apps."
        case .hybrid:
            return "Cmd+C/V/X/A/Z/F/T/L/R send Ctrl+... for easy copy/paste & browser tabs; Cmd+W, Cmd+Enter, Cmd+1-9 send Super+..."
        case .macToCtrl:
            return "All Command shortcuts send Ctrl (Cmd+W sends Ctrl+W, Cmd+C/V send Ctrl+C/V). Option sends Alt/Super."
        case .nativeMac:
            return "For connecting to another Mac: Command passes through as Mac Command."
        }
    }
}

public struct HostProfile: Codable, Identifiable, Sendable, Equatable {
    public var id: String
    public var displayName: String
    public var address: String
    public var port: UInt16
    public var username: String
    public var keyMode: KeyMode
    public var autoClipboard: Bool
    public var captureSystemKeys: Bool
    public var fitToWindow: Bool
    public var isCustom: Bool

    public init(
        id: String,
        displayName: String,
        address: String,
        port: UInt16 = 5900,
        username: String = "",
        keyMode: KeyMode = .omarchy,
        autoClipboard: Bool = true,
        captureSystemKeys: Bool = true,
        fitToWindow: Bool = true,
        isCustom: Bool = false
    ) {
        self.id = id
        self.displayName = displayName
        self.address = address
        self.port = port
        self.username = username
        self.keyMode = keyMode
        self.autoClipboard = autoClipboard
        self.captureSystemKeys = captureSystemKeys
        self.fitToWindow = fitToWindow
        self.isCustom = isCustom
    }
}

public final class HostSettingsStore: @unchecked Sendable {
    public static let shared = HostSettingsStore()

    private let defaults = UserDefaults.standard
    private let profilesKey = "TailScreen.HostProfiles.v1"
    private let lock = NSLock()

    private init() {
        migrateLegacyProfilesIfNeeded()
    }

    /// The bundle ID changed from com.randallcreasey.TailScreen to
    /// com.tailscreen.TailScreen, which orphaned saved host profiles
    /// (including the autoClipboard toggle) in the old defaults domain.
    /// Import them once when the current domain has none.
    private func migrateLegacyProfilesIfNeeded() {
        guard defaults.data(forKey: profilesKey) == nil,
              let legacy = UserDefaults(suiteName: "com.randallcreasey.TailScreen"),
              let data = legacy.data(forKey: profilesKey) else { return }
        defaults.set(data, forKey: profilesKey)
    }

    public func allProfiles() -> [String: HostProfile] {
        lock.lock()
        defer { lock.unlock() }
        guard let data = defaults.data(forKey: profilesKey),
              let decoded = try? JSONDecoder().decode([String: HostProfile].self, from: data) else {
            return [:]
        }
        return decoded
    }

    public func profile(for id: String) -> HostProfile? {
        allProfiles()[id]
    }

    public func save(_ profile: HostProfile) {
        lock.lock()
        defer { lock.unlock() }
        var dict = (try? defaults.data(forKey: profilesKey).flatMap {
            try JSONDecoder().decode([String: HostProfile].self, from: $0)
        }) ?? [:]
        dict[profile.id] = profile
        if let data = try? JSONEncoder().encode(dict) {
            defaults.set(data, forKey: profilesKey)
        }
    }

    public func removeCustomProfile(id: String) {
        lock.lock()
        defer { lock.unlock() }
        var dict = (try? defaults.data(forKey: profilesKey).flatMap {
            try JSONDecoder().decode([String: HostProfile].self, from: $0)
        }) ?? [:]
        dict.removeValue(forKey: id)
        if let data = try? JSONEncoder().encode(dict) {
            defaults.set(data, forKey: profilesKey)
        }
    }

    public static func defaultKeyMode(forOS os: String?) -> KeyMode {
        let lower = (os ?? "").lowercased()
        if lower == "macos" || lower == "darwin" {
            return .nativeMac
        }
        return .hybrid
    }
}
