import Foundation
import SQLite3

/// Cursor limits. Source order (as in CodexBar): Cursor.app's stored login → the cursor.com
/// session cookie in a browser. Both are only read; an expired token is never refreshed
/// (ADR 0001). Enabling Cursor in Settings gives consent to read its encrypted login and its
/// browser cookie (ADRs 0005 and 0014).
public struct CursorProvider: UsageProvider {
    public let id = ProviderID.cursor
    public static let keychainConsentRequired = ProviderError.unexpected(
        "Cursor's login is encrypted. Turn Cursor on in Settings to allow Keychain access.")

    private let session: URLSession
    private let storedToken: @Sendable () -> String?
    private let browserCookie: @Sendable (String) -> String?
    private let password: @Sendable (String, String) -> Data?
    private let cache: SafeStorage.Cache
    private let isOptedIn: @Sendable () -> Bool

    public init(isOptedIn: @escaping @Sendable () -> Bool = { false }, session: URLSession = .tinybar) {
        self.init(
            session: session, storedToken: { CursorAppAuth.storedAccessToken() },
            browserCookie: {
                let name = CursorUsageAPI.sessionCookie
                return BrowserCookies.find(domain: $0, required: [name])?.cookies[name]
            },
            password: SafeStorage.keychainPassword, cache: SafeStorage.shared, isOptedIn: isOptedIn)
    }

    init(
        session: URLSession, storedToken: @escaping @Sendable () -> String?,
        browserCookie: @escaping @Sendable (String) -> String?,
        password: @escaping @Sendable (String, String) -> Data?,
        cache: SafeStorage.Cache, isOptedIn: @escaping @Sendable () -> Bool
    ) {
        self.session = session
        self.storedToken = storedToken
        self.browserCookie = browserCookie
        self.password = password
        self.cache = cache
        self.isOptedIn = isOptedIn
    }

    /// Auto-enabled only when Cursor.app holds a login; the browser path is opt-in via Settings.
    public func isConfigured() -> Bool {
        storedToken() != nil
    }

    public func fetch() async throws -> ProviderSnapshot {
        try await fetch(userInitiated: false)
    }

    public func fetch(userInitiated: Bool) async throws -> ProviderSnapshot {
        var lastError = ProviderError.notConfigured
        let stored = storedToken()
        let optedIn = isOptedIn()
        if let stored {
            let token: String?
            do {
                token = try CursorAppAuth.resolve(
                    stored, readPassword: password, cache: cache, mayPrompt: userInitiated || optedIn)
            } catch let error as ProviderError {
                token = nil
                lastError = error
            }
            if let token, let cookie = CursorAppAuth.cookieHeader(accessToken: token) {
                do {
                    return try await CursorUsageAPI.fetch(cookieHeader: cookie, source: .cli, session: session)
                } catch let error as ProviderError {
                    guard error == .loginExpired else { throw error }
                    lastError = error
                }
            }
        }
        // Check now authorizes the encrypted app login only. The browser has its own Keychain item.
        guard optedIn else { throw lastError }
        for domain in ["cursor.com", "www.cursor.com"] {
            guard let value = browserCookie(domain) else { continue }
            return try await CursorUsageAPI.fetch(
                cookieHeader: "\(CursorUsageAPI.sessionCookie)=\(value)", source: .browser, session: session)
        }
        throw lastError
    }
}

/// Cursor.app (a VS Code fork) keeps its login in `state.vscdb`, key `cursorAuth/accessToken`.
enum CursorAppAuth {
    private static let encryptedPrefix = "cursor-safe-storage:"

    static var stateDB: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Cursor/User/globalStorage/state.vscdb")
    }

    /// Presence keeps an expired login visible; usability is checked only when fetching.
    static func storedAccessToken(db: URL = stateDB) -> String? {
        guard let token = readItem("cursorAuth/accessToken", db: db), !token.isEmpty else { return nil }
        return token
    }

    static func resolve(
        _ stored: String, now: Date = Date(), readPassword: (String, String) -> Data?,
        cache: SafeStorage.Cache, mayPrompt: Bool
    ) throws -> String {
        guard stored.hasPrefix(encryptedPrefix) else {
            guard let token = accessToken(stored, now: now), cookieHeader(accessToken: token) != nil
            else { throw ProviderError.loginExpired }
            return token
        }

        guard mayPrompt else { throw CursorProvider.keychainConsentRequired }
        let malformed = ProviderError.unexpected("Couldn't read Cursor's encrypted login. Open Cursor and sign in again.")
        let prefix = encryptedPrefix + "v1:"
        guard stored.hasPrefix(prefix), let envelope = Data(base64Encoded: String(stored.dropFirst(prefix.count))),
              SafeStorage.validEnvelope(envelope)
        else { throw malformed }

        var foundKey = false
        for account in ["Cursor Key", "Cursor"] {
            guard let key = SafeStorage.key(
                service: "Cursor Safe Storage", account: account, readPassword: readPassword, cache: cache)
            else { continue }
            foundKey = true
            guard let plain = SafeStorage.decrypt(envelope, key: key), let token = String(data: plain, encoding: .utf8),
                  cookieHeader(accessToken: token) != nil, HTTP.isHeaderSafe(token)
            else { continue }
            guard accessToken(token, now: now) != nil else { throw ProviderError.loginExpired }
            return token
        }
        if foundKey { throw malformed }
        throw ProviderError.unexpected("Allow Keychain access for 'Cursor Safe Storage' and relaunch Tinybar.")
    }

    /// The token if valid and not about to expire.
    static func accessToken(_ token: String, now: Date = Date()) -> String? {
        guard let payload = jwtPayload(token) else { return nil }
        if let exp = (payload["exp"] as? NSNumber)?.doubleValue, Date(timeIntervalSince1970: exp) < now.addingTimeInterval(60) {
            return nil
        }
        return token
    }

    /// cursor.com accepts the app token as the web session cookie: `<userID>::<token>`.
    static func cookieHeader(accessToken: String) -> String? {
        guard let sub = jwtPayload(accessToken)?["sub"] as? String,
              let userID = sub.split(separator: "|").last.map(String.init), !userID.isEmpty,
              userID.unicodeScalars.allSatisfy({ CharacterSet.alphanumerics.union(.init(charactersIn: "._-")).contains($0) })
        else { return nil }
        return "\(CursorUsageAPI.sessionCookie)=\(userID)%3A%3A\(accessToken)"
    }

    static func jwtPayload(_ jwt: String) -> [String: Any]? {
        let parts = jwt.split(separator: ".")
        guard parts.count >= 2 else { return nil }
        var b64 = parts[1].replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        b64 += String(repeating: "=", count: (4 - b64.count % 4) % 4)
        guard let data = Data(base64Encoded: b64) else { return nil }
        return try? JSONSerialization.jsonObject(with: data) as? [String: Any]
    }

    /// Never lets SQLite write beside Cursor's database, including its WAL sidecars.
    static func readItem(_ key: String, db: URL = stateDB) -> String? {
        CredentialDatabase.read(db, cloneFirst: true) { handle in
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(handle, "SELECT value FROM ItemTable WHERE key = ? LIMIT 1", -1, &stmt, nil) == SQLITE_OK else {
                return nil
            }
            defer { sqlite3_finalize(stmt) }
            sqlite3_bind_text(stmt, 1, key, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
            guard sqlite3_step(stmt) == SQLITE_ROW, let bytes = sqlite3_column_blob(stmt, 0) else { return nil }
            let data = Data(bytes: bytes, count: Int(sqlite3_column_bytes(stmt, 0)))
            return decode(data)
        }
    }

    /// Values are usually UTF-8; some builds store UTF-16LE.
    static func decode(_ data: Data) -> String? {
        if data.count >= 2, data.count % 2 == 0, data[data.startIndex + 1] == 0 {
            return String(data: data, encoding: .utf16LittleEndian)?.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        var s = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines)
        // VS Code storage sometimes JSON-quotes string values.
        if let q = s, q.hasPrefix("\""), q.hasSuffix("\""), q.count >= 2 { s = String(q.dropFirst().dropLast()) }
        return s
    }
}
