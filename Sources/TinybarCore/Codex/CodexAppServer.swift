import Foundation

/// Fallback source: asks a short-lived `codex app-server` (sandboxed read-only, no approvals) for
/// rate limits over JSON-RPC, then terminates it. Lets the CLI use and refresh its own login.
enum CodexAppServer {
    struct Response: Decodable {
        var rateLimits: Snapshot
        var rateLimitsByLimitId: [String: Snapshot]?
        var rateLimitResetCredits: ResetCredits?
    }

    struct Snapshot: Decodable {
        var limitId: String?
        var limitName: String?
        var primary: Window?
        var secondary: Window?
        var credits: CreditsWire?
        var planType: String?
    }

    struct Window: Decodable {
        var usedPercent: Double
        var windowDurationMins: Int?
        var resetsAt: Int?
    }

    struct CreditsWire: Decodable {
        var hasCredits: Bool
        var unlimited: Bool
        var balance: String?
    }

    struct ResetCredits: Decodable {
        var credits: [ResetCredit]
    }

    struct ResetCredit: Decodable {
        var id: String
        var status: String
        var expiresAt: Int?
        var title: String?
    }

    static func fetch(timeout: TimeInterval = 15) async throws -> ProviderSnapshot {
        guard let executable = locateCodex() else { throw ProviderError.notConfigured }
        let result = try await Task.detached(priority: .utility) {
            try runRPC(executable: executable, timeout: timeout)
        }.value
        return snapshot(from: result)
    }

    static func snapshot(from r: Response, now: Date = Date()) -> ProviderSnapshot {
        var windows: [LimitWindow] = []
        var seen = Set<String>()
        let main = r.rateLimits
        let extras = (r.rateLimitsByLimitId ?? [:])
            .filter { $0.key != (main.limitId ?? "codex") }
            .sorted { $0.key < $1.key }
        for (snapshot, isExtra, key) in [(main, false, "codex")] + extras.map({ ($0.value, true, $0.key) }) {
            let name = isExtra ? (snapshot.limitName ?? snapshot.limitId ?? key) : nil
            let prefix = name.map(CodexUsageAPI.slugify)
            for (w, fallbackID) in [(snapshot.primary, "primary"), (snapshot.secondary, "secondary")] {
                guard let w else { continue }
                let seconds = w.windowDurationMins.flatMap { minutes -> Int? in
                    let (seconds, overflow) = minutes.multipliedReportingOverflow(by: 60)
                    return overflow || seconds <= 0 ? nil : seconds
                }
                let base = WindowKind(durationSeconds: seconds).idComponent ?? fallbackID
                let id = prefix.map { "\($0)-\(base)" } ?? base
                guard seen.insert(id).inserted else { continue }
                let title = WindowKind.title(durationSeconds: seconds)
                windows.append(LimitWindow(
                    id: id,
                    title: name.map { "\($0) \(title)" } ?? title,
                    usedPercent: min(max(w.usedPercent, 0), 100),
                    resetsAt: w.resetsAt.map { Date(timeIntervalSince1970: TimeInterval($0)) },
                    durationSeconds: seconds,
                    isModelSpecific: isExtra))
            }
        }
        let credits = main.credits.map {
            Credits(hasCredits: $0.hasCredits, unlimited: $0.unlimited, balance: $0.balance.flatMap(Double.init))
        }
        let banked = r.rateLimitResetCredits?.credits.map {
            BankedReset(
                id: $0.id, title: $0.title, status: $0.status,
                expiresAt: $0.expiresAt.map { Date(timeIntervalSince1970: TimeInterval($0)) })
        }
        return ProviderSnapshot(
            provider: .codex,
            plan: main.planType.map(CodexUsageAPI.formatPlan),
            windows: windows,
            credits: credits,
            bankedResets: banked,
            source: .cliProcess,
            fetchedAt: now)
    }

    // MARK: Process

    static func locateCodex() -> String? {
        let fm = FileManager.default
        let candidates = Paths.cliDirectories(systemFirst: true).map { "\($0)/codex" } + [
            "/Applications/ChatGPT.app/Contents/Resources/codex-cli/bin/codex",
            "/Applications/Codex.app/Contents/Resources/codex",
        ]
        return candidates.first { fm.isExecutableFile(atPath: $0) }
    }

    static func runRPC(executable: String, timeout: TimeInterval) throws -> Response {
        var env = ProcessInfo.processInfo.environment
        env["PATH"] = Paths.cliPATH(inherited: env["PATH"])
        let result = try StdioRPC.run(
            name: "codex app-server", executable: executable, arguments: ["-s", "read-only", "-a", "never", "app-server"],
            environment: env, timeout: timeout
        ) { rpc in
            try rpc.send(["id": 1, "method": "initialize", "params": ["clientInfo": ["name": "tinybar", "version": "0.1.0"]]])
            _ = try rpc.response(id: 1)
            try rpc.send(["method": "initialized", "params": [String: Any]()])
            try rpc.send(["id": 2, "method": "account/rateLimits/read", "params": [String: Any]()])
            return try rpc.result(id: 2)
        }
        do {
            return try JSONDecoder().decode(Response.self, from: result)
        } catch {
            throw ProviderError.unexpected("Unexpected codex app-server response")
        }
    }
}
