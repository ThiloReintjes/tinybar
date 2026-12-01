import Foundation
@testable import TinybarCore
import Testing

private let testToken = "test-token-not-real"
private let codexTestToken = "codex-test-token-not-real"
private let testEmail = "proxy@example.test"
private let expiry = "2099-01-01T10:00:00+01:00"

private func fields(_ provider: ProviderID = .claude) -> [String: Any] {
    [
        "type": provider.rawValue, "access_token": provider == .codex ? codexTestToken : testToken,
        "email": testEmail, "expired": expiry,
        "last_refresh": "first", "disabled": false,
        provider == .claude ? "organization_uuid" : "account_id": "test-org",
    ]
}

private func fixtureHome() throws -> URL {
    let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    try FileManager.default.createDirectory(at: CLIProxyAPI.defaultFolder(home: home), withIntermediateDirectories: true)
    return home
}

private func write(_ fields: [String: Any], to file: URL) throws {
    try JSONSerialization.data(withJSONObject: fields).write(to: file)
}

private func authFile(_ provider: ProviderID = .claude, in home: URL) -> URL {
    CLIProxyAPI.defaultFolder(home: home).appendingPathComponent("\(provider.rawValue)-fixture.json")
}

@Test func proxyDiscoveryReadsOnlyMatchingRegularAuthFiles() throws {
    let home = try fixtureHome()
    defer { try? FileManager.default.removeItem(at: home) }
    let folder = CLIProxyAPI.defaultFolder(home: home)
    let claude = authFile(in: home)
    var valid = fields()
    valid["unknown_field"] = ["anything": 1]
    valid["organization_name"] = "Example Org"
    try write(valid, to: claude)
    try write(fields(.codex), to: authFile(.codex, in: home))
    try write(["type": "claude", "disabled": true], to: folder.appendingPathComponent("claude-disabled.json"))
    for name in ["antigravity-unsupported.json", "notes.txt", "claude-.json"] {
        try Data().write(to: folder.appendingPathComponent(name))
    }
    try FileManager.default.createSymbolicLink(at: folder.appendingPathComponent("claude-link.json"), withDestinationURL: claude)
    try FileManager.default.createDirectory(at: folder.appendingPathComponent("codex-directory.json"), withIntermediateDirectories: false)
    let oversized = folder.appendingPathComponent("codex-oversized.json")
    try Data(repeating: 32, count: CLIProxyAPI.maxBytes + 1).write(to: oversized)

    let mtime = try claude.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
    let scan = CLIProxyAPI.find(home: home, added: [])
    #expect(scan.logins.count == 2)
    #expect(scan.unreadable == [.codex: [oversized]])
    #expect(scan.logins.map(\.provider) == [.claude, .codex])
    for login in scan.logins {
        #expect(login.identity.email == testEmail)
        #expect(login.identity.organization == "test-org")
        #expect(login.expiresAt == parseUTCTimestamp("2099-01-01T09:00:00Z"))
        #expect(login.id == "cliproxyapi:" + login.identity.accountID)
        #expect(!login.id.contains(testEmail))
    }
    #expect(scan.logins.first?.identity.organizationName == "Example Org")
    #expect(try claude.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate == mtime)
}

@Test func proxyAuthParserFailsClosedWithFieldReasons() throws {
    func failure(_ data: Data, prefix: String = "claude") -> CLIProxyAPI.ParseFailure? {
        guard case let .failure(reason) = CLIProxyAPI.parse(data, prefix: prefix) else { return nil }
        return reason
    }

    #expect(failure(Data("garbage".utf8)) == .notJSON)
    #expect(failure(Data("[]".utf8)) == .notObject)
    #expect(failure(Data(repeating: 32, count: CLIProxyAPI.maxBytes + 1)) == .tooLarge)
    let invalid: [(String, Any?, CLIProxyAPI.ParseFailure)] = [
        ("type", "codex", .typeMismatch),
        ("disabled", "false", .invalid("disabled")),
        ("disabled", 0, .invalid("disabled")),
        ("disabled", NSNull(), .invalid("disabled")),
        ("access_token", nil, .missing("access_token")),
        ("access_token", "synthetic\nheader", .invalid("access_token")),
        ("email", "", .missing("email")),
        ("expired", "bad", .badExpiry),
        ("expired", 123, .badExpiry),
        ("last_refresh", 123, .invalid("last_refresh")),
        ("organization_uuid", nil, .missing("organization_uuid")),
        ("organization_name", [], .invalid("organization_name")),
    ]
    for (field, value, reason) in invalid {
        var entry = fields()
        entry[field] = value
        let actual = failure(try JSONSerialization.data(withJSONObject: entry))
        #expect(actual == reason)
        #expect(!String(describing: actual).contains(testToken))
        #expect(!String(describing: actual).contains(testEmail))
    }
    var codex = fields(.codex)
    codex["account_id"] = nil
    #expect(failure(try JSONSerialization.data(withJSONObject: codex), prefix: "codex") == .missing("account_id"))
    codex["account_id"] = "not\nheader-safe"
    #expect(failure(try JSONSerialization.data(withJSONObject: codex), prefix: "codex") == .invalid("account_id"))
}

@Test func proxyAccountsMergeWithTheDefaultCLIIdentities() throws {
    let home = try fixtureHome()
    defer { try? FileManager.default.removeItem(at: home) }
    try write(fields(), to: authFile(in: home))
    try write(fields(.codex), to: authFile(.codex, in: home))

    let config = #"{"oauthAccount":{"emailAddress":"PROXY@example.test","organizationUuid":"TEST-ORG"}}"#
    let claude = try #require(ClaudeCredentials.identity(fromConfig: Data(config.utf8)))
    let payload = Data(#"{"email":"PROXY@example.test"}"#.utf8).base64EncodedString()
    let auth = #"{"tokens":{"access_token":"fake","id_token":"h.\#(payload).s","account_id":"TEST-ORG"}}"#
    let codex = try #require(CodexCredentials.identity(fromAuth: Data(auth.utf8)))

    for login in CLIProxyAPI.find(home: home, added: []).logins {
        let identity = login.provider == .claude ? claude : codex
        let window = LimitWindow(id: "weekly", title: "Weekly", usedPercent: 20, resetsAt: nil, durationSeconds: 604800)
        let reading = ProviderSnapshot(provider: login.provider, plan: "Example", windows: [window])
        let proxy = login.account(keeping: Account(id: identity.accountID, name: testEmail, snapshot: reading))
        #expect(identity.accountID == proxy.id)
        var main = Account(id: identity.accountID, name: identity.email, isActive: true, error: .loginExpired)
        let filled = try #require(AccountRoster.merge([main], [], [proxy]).first)
        #expect(filled.snapshot?.windows.first?.usedPercent == 20)
        #expect(filled.isActive)
        #expect(filled.error == nil)
        main.snapshot = reading
        main.snapshot?.windows[0].usedPercent = 40
        let recovered = AccountRoster.merge([main.usingFreshReading(from: proxy)], [proxy])
        #expect(recovered.count == 1)
        #expect(recovered.first?.snapshot?.windows.first?.usedPercent == 20)
        #expect(recovered.first?.error == nil)
        #expect(recovered.first?.isActive == true)
        #expect(recovered.first?.loginHint == proxy.loginHint)
        main.error = nil
        let combined = AccountRoster.merge([main.usingFreshReading(from: proxy)], [proxy])
        let pool = Pool(provider: login.provider, accounts: combined)
        #expect(pool.accounts.count == 1)
        #expect(pool.snapshot?.windows.first?.usedPercent == 40)
    }

    var other = fields()
    other["organization_uuid"] = "test-other-org"
    try write(other, to: CLIProxyAPI.defaultFolder(home: home).appendingPathComponent("claude-other.json"))
    let names = AccountRoster.merge(CLIProxyAPI.find(home: home, added: []).logins.filter { $0.provider == .claude }.map { $0.account() })
    #expect(names.map(\.displayName) == ["proxy@example.test · test-org", "proxy@example.test · test-other-org"])
}

@Test func proxyDirectoryListingFailureRetainsKnownAccountsAndCounts() throws {
    let home = try fixtureHome()
    defer { try? FileManager.default.removeItem(at: home) }
    let file = authFile(in: home)
    let folder = CLIProxyAPI.defaultFolder(home: home)
    let malformed = folder.appendingPathComponent("codex-unreadable.json")
    try write(fields(), to: file)
    try Data("{".utf8).write(to: malformed)
    let first = CLIProxyAPI.find(home: home, added: [])
    try FileManager.default.setAttributes([.posixPermissions: 0o300], ofItemAtPath: folder.path)
    defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder.path) }
    #expect(throws: (any Error).self) { try FileManager.default.contentsOfDirectory(atPath: folder.path) }
    let failed = CLIProxyAPI.find(home: home, added: [], previous: first)
    #expect(failed.logins.map(\.id) == first.logins.map(\.id))
    #expect(failed.logins.first?.isUnreadable == true)
    #expect(failed.unreadable == [.claude: [file], .codex: [malformed]])
    try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder.path)
    #expect(CLIProxyAPI.find(home: home, added: [], previous: failed).logins.first?.isUnreadable == false)
    try FileManager.default.removeItem(at: folder)
    #expect(CLIProxyAPI.find(home: home, added: [], previous: failed).folders.isEmpty)
    try Data().write(to: folder)
    #expect(CLIProxyAPI.find(home: home, added: [], previous: failed).folders.isEmpty)
}

@Test func proxyGenerationResetsTheWaitAndUnreadableFilesKeepTheirReading() throws {
    let home = try fixtureHome()
    defer { try? FileManager.default.removeItem(at: home) }
    let file = authFile(in: home)
    let now = Date()
    let until = now.addingTimeInterval(300)
    let stamp = now.addingTimeInterval(-3600)
    var entry = fields()
    try write(entry, to: file)
    try FileManager.default.setAttributes([.modificationDate: stamp], ofItemAtPath: file.path)
    let original = CLIProxyAPI.find(home: home, added: [])
    let first = try #require(original.logins.first)
    let same = try #require(CLIProxyAPI.find(home: home, added: []).logins.first)
    #expect(same.waits(until: until, forGeneration: first.generation, now: now))
    #expect(!same.waits(until: until, forGeneration: first.generation, now: until))
    entry["last_refresh"] = "second"
    try write(entry, to: file)
    try FileManager.default.setAttributes([.modificationDate: stamp], ofItemAtPath: file.path)
    let refreshed = try #require(CLIProxyAPI.find(home: home, added: []).logins.first)
    #expect(!refreshed.waits(until: until, forGeneration: first.generation, now: now))
    try FileManager.default.setAttributes([.modificationDate: now], ofItemAtPath: file.path)
    let rewritten = try #require(CLIProxyAPI.find(home: home, added: []).logins.first)
    #expect(!rewritten.waits(until: until, forGeneration: refreshed.generation, now: now))

    try Data("{".utf8).write(to: file)
    let scan = CLIProxyAPI.find(home: home, added: [], previous: original)
    let kept = try #require(scan.logins.first)
    #expect(scan.unreadable == [.claude: [file]])
    let reading = ProviderSnapshot(provider: .claude, plan: nil, windows: [], fetchedAt: now)
    let last = Account(id: kept.identity.accountID, name: testEmail, snapshot: reading)
    let stale = kept.account(keeping: last)
    #expect(stale.snapshot?.fetchedAt == now)
    #expect(stale.error == CLIProxyAPI.unreadableLogin)
    #expect(stale.isStale)
    #expect(CLIProxyAPI.find(home: home, added: []).logins.isEmpty)
    try FileManager.default.removeItem(at: file)
    #expect(CLIProxyAPI.find(home: home, added: [], previous: scan).logins.isEmpty)
}

@Test func proxyFoldersCanBeAddedAndDeduplicateInOrder() throws {
    let home = try fixtureHome()
    defer { try? FileManager.default.removeItem(at: home) }
    let added = home.appendingPathComponent("custom", isDirectory: true)
    let empty = home.appendingPathComponent("other", isDirectory: true)
    for folder in [added, empty] { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }
    try Data().write(to: empty.appendingPathComponent("notes.txt"))
    let defaultFile = authFile(in: home)
    let addedClaude = added.appendingPathComponent("claude-copy.json")
    let addedCodex = added.appendingPathComponent("codex-extra.json")
    try write(fields(), to: defaultFile)
    try write(fields(), to: addedClaude)
    #expect(AddedLoginFolders.providers(in: added) == [.claude])
    try write(fields(.codex), to: addedCodex)
    let scan = CLIProxyAPI.find(home: home, added: [added, empty, added, CLIProxyAPI.defaultFolder(home: home)])
    #expect(scan.folders.map(\.url) == [CLIProxyAPI.defaultFolder(home: home), added])
    #expect(scan.logins.map(\.file) == [defaultFile, addedCodex])
    let addedLogin = try #require(scan.logins.last)
    #expect(addedLogin.loginHint.contains("-codex-login and -config"))
    #expect(!addedLogin.loginHint.contains("`"))
    let alias = home.appendingPathComponent("proxy-alias", isDirectory: true)
    try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: CLIProxyAPI.defaultFolder(home: home))
    #expect(CLIProxyAPI.isDefaultFolder(alias, home: home))
    #expect(!CLIProxyAPI.isDefaultFolder(added, home: home))
    #expect(CLIProxyAPI.find(home: home, added: [alias]).folders.count == 1)
    let addedAlias = home.appendingPathComponent("custom-alias", isDirectory: true)
    try FileManager.default.createSymbolicLink(at: addedAlias, withDestinationURL: added)
    #expect(CLIProxyAPI.find(home: home, added: [added, addedAlias]).folders.map(\.url)
        == [CLIProxyAPI.defaultFolder(home: home), added, addedAlias])
    #expect(CLIProxyAPI.find(home: home, added: [], previous: scan).logins.map(\.file) == [defaultFile])
    try FileManager.default.removeItem(at: addedClaude)
    try FileManager.default.removeItem(at: addedCodex)
    #expect(CLIProxyAPI.find(home: home, added: [added], previous: scan).folders.count == 1)
    try Data("{".utf8).write(to: addedCodex)
    let unreadable = CLIProxyAPI.find(home: home, added: [added, empty])
    #expect(unreadable.folders.map(\.url) == [CLIProxyAPI.defaultFolder(home: home), added])
    #expect(unreadable.folders.last?.hasLogins == false)
    #expect(unreadable.unreadable == [.codex: [addedCodex]])
    let prompt = AddedLoginFolders.agentPrompt(domain: "com.example.tinybar")
    #expect(prompt.contains("auth-dir"))
    #expect(prompt.contains("cliproxyapi.conf"))
    #expect(prompt.contains("by name only"))
}

private final class ProxyUsageFixture: URLProtocol, @unchecked Sendable {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var calls: [URLRequest] = []

    static var requests: [URLRequest] { lock.withLock { calls } }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        Self.lock.withLock { Self.calls.append(request) }
        let url = request.url!
        let limited = request.value(forHTTPHeaderField: "Authorization") == "Bearer rate-limited-test-token"
        let body: String
        switch url.host {
        case "api.anthropic.com": body = #"{"five_hour":{"utilization":25}}"#
        case "chatgpt.com" where url.path.hasSuffix("/usage"):
            body = #"{"plan_type":"plus","rate_limit":{"primary_window":{"used_percent":35,"limit_window_seconds":18000}}}"#
        default: body = #"{"credits":[]}"#
        }
        let response = HTTPURLResponse(
            url: url, statusCode: limited ? 429 : 200, httpVersion: nil,
            headerFields: limited ? ["Retry-After": "600"] : nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
}

@Test func proxyFetchChecksExpiryAndIdentityBeforeUsingProviderEndpoints() async throws {
    let home = try fixtureHome()
    defer { try? FileManager.default.removeItem(at: home) }
    let config = URLSessionConfiguration.ephemeral
    config.protocolClasses = [ProxyUsageFixture.self]
    let session = URLSession(configuration: config)
    defer { session.invalidateAndCancel() }
    let file = authFile(in: home)
    var entry = fields()
    entry["expired"] = "2001-01-01T00:00:00Z"
    try write(entry, to: file)
    let expired = try #require(CLIProxyAPI.find(home: home, added: []).logins.first)
    let stale = expired.account()
    #expect(stale.error == .loginExpired)
    #expect(stale.loginHint?.contains("cliproxyapi -claude-login") == true)
    await #expect(throws: ProviderError.loginExpired) {
        try await ProxyLogin.Source(login: expired, session: session).fetch()
    }

    entry["expired"] = expiry
    entry["email"] = "replacement@example.test"
    try write(entry, to: file)
    await #expect(throws: CLIProxyAPI.unreadableLogin) {
        try await ProxyLogin.Source(login: expired, session: session).fetch()
    }
    #expect(ProxyUsageFixture.requests.isEmpty)

    try write(fields(.codex), to: authFile(.codex, in: home))
    let logins = CLIProxyAPI.find(home: home, added: []).logins
    let claude = try #require(logins.first { $0.provider == .claude })
    let codex = try #require(logins.first { $0.provider == .codex })
    let claudeReading = try await ProxyLogin.Source(login: claude, session: session).fetch()
    let codexReading = try await ProxyLogin.Source(login: codex, session: session).fetch()
    #expect(claudeReading.source == .cli)
    #expect(claudeReading.plan == nil)
    #expect(claudeReading.windows.first?.remainingPercent == 75)
    #expect(codexReading.source == .cli)
    #expect(codexReading.plan == "Plus")
    #expect(codexReading.windows.first?.remainingPercent == 65)
    let requests = ProxyUsageFixture.requests
    #expect(requests.count == 3)
    for (host, path, token, accountID) in [
        ("api.anthropic.com", "/api/oauth/usage", testToken, nil as String?),
        ("chatgpt.com", "/backend-api/wham/usage", codexTestToken, "test-org"),
        ("chatgpt.com", "/backend-api/wham/rate-limit-reset-credits", codexTestToken, "test-org"),
    ] {
        let request = try #require(requests.first { $0.url?.host == host && $0.url?.path == path })
        #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer " + token)
        #expect(request.value(forHTTPHeaderField: "ChatGPT-Account-Id") == accountID)
    }

    // A login that renewed after discovery must keep the wait requested for the new token.
    entry["last_refresh"] = "renewed"
    entry["access_token"] = "rate-limited-test-token"
    try write(entry, to: file)
    let reading = await ProxyLogin.Source(login: claude, session: session).fetchReading()
    #expect(throws: ProviderError.rateLimited(retryAfter: 600)) { try reading.outcome.get() }
    let renewed = try #require(CLIProxyAPI.find(home: home, added: []).logins.first { $0.provider == .claude })
    let usedGeneration = try #require(reading.generation)
    #expect(usedGeneration != claude.generation)
    #expect(usedGeneration == renewed.generation)
    let now = Date()
    #expect(renewed.waits(until: now.addingTimeInterval(600), forGeneration: usedGeneration, now: now))
}
