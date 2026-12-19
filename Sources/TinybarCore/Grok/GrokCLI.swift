import Foundation

/// The CLI's own `/usage`, for when the default login it keeps has expired. Started, the CLI renews
/// that login before it answers, so Tinybar never touches the refresh token (ADR 0018).
struct GrokCLI: Sendable {
    /// Delays retries after a failure so a revoked login, a missing `grok` binary or an offline Mac
    /// doesn't start the CLI on every refresh. Clears immediately when `auth.json` changes.
    actor Backoff {
        static let initialDelay: TimeInterval = 15 * 60
        static let maxDelay: TimeInterval = 6 * 3600

        private var failures = 0
        private var retryAt: Date = .distantPast
        private var fingerprint: String?

        func permitsAttempt(for fingerprint: String, at now: Date) -> Bool {
            if self.fingerprint != fingerprint {
                reset()
                return true
            }
            return now >= retryAt
        }

        func recordFailure(for fingerprint: String, at now: Date) {
            if self.fingerprint != fingerprint {
                failures = 0
                self.fingerprint = fingerprint
            }
            let delay = min(Self.initialDelay * pow(2.0, Double(min(failures, 10))), Self.maxDelay)
            failures += 1
            retryAt = now.addingTimeInterval(delay)
        }

        func reset() {
            failures = 0
            retryAt = .distantPast
            fingerprint = nil
        }
    }

    /// The `_x.ai/billing` result, from a CLI using the login in that Grok home.
    var billing: @Sendable (_ logins: GrokLogins) async throws -> Data

    static let installed = GrokCLI { logins in
        guard let executable = locate() else { throw ProviderError.notConfigured }
        return try await Task.detached(priority: .utility) { try run(executable: executable, logins: logins) }.value
    }

    static func run(executable: String, logins: GrokLogins, timeout: TimeInterval = 30) throws -> Data {
        var env = logins.env
        env["GROK_HOME"] = logins.home.path
        // Its background updater would outlive the run and could replace the user's CLI.
        env["GROK_DISABLE_AUTOUPDATER"] = "1"
        env["PATH"] = Paths.cliPATH(inherited: env["PATH"])
        // A private empty directory, so no project's files are looked through, as for agy.
        let workDir = FileManager.default.temporaryDirectory.appendingPathComponent("tinybar-grok-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: workDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: workDir) }
        return try StdioRPC.run(
            name: "grok agent", executable: executable, arguments: ["agent", "--no-leader", "stdio"], environment: env, directory: workDir,
            // `--no-leader`: a leader would start a daemon outside the process group.
            // Until the deadline to exit by itself: a renewal in flight can take 5 s, and killing it
            // mid-write could spend the one-use refresh token.
            timeout: timeout, grace: timeout
        ) { rpc in
            try rpc.send(["jsonrpc": "2.0", "id": 1, "method": "initialize", "params": ["protocolVersion": 1, "clientCapabilities": [String: Any]()]])
            _ = try rpc.response(id: 1)
            try rpc.send(["jsonrpc": "2.0", "id": 2, "method": "_x.ai/billing", "params": [String: Any]()])
            return try rpc.result(id: 2)
        }
    }

    /// Where the installer puts it, then where a package manager would.
    static func locate(home: URL = Paths.home) -> String? {
        let installed = home.appendingPathComponent(".grok/bin/grok").path
        return FileManager.default.isExecutableFile(atPath: installed) ? installed : Paths.locateCLI("grok", home: home)
    }

    func fetch(_ logins: GrokLogins, now: @Sendable () -> Date = Date.init) async throws -> ProviderSnapshot {
        let data = try await billing(logins)
        guard let answer = try? JSONDecoder().decode(Answer.self, from: data) else {
            throw ProviderError.unexpected("Unexpected Grok usage response")
        }
        var snapshot = try GrokUsageAPI.snapshot(from: GrokUsageAPI.Report(config: answer.config), plan: GrokLogins.text(answer.tier), now: now())
        snapshot.source = .cliProcess
        return snapshot
    }

    /// The report the API gives, with the plan the CLI adds from its settings.
    private struct Answer: Decodable {
        var config: GrokUsageAPI.Config?
        var tier: String?
        enum CodingKeys: String, CodingKey { case config, tier = "subscription_tier" }

        init(from decoder: any Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            config = try c.decodeIfPresent(GrokUsageAPI.Config.self, forKey: .config)
            // Without the plan's name, the limits still count.
            tier = try? c.decode(String.self, forKey: .tier)
        }
    }
}
