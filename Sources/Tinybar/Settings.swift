import Foundation
import Observation
import ServiceManagement
import TinybarCore

/// User preferences in UserDefaults. No config files (SPEC §11).
@MainActor
@Observable
final class Settings {
    private let defaults = UserDefaults.standard
    /// Off for a snapshot, which shows a state without choosing it for the user.
    var savesChanges = true

    var pinnedLimit: String? {
        didSet { defaults.set(pinnedLimit, forKey: "pinnedLimit") }
    }

    var hidePercentage: Bool {
        didSet { defaults.set(hidePercentage, forKey: "hidePercentage") }
    }

    /// Shows how much of each Limit Window is used instead of how much is left, in the menu bar
    /// and the popover. Alerts and Auto still go by what's left.
    var showsUsedPercentage: Bool {
        didSet { defaults.set(showsUsedPercentage, forKey: "showsUsedPercentage") }
    }

    var notificationsEnabled: Bool {
        didSet { defaults.set(notificationsEnabled, forKey: "notificationsEnabled") }
    }

    /// Whether to read accounts from claude-swap. Off by default, as `cswap list` can renew idle
    /// logins itself (ADR 0010).
    var readClaudeSwap: Bool {
        didSet {
            if savesChanges { defaults.set(readClaudeSwap, forKey: "readClaudeSwap") }
            if readClaudeSwap { claudeSwapHintDismissed = true }
        }
    }

    var claudeSwapHintDismissed: Bool {
        didSet { if savesChanges { defaults.set(claudeSwapHintDismissed, forKey: "claudeSwapHintDismissed") } }
    }

    /// Incidents quieted from their banner, until they get worse or end.
    var quietIncidents: QuietIncidents {
        didSet { if savesChanges { defaults.set(quietIncidents.levels, forKey: "quietIncidents") } }
    }

    /// Extra login folders and CLIProxyAPI Accounts the user turned off, by id.
    private var loginFoldersOff: Set<String> {
        didSet { defaults.set(Array(loginFoldersOff), forKey: "loginFoldersOff") }
    }

    var launchAtLogin: Bool {
        didSet {
            guard launchAtLogin != oldValue else { return }
            applyLaunchAtLogin()
        }
    }

    init() {
        defaults.register(defaults: ["notificationsEnabled": true, "hidePercentage": false])
        pinnedLimit = defaults.string(forKey: "pinnedLimit")
        hidePercentage = defaults.bool(forKey: "hidePercentage")
        showsUsedPercentage = defaults.bool(forKey: "showsUsedPercentage")
        notificationsEnabled = defaults.bool(forKey: "notificationsEnabled")
        readClaudeSwap = defaults.bool(forKey: "readClaudeSwap")
        claudeSwapHintDismissed = defaults.bool(forKey: "claudeSwapHintDismissed")
        quietIncidents = QuietIncidents(defaults.dictionary(forKey: "quietIncidents") as? [String: Int] ?? [:])
        loginFoldersOff = Set(defaults.stringArray(forKey: "loginFoldersOff") ?? [])
        launchAtLogin = SMAppService.mainApp.status == .enabled

        // Launch at login is on by default: register once on first run.
        if !defaults.bool(forKey: "didConfigureLaunchAtLogin") {
            defaults.set(true, forKey: "didConfigureLaunchAtLogin")
            launchAtLogin = true
            applyLaunchAtLogin()
        }
    }

    private func applyLaunchAtLogin() {
        // Only meaningful for a bundled .app; `swift run` builds silently skip this.
        guard Bundle.main.bundleIdentifier != nil else { return }
        do {
            if launchAtLogin { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
        } catch {
            launchAtLogin = SMAppService.mainApp.status == .enabled
        }
    }

    // MARK: Providers

    /// Auto-detected Providers are on unless the user turned them off.
    func isEnabled(_ id: ProviderID, detected: @autoclosure () -> Bool) -> Bool {
        (defaults.object(forKey: Self.enabledKey(id)) as? Bool) ?? detected()
    }

    /// Whether the user turned a Provider on themselves. For fetches, off the main actor.
    nonisolated static func isTurnedOn(_ id: ProviderID) -> Bool {
        UserDefaults.standard.bool(forKey: enabledKey(id))
    }

    private nonisolated static func enabledKey(_ id: ProviderID) -> String { "enabled.\(id.rawValue)" }

    func setEnabled(_ id: ProviderID, _ enabled: Bool) {
        defaults.set(enabled, forKey: Self.enabledKey(id))
    }

    // MARK: Accounts

    func isLoginFolderEnabled(_ folder: LoginFolder) -> Bool {
        !loginFoldersOff.contains(folder.id)
    }

    func setLoginFolder(_ folder: LoginFolder, enabled: Bool) {
        setLogin(folder.id, enabled: enabled)
    }

    func isProxyLoginEnabled(_ login: ProxyLogin) -> Bool {
        !loginFoldersOff.contains(login.id)
    }

    func setProxyLogin(_ login: ProxyLogin, enabled: Bool) {
        setLogin(login.id, enabled: enabled)
    }

    private func setLogin(_ id: String, enabled: Bool) {
        if enabled { loginFoldersOff.remove(id) } else { loginFoldersOff.insert(id) }
    }

    /// Login folders added anywhere on the Mac. Read afresh, as the user's agent may add one with
    /// `defaults write` while Tinybar runs (SPEC §15).
    var addedLoginFolders: [URL] { AddedLoginFolders.urls(defaults) }

    func addLoginFolder(_ url: URL) {
        let url = url.standardizedFileURL
        guard !addedLoginFolders.contains(where: { $0.path == url.path }) else { return }
        defaults.set((defaults.stringArray(forKey: AddedLoginFolders.key) ?? []) + [url.path], forKey: AddedLoginFolders.key)
    }

    func removeLoginFolder(_ url: URL) {
        let path = url.standardizedFileURL.path
        let kept = (defaults.stringArray(forKey: AddedLoginFolders.key) ?? []).filter {
            AddedLoginFolders.urls(from: [$0]).first?.path != path
        }
        defaults.set(kept, forKey: AddedLoginFolders.key)
    }

    // MARK: Browser fallback

    /// Read from provider fetches off the main actor, so kept in a thread-safe box.
    let browserFallbackFlags = BrowserFallbackFlags()

    func isBrowserFallbackEnabled(_ id: ProviderID) -> Bool {
        browserFallbackFlags.isEnabled(id)
    }

    func setBrowserFallback(_ id: ProviderID, _ enabled: Bool) {
        browserFallbackFlags.set(id, enabled)
        browserFallbackRevision += 1
    }

    /// Bumped on change so SwiftUI re-reads the flags.
    private(set) var browserFallbackRevision = 0

    // MARK: Alert state

    func loadAlertState() -> LimitAlertPlanner {
        guard let data = defaults.data(forKey: "alertState"),
              let planner = try? JSONDecoder().decode(LimitAlertPlanner.self, from: data)
        else { return LimitAlertPlanner() }
        return planner
    }

    func saveAlertState(_ planner: LimitAlertPlanner) {
        defaults.set(try? JSONEncoder().encode(planner), forKey: "alertState")
    }
}

/// Opt-in per provider; off by default because reading Chromium cookies triggers a one-time
/// macOS Keychain prompt for the browser's "Safe Storage" key.
final class BrowserFallbackFlags: @unchecked Sendable {
    private let lock = NSLock()
    private let defaults = UserDefaults.standard

    func isEnabled(_ id: ProviderID) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return defaults.bool(forKey: "browserFallback.\(id.rawValue)")
    }

    func set(_ id: ProviderID, _ enabled: Bool) {
        lock.lock(); defer { lock.unlock() }
        defaults.set(enabled, forKey: "browserFallback.\(id.rawValue)")
    }
}
