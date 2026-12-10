import CommonCrypto
import Darwin
import Foundation
import Security
import SQLite3

/// Reads session cookies from local browsers for the opt-in browser fallback (SPEC §4).
///
/// Chromium browsers encrypt cookies with a key kept in the login Keychain ("<Browser> Safe
/// Storage"); reading it shows a one-time macOS prompt, which is why this is opt-in. Firefox
/// stores cookies in plaintext. Safari needs Full Disk Access and is not supported.
public enum BrowserCookies {
    public struct Browser: Sendable, Hashable, Identifiable {
        public var id: String { name }
        public var name: String
        /// Under ~/Library/Application Support.
        var root: String
        var keychainService: String?
        var keychainAccount: String?
        var isFirefox = false
    }

    public static let browsers: [Browser] = [
        Browser(name: "Chrome", root: "Google/Chrome", keychainService: "Chrome Safe Storage", keychainAccount: "Chrome"),
        Browser(name: "Arc", root: "Arc/User Data", keychainService: "Arc Safe Storage", keychainAccount: "Arc"),
        Browser(name: "Dia", root: "Dia/User Data", keychainService: "Dia Safe Storage", keychainAccount: "Dia"),
        Browser(name: "Brave", root: "BraveSoftware/Brave-Browser", keychainService: "Brave Safe Storage", keychainAccount: "Brave"),
        Browser(name: "Edge", root: "Microsoft Edge", keychainService: "Microsoft Edge Safe Storage", keychainAccount: "Microsoft Edge"),
        Browser(name: "Comet", root: "Comet", keychainService: "Comet Safe Storage", keychainAccount: "Comet"),
        Browser(name: "Firefox", root: "Firefox/Profiles", isFirefox: true),
    ]

    public struct Found: Sendable {
        public var browser: String
        public var cookies: [String: String]
    }

    /// Returns the first browser profile holding all `required` cookie names for `domain`, with
    /// every cookie for that domain. Browsers are tried in order; decryption keys are only
    /// requested for a browser whose database actually contains the required cookie.
    public static func find(domain: String, required: [String]) -> Found? {
        for browser in browsers {
            for db in cookieDatabases(browser) {
                guard let rows = readRows(db: db, domain: domain, firefox: browser.isFirefox),
                      hasAll(required, in: rows.map(\.name))
                else { continue }
                let cookies = browser.isFirefox ? plaintext(rows) : decrypt(rows, browser: browser, db: db)
                if let cookies, hasAll(required, in: Array(cookies.keys)) {
                    return Found(browser: browser.name, cookies: cookies)
                }
            }
        }
        return nil
    }

    /// A required name also matches its chunked form ("name.0", "name.1", …).
    private static func hasAll(_ required: [String], in names: [String]) -> Bool {
        required.allSatisfy { r in names.contains { $0 == r || $0.hasPrefix(r + ".") } }
    }

    /// Value of a cookie that may be split into numbered chunks.
    public static func joined(_ name: String, in cookies: [String: String]) -> String? {
        if let v = cookies[name] { return v }
        var parts: [String] = []
        var i = 0
        while let part = cookies["\(name).\(i)"] { parts.append(part); i += 1 }
        return parts.isEmpty ? nil : parts.joined()
    }

    /// Browsers with a cookie database on this Mac (for the settings screen).
    public static func installed() -> [Browser] {
        browsers.filter { !cookieDatabases($0).isEmpty }
    }

    // MARK: Discovery

    static func cookieDatabases(_ browser: Browser) -> [URL] {
        let fm = FileManager.default
        let root = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent(browser.root)
        guard let entries = try? fm.contentsOfDirectory(atPath: root.path) else { return [] }
        if browser.isFirefox {
            return entries.sorted().map { root.appendingPathComponent($0).appendingPathComponent("cookies.sqlite") }
                .filter { fm.fileExists(atPath: $0.path) }
        }
        let profiles = entries.filter { $0 == "Default" || $0.hasPrefix("Profile ") }.sorted()
        return profiles.compactMap { profile in
            let dir = root.appendingPathComponent(profile)
            return [dir.appendingPathComponent("Network/Cookies"), dir.appendingPathComponent("Cookies")]
                .first { fm.fileExists(atPath: $0.path) }
        }
    }

    // MARK: SQLite

    struct Row {
        var host: String
        var name: String
        var value: String
        var encrypted: Data
    }

    /// WAL contents are read from a private copy, never by opening the browser's live sidecars.
    static func readRows(db: URL, domain: String, firefox: Bool, now: Date = Date()) -> [Row]? {
        CredentialDatabase.read(db) { handle in
            let sql = firefox
                ? "SELECT host, name, value, NULL FROM moz_cookies WHERE (host = ? OR host = ?) AND expiry > ?"
                : "SELECT host_key, name, value, encrypted_value FROM cookies WHERE (host_key = ? OR host_key = ?) AND (expires_utc = 0 OR expires_utc > ?)"
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(handle, sql, -1, &stmt, nil) == SQLITE_OK else { return nil }
            defer { sqlite3_finalize(stmt) }
            let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
            sqlite3_bind_text(stmt, 1, domain, -1, transient)
            sqlite3_bind_text(stmt, 2, "." + domain, -1, transient)
            // Firefox uses Unix seconds; Chromium uses microseconds since 1601 (zero is a session cookie).
            let expiry = firefox ? now.timeIntervalSince1970 : (now.timeIntervalSince1970 + 11_644_473_600) * 1_000_000
            sqlite3_bind_double(stmt, 3, expiry)

            var rows: [Row] = []
            while sqlite3_step(stmt) == SQLITE_ROW {
                let text: (Int32) -> String = { i in sqlite3_column_text(stmt, i).map { String(cString: $0) } ?? "" }
                var encrypted = Data()
                if let blob = sqlite3_column_blob(stmt, 3) {
                    encrypted = Data(bytes: blob, count: Int(sqlite3_column_bytes(stmt, 3)))
                }
                rows.append(Row(host: text(0), name: text(1), value: text(2), encrypted: encrypted))
            }
            return rows
        }
    }

    static func metaVersion(db: URL) -> Int {
        CredentialDatabase.read(db) { handle in
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(handle, "SELECT value FROM meta WHERE key = 'version'", -1, &stmt, nil) == SQLITE_OK else { return nil }
            defer { sqlite3_finalize(stmt) }
            guard sqlite3_step(stmt) == SQLITE_ROW, let v = sqlite3_column_text(stmt, 0) else { return nil }
            return Int(String(cString: v))
        } ?? 0
    }

    // MARK: Decryption

    static func plaintext(_ rows: [Row]) -> [String: String] {
        Dictionary(rows.map { ($0.name, $0.value) }, uniquingKeysWith: { a, _ in a })
    }

    static func decrypt(_ rows: [Row], browser: Browser, db: URL) -> [String: String]? {
        guard let key = key(for: browser) else { return nil }
        let stripsHostHash = metaVersion(db: db) >= 24
        var out: [String: String] = [:]
        for row in rows {
            if !row.value.isEmpty { out[row.name] = row.value; continue }
            guard var plain = SafeStorage.decrypt(row.encrypted, key: key) else { continue }
            // Newer Chromium prefixes the plaintext with SHA256(host_key).
            if stripsHostHash, plain.count >= 32 { plain = plain.dropFirst(32) }
            if let s = String(data: plain, encoding: .utf8) { out[row.name] = s }
        }
        return out
    }

    static func key(for browser: Browser, readPassword: (String, String) -> Data? = SafeStorage.keychainPassword) -> Data? {
        guard let service = browser.keychainService, let account = browser.keychainAccount else { return nil }
        return SafeStorage.key(service: service, account: account, readPassword: readPassword)
    }
}

/// Electron and Chromium use the same macOS Safe Storage envelope and key derivation.
enum SafeStorage {
    private static let version = Data("v10".utf8)

    fileprivate struct Identity: Hashable {
        let service: String
        let account: String
    }

    /// Cache each item's key or denial so macOS asks at most once per item per launch.
    final class Cache: @unchecked Sendable {
        private let lock = NSLock()
        private var keys: [Identity: Data] = [:]

        fileprivate func key(for identity: Identity, derive: () -> Data?) -> Data? {
            lock.withLock {
                if let cached = keys[identity] { return cached.isEmpty ? nil : cached }
                let key = derive()
                keys[identity] = key ?? Data()
                return key
            }
        }
    }

    static let shared = Cache()

    static func validEnvelope(_ data: Data) -> Bool {
        let length = data.count - version.count
        return length > 0 && length.isMultiple(of: kCCBlockSizeAES128) && data.starts(with: version)
    }

    static func decrypt(_ envelope: Data, key: Data) -> Data? {
        guard validEnvelope(envelope) else { return nil }
        return aes128CBCDecrypt(envelope.dropFirst(version.count), key: key)
    }

    static func key(
        service: String, account: String, readPassword: (String, String) -> Data?, cache: Cache = shared
    ) -> Data? {
        cache.key(for: Identity(service: service, account: account)) {
            guard let password = readPassword(service, account) else { return nil }
            return deriveKey(password)
        }
    }

    private static func deriveKey(_ password: Data) -> Data? {
        var derived = Data(count: kCCKeySizeAES128)
        let salt = Data("saltysalt".utf8)
        let status = derived.withUnsafeMutableBytes { out in
            salt.withUnsafeBytes { s in
                password.withUnsafeBytes { p in
                    CCKeyDerivationPBKDF(
                        CCPBKDFAlgorithm(kCCPBKDF2),
                        p.baseAddress?.assumingMemoryBound(to: CChar.self), password.count,
                        s.baseAddress?.assumingMemoryBound(to: UInt8.self), salt.count,
                        CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA1), 1003,
                        out.baseAddress?.assumingMemoryBound(to: UInt8.self), kCCKeySizeAES128)
                }
            }
        }
        return status == kCCSuccess ? derived : nil
    }

    static func keychainPassword(service: String, account: String) -> Data? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess else { return nil }
        return item as? Data
    }

    static func aes128CBCDecrypt(_ data: Data, key: Data) -> Data? {
        let iv = Data(repeating: 0x20, count: kCCBlockSizeAES128)
        var out = Data(count: data.count + kCCBlockSizeAES128)
        var outLength = 0
        let outCapacity = out.count
        let status = out.withUnsafeMutableBytes { o in
            data.withUnsafeBytes { d in
                key.withUnsafeBytes { k in
                    iv.withUnsafeBytes { v in
                        CCCrypt(
                            CCOperation(kCCDecrypt), CCAlgorithm(kCCAlgorithmAES), CCOptions(kCCOptionPKCS7Padding),
                            k.baseAddress, key.count, v.baseAddress,
                            d.baseAddress, data.count,
                            o.baseAddress, outCapacity, &outLength)
                    }
                }
            }
        }
        guard status == kCCSuccess else { return nil }
        out.count = outLength
        return out
    }
}

/// Opening a live WAL database even read-only can write its shared-memory sidecar.
enum CredentialDatabase {
    static func read<T>(_ db: URL, cloneFirst: Bool = false, _ body: (OpaquePointer) -> T?) -> T? {
        let fm = FileManager.default
        var directory: URL?
        defer { if let directory { try? fm.removeItem(at: directory) } }
        var source = db
        var hasWAL = fm.fileExists(atPath: db.path + "-wal")
        if cloneFirst || hasWAL {
            let temp = fm.temporaryDirectory.appendingPathComponent("tinybar-credentials-\(UUID().uuidString)")
            do {
                try fm.createDirectory(at: temp, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
                directory = temp
                source = temp.appendingPathComponent("snapshot.sqlite")
                if cloneFirst {
                    guard let snapshotHasWAL = snapshot(db, to: source) else { return nil }
                    hasWAL = snapshotHasWAL
                } else {
                    try fm.copyItem(at: db, to: source)
                    try fm.copyItem(at: wal(for: db), to: wal(for: source))
                }
            } catch { return nil }
        }
        let path = source.path.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? source.path
        let uri = "file:\(path)?" + (hasWAL ? "mode=ro" : "immutable=1")
        var handle: OpaquePointer?
        guard sqlite3_open_v2(uri, &handle, SQLITE_OPEN_READONLY | SQLITE_OPEN_URI, nil) == SQLITE_OK, let handle else {
            sqlite3_close_v2(handle)
            return nil
        }
        defer { sqlite3_close_v2(handle) }
        sqlite3_busy_timeout(handle, 500)
        // macOS's SQLite defaults to 2000 pages, and another app's pages can be 32 KB (agy's are), so
        // its cache could reach 64 MB. Bounded in bytes, as for Tinybar's own store.
        sqlite3_exec(handle, "PRAGMA cache_size = -2000", nil, nil, nil)
        return body(handle)
    }

    private static func wal(for db: URL) -> URL { URL(fileURLWithPath: db.path + "-wal") }

    private struct FileStamp: Equatable {
        let device: dev_t
        let inode: ino_t
        let size: off_t
        let seconds: Int
        let nanoseconds: Int

        init(_ file: stat) {
            device = file.st_dev
            inode = file.st_ino
            size = file.st_size
            seconds = file.st_mtimespec.tv_sec
            nanoseconds = file.st_mtimespec.tv_nsec
        }
    }

    private struct SnapshotStamp: Equatable {
        let database: FileStamp
        let wal: FileStamp?

        init?(_ db: URL) {
            var file = stat()
            guard lstat(db.path, &file) == 0, file.st_mode & S_IFMT == S_IFREG else { return nil }
            database = FileStamp(file)
            if lstat(CredentialDatabase.wal(for: db).path, &file) == 0 {
                guard file.st_mode & S_IFMT == S_IFREG else { return nil }
                wal = FileStamp(file)
            } else {
                guard errno == ENOENT else { return nil }
                wal = nil
            }
        }
    }

    /// Clone both files and verify that no writer replaced or changed either during the copy.
    /// A WAL appearing or disappearing also invalidates the pair. Retry once.
    private static func snapshot(_ db: URL, to copy: URL) -> Bool? {
        let db = db.resolvingSymlinksInPath()
        let copiedWAL = wal(for: copy)
        for _ in 0..<2 {
            if let before = SnapshotStamp(db),
               clone(db, to: copy, size: before.database.size),
               before.wal.map({ clone(wal(for: db), to: copiedWAL, size: $0.size) }) ?? true,
               before == SnapshotStamp(db) {
                return before.wal != nil
            }
            try? FileManager.default.removeItem(at: copy)
            try? FileManager.default.removeItem(at: copiedWAL)
        }
        return nil
    }

    private static func clone(_ source: URL, to copy: URL, size: off_t) -> Bool {
        guard clonefile(source.path, copy.path, UInt32(CLONE_NOFOLLOW)) == 0 else {
            return copySnapshotFile(source, to: copy, size: size)
        }
        var file = stat()
        return lstat(copy.path, &file) == 0 && file.st_mode & S_IFMT == S_IFREG && file.st_size == size
    }

    /// Keep the copy bounded even if the source grows after its size was sampled.
    static func copySnapshotFile(_ source: URL, to copy: URL, size: off_t) -> Bool {
        guard (0...64 * 1024 * 1024).contains(size) else { return false }
        let inputFD = open(source.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
        guard inputFD >= 0 else { return false }
        let input = FileHandle(fileDescriptor: inputFD, closeOnDealloc: true)
        defer { try? input.close() }
        var file = stat()
        guard fstat(inputFD, &file) == 0, file.st_mode & S_IFMT == S_IFREG else { return false }

        let outputFD = open(copy.path, O_WRONLY | O_CREAT | O_EXCL, S_IRUSR | S_IWUSR)
        guard outputFD >= 0 else { return false }
        let output = FileHandle(fileDescriptor: outputFD, closeOnDealloc: true)
        defer { try? output.close() }
        do {
            var remaining = Int(size)
            while remaining > 0 {
                guard let chunk = try input.read(upToCount: min(remaining, 1024 * 1024)), !chunk.isEmpty else { return false }
                try output.write(contentsOf: chunk)
                remaining -= chunk.count
            }
            return try input.read(upToCount: 1)?.isEmpty ?? true
        } catch { return false }
    }
}

/// Fetches limits using only the browser session (for diagnostics and the settings screen).
public enum BrowserFallback {
    public static func fetch(_ provider: ProviderID, session: URLSession = .tinybar) async throws -> (browser: String, snapshot: ProviderSnapshot) {
        switch provider {
        case .claude:
            guard let found = BrowserCookies.find(domain: "claude.ai", required: ["sessionKey"]),
                  let key = found.cookies["sessionKey"]
            else { throw ProviderError.notConfigured }
            return (found.browser, try await ClaudeWebAPI.fetch(sessionKey: key, session: session))
        case .codex:
            guard let found = BrowserCookies.find(domain: "chatgpt.com", required: [ChatGPTWebSession.cookieName])
            else { throw ProviderError.notConfigured }
            let creds = try await ChatGPTWebSession.accessToken(cookies: found.cookies, session: session)
            async let usage = CodexUsageAPI.fetchUsage(creds, session: session)
            async let banked = try? CodexUsageAPI.fetchBankedResets(creds, session: session)
            var snapshot = try await CodexUsageAPI.snapshot(from: usage, bankedResets: banked)
            snapshot.source = .browser
            return (found.browser, snapshot)
        case .cursor:
            let name = CursorUsageAPI.sessionCookie
            guard let found = BrowserCookies.find(domain: "cursor.com", required: [name]), let value = found.cookies[name]
            else { throw ProviderError.notConfigured }
            return (found.browser, try await CursorUsageAPI.fetch(cookieHeader: "\(name)=\(value)", source: .browser, session: session))
        case .gemini, .opencode, .copilot, .grok:
            throw ProviderError.notConfigured
        }
    }
}
