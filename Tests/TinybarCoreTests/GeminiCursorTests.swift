import Foundation
import os
import SQLite3
@testable import TinybarCore
import Testing

// MARK: Gemini (agy usage report)

private let agyReport = #"""
{"conversation_id":"","status":"SUCCESS","response":"…","command":{"name":"usage","data":{"groups":[
 {"name":"Gemini Models","buckets":[
  {"id":"gemini-weekly","name":"Weekly Limit Remaining","window":"weekly","remaining_fraction":0.8,"reset_time":"2026-10-07T11:50:26Z"},
  {"id":"gemini-5h","name":"Five Hour Limit Remaining","window":"5h","remaining_fraction":0.25,"reset_time":"2026-09-30T16:50:26Z"}]},
 {"name":"Claude and GPT models","buckets":[
  {"id":"3p-weekly","name":"Weekly Limit Remaining","window":"weekly","remaining_fraction":1,"reset_time":"1970-01-01T00:00:00Z"},
  {"id":"3p-5h","name":"Five Hour Limit Remaining","window":"5h","remaining_fraction":0.5}]}]}}}
"""#

@Test func mapsAntigravityUsageReport() throws {
    let s = try AntigravityCLI.snapshot(fromUsageReport: Data(agyReport.utf8))
    #expect(s.provider == .gemini)
    #expect(s.source == .cliProcess)
    #expect(s.windows.map(\.id) == ["session", "weekly", "third-party-session", "third-party-weekly"])
    #expect(s.windows[0].kind == .session && !s.windows[0].isModelSpecific)
    #expect(s.windows[0].remainingPercent == 25)
    #expect(s.windows[1].remainingPercent == 80)
    #expect(s.windows[2].title == "Claude & GPT 5-hour" && s.windows[2].isModelSpecific)
    #expect(s.windows[2].resetsAt == nil)
    #expect(s.windows[3].resetsAt == nil, "an unused bucket's 1970 reset means its window hasn't started")
    #expect(s.windows[1].resetsAt == parseISODate("2026-10-07T11:50:26Z"))
}

@Test func antigravityFailureIsNotASnapshot() {
    let signedOut = #"{"status":"ERROR","response":"Please sign in to continue"}"#
    #expect(throws: ProviderError.loginExpired) { try AntigravityCLI.snapshot(fromUsageReport: Data(signedOut.utf8)) }
    #expect(throws: ProviderError.self) { try AntigravityCLI.snapshot(fromUsageReport: Data("not json".utf8)) }
    #expect(AntigravityCLI.failure(stderr: "Error: Please sign in to view account usage.\n") == .loginExpired)
    #expect(AntigravityCLI.failure(stderr: #"error: unexpected argument "usage""#) == .unexpected("Update Antigravity CLI to 1.5.22 or newer to see limits"))
    #expect(AntigravityCLI.failure(stderr: "") == .unexpected("agy exited without a usage report"))
    #expect(AntigravityCLI.failure(stderr: "Offline\nmore details") == .unexpected("agy usage: Offline"))
}

// MARK: Cursor (usage-summary)

private func cursorSummary(_ json: String) throws -> ProviderSnapshot {
    CursorUsageAPI.snapshot(from: try JSONDecoder().decode(CursorUsageAPI.Summary.self, from: Data(json.utf8)))
}

@Test func mapsCursorPlanUsage() throws {
    let s = try cursorSummary(#"""
    {"membershipType":"pro","billingCycleStart":"2026-09-23T10:27:04.000Z","billingCycleEnd":"2026-10-23T10:27:04.000Z",
     "individualUsage":{"plan":{"enabled":true,"used":388,"limit":2000,"totalPercentUsed":19.4,"autoPercentUsed":2.5,"apiPercentUsed":36.3},
                        "onDemand":{"enabled":true,"used":450,"limit":1000}}}
    """#)
    #expect(s.plan == "Pro")
    #expect(s.windows.map(\.id) == ["monthly", "monthly-auto", "monthly-api"])
    #expect(abs(s.windows[0].remainingPercent - 80.6) < 0.001)
    #expect(s.windows[0].resetsAt == parseISODate("2026-10-23T10:27:04.000Z"))
    #expect(s.windows[0].durationSeconds == 30 * 86400)
    #expect(s.windows[0].kind == .other)
    #expect(s.windows[1].isModelSpecific && s.windows[2].isModelSpecific)
    #expect(s.extraUsage == ExtraUsageSpend(used: 4.5, limit: 10, currency: "USD"))
}

@Test func cursorFallsBackToCentsAndTeamPool() throws {
    let cents = try cursorSummary(#"{"individualUsage":{"plan":{"used":500,"limit":2000}}}"#)
    #expect(cents.windows.map(\.remainingPercent) == [75])
    let pooled = try cursorSummary(#"{"membershipType":"enterprise","teamUsage":{"pooled":{"used":100,"limit":400}}}"#)
    #expect(pooled.windows.map(\.remainingPercent) == [75])
    #expect(pooled.plan == "Enterprise")
    let unlimited = try cursorSummary(#"{"isUnlimited":true,"individualUsage":{"plan":{"totalPercentUsed":10}}}"#)
    #expect(unlimited.windows.isEmpty)
}

@Test func cursorFallsBackToTeamOnDemandSpend() throws {
    let team = try cursorSummary(#"{"teamUsage":{"onDemand":{"enabled":true,"used":450,"limit":1000}}}"#)
    #expect(team.extraUsage == ExtraUsageSpend(used: 4.5, limit: 10, currency: "USD"))
    let individual = try cursorSummary(#"{"individualUsage":{"onDemand":{"enabled":true,"used":100}},"teamUsage":{"onDemand":{"enabled":true,"used":450}}}"#)
    #expect(individual.extraUsage?.used == 1)
    let disabled = try cursorSummary(#"{"teamUsage":{"onDemand":{"enabled":false,"used":0}}}"#)
    #expect(disabled.extraUsage == nil)
    let priorSpend = try cursorSummary(#"{"teamUsage":{"onDemand":{"enabled":false,"used":450}}}"#)
    #expect(priorSpend.extraUsage?.used == 4.5)
}

@Test func cursorAppTokenBecomesSessionCookie() {
    func b64(_ s: String) -> String {
        Data(s.utf8).base64EncodedString().replacingOccurrences(of: "=", with: "")
            .replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
    }
    let token = "h.\(b64(#"{"sub":"auth0|user_ABC123","exp":4102444800}"#)).sig"
    #expect(CursorAppAuth.cookieHeader(accessToken: token) == "WorkosCursorSessionToken=user_ABC123%3A%3A\(token)")
    let bad = "h.\(b64(#"{"sub":"auth0|x;y"}"#)).sig"
    #expect(CursorAppAuth.cookieHeader(accessToken: bad) == nil)
    #expect(CursorAppAuth.decode(Data("\"tok\"".utf8)) == "tok")
    #expect(CursorAppAuth.decode("tok".data(using: .utf16LittleEndian)!) == "tok")
}

// Generated with OpenSSL using PBKDF2-SHA1("password", "saltysalt", 1003).
private let cursorFixtureJWT = "h.eyJzdWIiOiJhdXRoMHxmaXh0dXJlIiwiZXhwIjo0MTAyNDQ0ODAwfQ.sig"
private let cursorFixtureEncrypted = "cursor-safe-storage:v1:djEwrS58+0ZzxnKlwnrprtUXHiXXTvJ/CUpQ5ZpzulDtMs4Qqd5bRbZ7LeSisrH1fnUdrkJ/jvzInMosAUPAt0gO8A=="
private let cursorFixturePassword = Data("password".utf8)
private let cursorKeychainDenied = ProviderError.unexpected(
    "Allow Keychain access for 'Cursor Safe Storage' and relaunch Tinybar.")

@Test func cursorSafeStorageEnvelopes() throws {
    let cache = SafeStorage.Cache()
    func resolve(_ stored: String, now: Date = Date(timeIntervalSince1970: 0), password: Data = cursorFixturePassword) throws -> String {
        try CursorAppAuth.resolve(stored, now: now, readPassword: { _, _ in password }, cache: cache, mayPrompt: true)
    }
    #expect(try resolve(cursorFixtureEncrypted) == cursorFixtureJWT)
    #expect(throws: ProviderError.loginExpired) {
        try resolve(cursorFixtureEncrypted, now: Date(timeIntervalSince1970: 4102444770))
    }
    #expect(try CursorAppAuth.resolve(cursorFixtureJWT, readPassword: { _, _ in
        Issue.record("A plaintext token must never read a Safe Storage key")
        return nil
    }, cache: cache, mayPrompt: true) == cursorFixtureJWT)

    let malformed = ProviderError.unexpected("Couldn't read Cursor's encrypted login. Open Cursor and sign in again.")
    for value in [
        "cursor-safe-storage:v1:!!!",
        cursorFixtureEncrypted.replacingOccurrences(of: ":v1:", with: ":v2:"),
        "cursor-safe-storage:v1:" + Data(repeating: 0, count: 19).base64EncodedString(),
        "cursor-safe-storage:v1:" + Data("v10short".utf8).base64EncodedString(),
        "cursor-safe-storage:v1:" + Data("v10".utf8).base64EncodedString(),
    ] {
        #expect(throws: malformed) {
            try CursorAppAuth.resolve(value, readPassword: { _, _ in
                Issue.record("A malformed envelope must never read a Safe Storage key")
                return nil
            }, cache: SafeStorage.Cache(), mayPrompt: true)
        }
    }
    #expect(throws: malformed) {
        try CursorAppAuth.resolve(cursorFixtureEncrypted, readPassword: { _, _ in Data("wrong".utf8) },
                                  cache: SafeStorage.Cache(), mayPrompt: true)
    }
}

@Test func cursorUsesLegacySafeStorageAccountAfterWrongKey() throws {
    var accounts: [String] = []
    let cache = SafeStorage.Cache()
    for _ in 0..<2 {
        let token = try CursorAppAuth.resolve(cursorFixtureEncrypted, readPassword: { service, account in
            #expect(service == "Cursor Safe Storage")
            accounts.append(account)
            return account == "Cursor" ? cursorFixturePassword : Data("wrong".utf8)
        }, cache: cache, mayPrompt: true)
        #expect(token == cursorFixtureJWT)
    }
    #expect(accounts == ["Cursor Key", "Cursor"])
}

@Test func safeStorageSeparatesBrowserAndCursorKeys() {
    let cache = SafeStorage.Cache()
    var reads: [String] = []
    func key(_ service: String, _ account: String) -> Data? {
        SafeStorage.key(service: service, account: account, readPassword: { _, account in
            reads.append(account)
            return account == "Cursor Key" ? nil : cursorFixturePassword
        }, cache: cache)
    }
    for _ in 0..<2 {
        #expect(key("Cursor Safe Storage", "Cursor Key") == nil)
        #expect(key("Chrome Safe Storage", "Chrome") != nil)
        #expect(key("Cursor Safe Storage", "Cursor") != nil)
    }
    #expect(reads == ["Cursor Key", "Chrome", "Cursor"])
}

@Test func cursorDeniedKeyIsCached() async {
    let reads = OSAllocatedUnfairLock(initialState: [String]())
    let provider = CursorProvider(
        session: cursorFixtureSession(), storedToken: { cursorFixtureEncrypted }, browserCookie: { _ in nil },
        password: { _, account in
            reads.withLock { $0.append(account) }
            return nil
        },
        cache: SafeStorage.Cache(), isOptedIn: { true })
    for _ in 0..<2 {
        await #expect(throws: cursorKeychainDenied) { try await provider.fetch() }
    }
    #expect(reads.withLock { $0 } == ["Cursor Key", "Cursor"])
}

@Test func cursorAutoDetectionDoesNotReadKeychainOrBrowser() async {
    let cases: [(String?, ProviderError)] = [
        (cursorFixtureEncrypted, CursorProvider.keychainConsentRequired),
        (nil, .notConfigured),
        ("h.eyJleHAiOjB9.sig", .loginExpired),
    ]
    for (stored, error) in cases {
        let provider = CursorProvider(
            session: cursorFixtureSession(), storedToken: { stored },
            browserCookie: { _ in Issue.record("Unexpected browser lookup"); return nil },
            password: { _, _ in Issue.record("Unexpected Keychain lookup"); return nil },
            cache: SafeStorage.Cache(), isOptedIn: { false })
        #expect(provider.isConfigured() == (stored != nil))
        await #expect(throws: error) { try await provider.fetch() }
    }
}

@Test func cursorFetchesPlaintextAppLoginWithoutKeychain() async throws {
    let provider = CursorProvider(
        session: cursorFixtureSession(), storedToken: { cursorFixtureJWT },
        browserCookie: { _ in Issue.record("Unexpected browser lookup"); return nil },
        password: { _, _ in Issue.record("Unexpected Keychain lookup"); return nil },
        cache: SafeStorage.Cache(), isOptedIn: { false })
    #expect(try await provider.fetch().source == .cli)
}

@Test func cursorFetchesAppAndFallsBackAfterDenial() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: root) }
    let db = root.appendingPathComponent("state.vscdb")
    do {
        var handle: OpaquePointer?
        let opened = sqlite3_open(db.path, &handle)
        defer { sqlite3_close(handle) }
        try #require(opened == SQLITE_OK)
        try #require(sqlite3_exec(handle, """
            CREATE TABLE ItemTable (key TEXT, value TEXT);
            INSERT INTO ItemTable VALUES ('cursorAuth/accessToken', '\(cursorFixtureEncrypted)');
            """, nil, nil, nil) == SQLITE_OK)
    }

    for optedIn in [true, false] {
        let app = CursorProvider(
            session: cursorFixtureSession(), storedToken: { CursorAppAuth.storedAccessToken(db: db) },
            browserCookie: { _ in Issue.record("The app login must win"); return nil },
            password: { service, account in
                #expect(service == "Cursor Safe Storage")
                #expect(account == "Cursor Key")
                return cursorFixturePassword
            },
            cache: SafeStorage.Cache(), isOptedIn: { optedIn })
        let snapshot = try await app.fetch(userInitiated: !optedIn)
        #expect(snapshot.source == .cli)
        #expect(snapshot.plan == "Pro")
        if !optedIn {
            await #expect(throws: CursorProvider.keychainConsentRequired) { try await app.fetch() }
        }

        let denied = CursorProvider(
            session: cursorFixtureSession(), storedToken: { cursorFixtureEncrypted },
            browserCookie: { domain in
                #expect(optedIn)
                #expect(domain == "cursor.com")
                return "browser-fixture"
            },
            password: { _, _ in nil },
            cache: SafeStorage.Cache(), isOptedIn: { optedIn })
        if optedIn {
            #expect(try await denied.fetch().source == .browser)
        } else {
            await #expect(throws: cursorKeychainDenied) { try await denied.fetch(userInitiated: true) }
        }
    }
}

private func cursorFixtureSession() -> URLSession {
    let config = URLSessionConfiguration.ephemeral
    config.protocolClasses = [CursorFixtureProtocol.self]
    return URLSession(configuration: config)
}

private final class CursorFixtureProtocol: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        #expect(request.url?.absoluteString == "https://cursor.com/api/usage-summary")
        #expect(request.httpMethod == "GET")
        let name = "WorkosCursorSessionToken"
        let cookie = request.value(forHTTPHeaderField: "Cookie")
        #expect(cookie == "\(name)=fixture%3A%3A\(cursorFixtureJWT)" || cookie == "\(name)=browser-fixture")
        let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(#"{"membershipType":"pro"}"#.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
}
