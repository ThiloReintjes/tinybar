import CoreFoundation
import Darwin
import Foundation

/// One Account found in CLIProxyAPI's auth directory. Discovery keeps metadata only (ADR 0016).
public struct ProxyLogin: Sendable, Hashable, Identifiable {
    public let provider: ProviderID
    public let file: URL
    public let identity: LoginIdentity
    public let expiresAt: Date
    public let generation: String
    let isDefault: Bool
    public fileprivate(set) var isUnreadable = false

    public var id: String { "cliproxyapi:" + identity.accountID }
    public var folder: URL { file.deletingLastPathComponent() }

    public var loginHint: String {
        let flag = "-\(provider.rawValue)-login"
        if isDefault {
            return "keep CLIProxyAPI running so it renews it, or sign in again with `cliproxyapi \(flag)`"
        }
        return "keep CLIProxyAPI running so it renews it, or sign in again using \(flag) and -config with the config for the auth folder you added"
    }

    /// The last reading belongs to this identity even if the proxy is rewriting its file.
    public func account(keeping last: Account? = nil, now: Date = Date()) -> Account {
        var account = Account(
            id: identity.accountID, name: identity.email, organizationName: identity.organizationName ?? identity.organization,
            snapshot: last?.snapshot, error: last?.error, loginHint: loginHint)
        if isUnreadable { account.error = CLIProxyAPI.unreadableLogin }
        else if expiresAt <= now { account.error = .loginExpired }
        return account
    }

    /// A rewritten login can be asked again immediately. Expired logins only need a local check.
    public func waits(until: Date, forGeneration previous: String, now: Date) -> Bool {
        expiresAt > now && previous == generation && until > now
    }

    public var source: any UsageProvider { Source(login: self, session: .tinybar) }

    /// The generation read from disk for this request. A renewal can happen between discovery and fetch.
    public func fetchReading() async -> (outcome: Result<ProviderSnapshot, ProviderError>, generation: String?) {
        await Source(login: self, session: .tinybar).fetchReading()
    }

    struct Source: UsageProvider {
        let login: ProxyLogin
        let session: URLSession

        var id: ProviderID { login.provider }
        func isConfigured() -> Bool { !login.isUnreadable }
        func identity() -> LoginIdentity? { login.identity }

        func fetch() async throws -> ProviderSnapshot {
            try await fetchReading().outcome.get()
        }

        func fetchReading() async -> (outcome: Result<ProviderSnapshot, ProviderError>, generation: String?) {
            let found = CLIProxyAPI.readFile(login.file, provider: id, retry: true)
            guard case let .success((parsed, mtime)) = found else { return (.failure(CLIProxyAPI.unreadableLogin), nil) }
            guard let parsed else { return (.failure(.notConfigured), nil) }
            // The file may have changed accounts since discovery. Never attribute those limits to
            // the old Account.
            guard parsed.identity.accountID == login.identity.accountID else { return (.failure(CLIProxyAPI.unreadableLogin), nil) }
            guard parsed.expiresAt > Date() else { return (.failure(.loginExpired), nil) }
            let generation = parsed.generation(mtime: mtime)
            do {
                return (.success(try await fetchUsage(parsed)), generation)
            } catch let error as ProviderError {
                return (.failure(error), generation)
            } catch {
                return (.failure(.unexpected(error.localizedDescription)), generation)
            }
        }

        private func fetchUsage(_ parsed: CLIProxyAPI.ParsedLogin) async throws -> ProviderSnapshot {
            if id == .claude {
                let usage = try await ClaudeUsageAPI.fetchUsage(accessToken: parsed.accessToken, session: session)
                return ClaudeUsageAPI.snapshot(from: usage, plan: nil)
            }
            let credentials = CodexCredentials(accessToken: parsed.accessToken, accountId: parsed.identity.organization)
            return try await CodexProvider.fetch(with: credentials, source: .cli, session: session)
        }
    }
}

/// Read-only discovery of Claude and Codex logins (SPEC §15).
public enum CLIProxyAPI {
    static let maxBytes = 64 * 1024
    public static let unreadableLogin = ProviderError.unexpected("CLIProxyAPI's file for this account isn't readable")

    enum ParseFailure: Error, Equatable {
        case notRegularFile, unreadable, tooLarge, notJSON, notObject, typeMismatch
        case missing(String), invalid(String), badExpiry
    }

    struct ParsedLogin {
        let identity: LoginIdentity
        let accessToken: String
        let expiresAt: Date
        let lastRefresh: String?

        func generation(mtime: String) -> String { "\(lastRefresh ?? "")|\(mtime)" }
    }

    public struct Folder: Sendable {
        public let url: URL
        public let isDefault: Bool
        let logins: [ProxyLogin]
        public let unreadable: [ProviderID: Set<URL>]
        public var hasLogins: Bool { !logins.isEmpty }
    }

    public struct Scan: Sendable {
        public var folders: [Folder]

        public init(folders: [Folder] = []) {
            self.folders = folders
        }

        public var logins: [ProxyLogin] {
            var seen: [ProviderID: Set<String>] = [:]
            return folders.flatMap(\.logins).filter { seen[$0.provider, default: []].insert($0.id).inserted }
        }

        public var unreadable: [ProviderID: Set<URL>] {
            folders.reduce(into: [:]) { $0.merge($1.unreadable, uniquingKeysWith: { $0.union($1) }) }
        }
    }

    public static func defaultFolder(home: URL = Paths.home) -> URL {
        home.appendingPathComponent(".cli-proxy-api", isDirectory: true).standardizedFileURL
    }

    public static func isDefaultFolder(_ url: URL, home: URL = Paths.home) -> Bool {
        url.resolvingSymlinksInPath().path == defaultFolder(home: home).resolvingSymlinksInPath().path
    }

    public static func find(
        home: URL = Paths.home, added: [URL] = AddedLoginFolders.urls(), previous: Scan = Scan()
    ) -> Scan {
        let root = defaultFolder(home: home)
        let resolvedRoot = root.resolvingSymlinksInPath().path
        var seen = Set<String>()
        let folders = ([root] + added).compactMap { url -> Folder? in
            let url = url.standardizedFileURL
            let isDefault = url.path == root.path
            guard seen.insert(url.path).inserted,
                  isDefault || url.resolvingSymlinksInPath().path != resolvedRoot else { return nil }
            let prior = previous.folders.first { $0.url.path == url.path }
            return scan(url, isDefault: isDefault, previous: prior)
        }
        return Scan(folders: folders)
    }

    public static func providers(in url: URL) -> [ProviderID] {
        Set(scan(url, isDefault: false)?.logins.map(\.provider) ?? []).sorted()
    }

    private static func scan(_ url: URL, isDefault: Bool, previous: Folder? = nil) -> Folder? {
        let names: [String]
        do {
            names = try FileManager.default.contentsOfDirectory(atPath: url.path)
        } catch {
            let error = error as NSError
            // A missing directory is gone. Other listing failures tell us nothing about its files.
            let missing = error.domain == NSCocoaErrorDomain
                && [NSFileNoSuchFileError, NSFileReadNoSuchFileError].contains(error.code)
            let underlying = error.userInfo[NSUnderlyingErrorKey] as? NSError
            let notDirectory = underlying?.domain == NSPOSIXErrorDomain && underlying?.code == Int(ENOTDIR)
            guard !missing, !notDirectory, let previous else { return nil }
            var unreadable = previous.unreadable
            let logins = previous.logins.map { login in
                var login = login
                login.isUnreadable = true
                unreadable[login.provider, default: []].insert(login.file)
                return login
            }
            return Folder(url: url, isDefault: isDefault, logins: logins, unreadable: unreadable)
        }
        let prior = Dictionary(uniqueKeysWithValues: (previous?.logins ?? []).map { ($0.file, $0) })
        var logins: [ProxyLogin] = []
        var unreadable: [ProviderID: Set<URL>] = [:]
        for name in names.sorted() {
            guard name.hasSuffix(".json"), let dash = name.firstIndex(of: "-"),
                  name[name.index(after: dash)...].count > ".json".count,
                  let provider = ProviderID(rawValue: String(name[..<dash])),
                  provider == .claude || provider == .codex else { continue }
            let file = url.appendingPathComponent(name, isDirectory: false)
            switch readFile(file, provider: provider, retry: prior[file] != nil) {
            case let .success((parsed?, mtime)):
                logins.append(ProxyLogin(
                    provider: provider, file: file, identity: parsed.identity, expiresAt: parsed.expiresAt,
                    generation: parsed.generation(mtime: mtime), isDefault: isDefault))
            case .success((nil, _)):
                break
            case let .failure(reason):
                if var older = prior[file] {
                    older.isUnreadable = true
                    logins.append(older)
                } else if reason == .notRegularFile {
                    continue
                }
                unreadable[provider, default: []].insert(file)
            }
        }
        guard isDefault || !logins.isEmpty || !unreadable.isEmpty else { return nil }
        return Folder(url: url, isDefault: isDefault, logins: logins, unreadable: unreadable)
    }

    static func parse(_ data: Data, prefix: String) -> Result<ParsedLogin?, ParseFailure> {
        guard data.count <= maxBytes else { return .failure(.tooLarge) }
        guard let value = try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed])
        else { return .failure(.notJSON) }
        guard let json = value as? [String: Any] else { return .failure(.notObject) }
        guard prefix == "claude" || prefix == "codex", json["type"] as? String == prefix
        else { return .failure(.typeMismatch) }

        if let disabled = json["disabled"] {
            guard let flag = disabled as? NSNumber, CFGetTypeID(flag) == CFBooleanGetTypeID()
            else { return .failure(.invalid("disabled")) }
            if flag.boolValue { return .success(nil) }
        }
        guard let token = nonEmpty(json["access_token"]) else { return .failure(.missing("access_token")) }
        guard HTTP.isHeaderSafe(token) else { return .failure(.invalid("access_token")) }
        guard let email = nonEmpty(json["email"]) else { return .failure(.missing("email")) }
        guard let rawExpiry = json["expired"] as? String, let expiry = parseISODate(rawExpiry)
        else { return .failure(.badExpiry) }
        if let refresh = json["last_refresh"], !(refresh is String) { return .failure(.invalid("last_refresh")) }

        let field = prefix == "claude" ? "organization_uuid" : "account_id"
        guard let organization = nonEmpty(json[field]) else { return .failure(.missing(field)) }
        if prefix == "codex", !HTTP.isHeaderSafe(organization) { return .failure(.invalid(field)) }
        if prefix == "claude", let name = json["organization_name"], !(name is String) {
            return .failure(.invalid("organization_name"))
        }
        let identity = LoginIdentity(
            email: email, organization: organization,
            organizationName: prefix == "claude" ? json["organization_name"] as? String : nil)
        return .success(ParsedLogin(
            identity: identity, accessToken: token, expiresAt: expiry, lastRefresh: json["last_refresh"] as? String))
    }

    private static func nonEmpty(_ value: Any?) -> String? {
        guard let value = value as? String, !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return value
    }

    fileprivate static func readFile(
        _ file: URL, provider: ProviderID, retry: Bool
    ) -> Result<(ParsedLogin?, String), ParseFailure> {
        let first = readFile(file, provider: provider)
        if retry, case .failure = first { return readFile(file, provider: provider) }
        return first
    }

    private static func readFile(_ file: URL, provider: ProviderID) -> Result<(ParsedLogin?, String), ParseFailure> {
        // Check the open descriptor, so a symlink or FIFO swapped in after listing can't redirect
        // or block the read. Even a growing file is read up to the size limit plus one byte.
        let fd = open(file.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { return .failure(errno == ELOOP ? .notRegularFile : .unreadable) }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }
        var info = stat()
        guard fstat(fd, &info) == 0 else { return .failure(.unreadable) }
        guard (info.st_mode & S_IFMT) == S_IFREG else { return .failure(.notRegularFile) }
        guard info.st_size <= maxBytes else { return .failure(.tooLarge) }
        let data: Data
        do {
            data = try handle.read(upToCount: maxBytes + 1) ?? Data()
        } catch {
            return .failure(.unreadable)
        }
        // An in-place write can change the token during the read. The caller retries a known
        // file before using it, so its Retry-After always refers to the generation it asked.
        var afterRead = stat()
        let modified = info.st_mtimespec
        guard fstat(fd, &afterRead) == 0, afterRead.st_size == info.st_size, data.count == info.st_size,
              afterRead.st_mtimespec.tv_sec == modified.tv_sec,
              afterRead.st_mtimespec.tv_nsec == modified.tv_nsec else { return .failure(.unreadable) }
        let mtime = "\(modified.tv_sec).\(modified.tv_nsec)"
        return parse(data, prefix: provider.rawValue).map { ($0, mtime) }
    }
}
