import Foundation

/// The OAuth login Claude Code stores. Read-only: Tinybar never refreshes or rewrites it (ADR 0001).
///
/// Sources, in order:
/// 1. The login in `<config dir>/.credentials.json`, while it's unexpired.
/// 2. Otherwise, whichever login expires later: the one in the file or the Keychain item
///    `Claude Code-credentials` (suffixed like a folder's when `CLAUDE_CONFIG_DIR` is set), read via
///    `/usr/bin/security`.
///    Claude Code itself writes the item with that tool, so it is already on the item's access
///    list and reading through it does not show a password prompt, unlike a direct
///    Security.framework read from Tinybar's own binary.
public struct ClaudeCredentials: Sendable {
    public var accessToken: String
    public var expiresAt: Date?
    public var subscriptionType: String?
    public var rateLimitTier: String?

    public var isExpired: Bool {
        guard let expiresAt else { return false }
        return expiresAt <= Date()
    }

    /// "max" → "Max", "pro" → "Pro"; tier refines Max (e.g. "default_claude_max_20x" → "Max 20x").
    public var planName: String? {
        guard let sub = subscriptionType?.lowercased(), !sub.isEmpty else { return nil }
        var name = sub.prefix(1).uppercased() + sub.dropFirst()
        if sub == "max", let tier = rateLimitTier?.lowercased(),
           let range = tier.range(of: #"\d+x"#, options: .regularExpression)
        {
            name += " \(tier[range])"
        }
        return name
    }

    static let keychainService = "Claude Code-credentials"

    /// The Keychain item of a login in another config folder. Claude Code names it with a hash of
    /// the `CLAUDE_CONFIG_DIR` it ran with; this isn't documented, so a change would hide the folder.
    static func keychainService(folder: URL) -> String {
        return "\(keychainService)-\(sha256Hex(folder.path.precomposedStringWithCanonicalMapping).prefix(8))"
    }

    /// The Keychain items a login may be in, each with the config folder it belongs to. Claude Code
    /// run with `CLAUDE_CONFIG_DIR` set names the default login's item after that folder too, never
    /// the plain one.
    static func keychainItems(folder: URL?, env: [String: String] = ProcessInfo.processInfo.environment) -> [(service: String, folder: URL)] {
        if let folder { return [(keychainService(folder: folder), folder)] }
        let dirs = Paths.claudeConfigDirs(env: env)
        guard env["CLAUDE_CONFIG_DIR"]?.trimmingCharacters(in: .whitespaces).isEmpty == false else { return [(keychainService, dirs[0])] }
        return dirs.map { (keychainService(folder: $0), $0) }
    }

    /// With `folder`, a login in that config folder; without, the default login.
    public static func hasStoredLogin(folder: URL? = nil) -> Bool {
        if credentialFiles(folder: folder).contains(where: { FileManager.default.fileExists(atPath: $0.path) }) { return true }
        return keychainItems(folder: folder).contains { service, _ in
            // Attribute-only lookup: never touches the secret, never prompts.
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/security")
            p.arguments = ["find-generic-password", "-s", service]
            p.standardOutput = FileHandle.nullDevice
            p.standardError = FileHandle.nullDevice
            do { try p.run() } catch { return false }
            p.waitUntilExit()
            return p.terminationStatus == 0
        }
    }

    public static func load(folder: URL? = nil) throws -> ClaudeCredentials {
        guard let found = try find(folder: folder, env: ProcessInfo.processInfo.environment, keychain: readKeychain) else {
            throw ProviderError.notConfigured
        }
        return found.login
    }

    /// The login `load` takes and the config folder it came from, so `identity` reads the same folder.
    static func find(
        folder: URL?, env: [String: String], keychain: (String) throws -> Data?) throws -> (login: ClaudeCredentials, folder: URL)?
    {
        let dirs = folder.map { [$0] } ?? Paths.claudeConfigDirs(env: env)
        let file = dirs.lazy.compactMap { dir in
            (try? parse(Data(contentsOf: dir.appendingPathComponent(".credentials.json")))).map { (login: $0, folder: dir) }
        }.first
        if let file, !file.login.isExpired { return file }
        // Claude Code on macOS keeps its login in the Keychain, so a `.credentials.json` beside it can
        // hold only MCP logins, or an expired copy from an older install.
        let items = try keychainItems(folder: folder, env: env).compactMap { item in
            try keychain(item.service).flatMap { try? parse($0) }.map { (login: $0, folder: item.folder) }
        }
        return freshest([file].compactMap(\.self) + items, \.login)
    }

    /// The login that stays valid longest; one with no expiry counts as never expiring.
    static func freshest<T>(_ items: [T], _ login: (T) -> ClaudeCredentials) -> T? {
        items.max { (login($0).expiresAt ?? .distantFuture) < (login($1).expiresAt ?? .distantFuture) }
    }

    static func credentialFiles(folder: URL? = nil) -> [URL] {
        (folder.map { [$0] } ?? Paths.claudeConfigDirs()).map { $0.appendingPathComponent(".credentials.json") }
    }

    /// Who is signed in, from the `oauthAccount` Claude Code keeps beside its settings. nil when it
    /// can't be told.
    public static func identity(folder: URL? = nil, env: [String: String] = ProcessInfo.processInfo.environment) -> LoginIdentity? {
        identity(folder: folder, env: env, keychain: readKeychain)
    }

    static func identity(folder: URL?, env: [String: String], keychain: (String) throws -> Data?) -> LoginIdentity? {
        let dirs = folder.map { [$0] } ?? Paths.claudeConfigDirs(env: env)
        let custom = env["CLAUDE_CONFIG_DIR"]?.trimmingCharacters(in: .whitespaces).isEmpty == false
        // The folder `load` would take the token from, so limits are filed under whose they are.
        // Without CLAUDE_CONFIG_DIR the one Keychain item names no folder, so only the files decide.
        let configHome = dirs.count == 1 ? dirs[0]
            : (try? find(folder: folder, env: env, keychain: custom ? keychain : { _ in nil }))?.folder ?? dirs[0]
        let base = folder ?? (custom ? configHome : Paths.home)
        // An older config file wins while it holds anything, as it does in Claude Code.
        let legacy = configHome.appendingPathComponent(".config.json")
        let size = (try? legacy.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0
        let file = size > 0 ? legacy : base.appendingPathComponent(".claude.json")
        guard let data = try? Data(contentsOf: file) else { return nil }
        return identity(fromConfig: data)
    }

    static func identity(fromConfig data: Data) -> LoginIdentity? {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let account = json["oauthAccount"] as? [String: Any],
              let email = (account["emailAddress"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !email.isEmpty
        else { return nil }
        return LoginIdentity(
            email: email,
            organization: account["organizationUuid"] as? String,
            organizationName: account["organizationName"] as? String)
    }

    static func parse(_ data: Data) throws -> ClaudeCredentials {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let oauth = json["claudeAiOauth"] as? [String: Any],
              let token = (oauth["accessToken"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !token.isEmpty
        else { throw ProviderError.notConfigured }
        let expiresMs = (oauth["expiresAt"] as? NSNumber)?.doubleValue
        return ClaudeCredentials(
            accessToken: token,
            expiresAt: expiresMs.map { Date(timeIntervalSince1970: $0 / 1000) },
            subscriptionType: oauth["subscriptionType"] as? String,
            rateLimitTier: oauth["rateLimitTier"] as? String)
    }

    private static func readKeychain(_ service: String) throws -> Data? {
        // If macOS ever shows an access prompt, don't hang the refresh on it.
        guard let trimmed = ChildProcess.output(of: "/usr/bin/security", ["find-generic-password", "-s", service, "-w"], timeout: 5)
        else { return nil }
        // `security -w` prints hex for values it deems binary.
        if !trimmed.hasPrefix("{"), let decoded = Data(hexString: trimmed) { return decoded }
        return Data(trimmed.utf8)
    }
}

extension Data {
    init?(hexString: String) {
        guard hexString.count % 2 == 0, hexString.allSatisfy(\.isHexDigit) else { return nil }
        var bytes = [UInt8]()
        bytes.reserveCapacity(hexString.count / 2)
        var i = hexString.startIndex
        while i < hexString.endIndex {
            let j = hexString.index(i, offsetBy: 2)
            guard let b = UInt8(hexString[i..<j], radix: 16) else { return nil }
            bytes.append(b)
            i = j
        }
        self.init(bytes)
    }
}
