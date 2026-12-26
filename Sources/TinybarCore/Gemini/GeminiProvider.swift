import Foundation

/// Gemini limits via the Antigravity CLI (`agy`). Google stopped serving Gemini CLI OAuth to
/// individual, AI Pro and Ultra accounts in June 2026; Antigravity is where those quotas live now.
///
/// Source: a short-lived `agy usage --json`, the quota probe Antigravity added in 1.5.22. No model
/// turn, no tokens spent; it uses and refreshes the CLI's own login and exits. Same shape as the
/// `codex app-server` fallback: Tinybar never touches Google tokens itself. The older `agy -p /usage`
/// route opens an interactive Google sign-in when logged out instead of failing.
public struct GeminiProvider: UsageProvider {
    public let id = ProviderID.gemini

    public init() {}

    public func isConfigured() -> Bool {
        AntigravityCLI.locate() != nil
            && FileManager.default.fileExists(atPath: AntigravityCLI.stateDir.path)
    }

    public func fetch() async throws -> ProviderSnapshot {
        guard let executable = AntigravityCLI.locate() else { throw ProviderError.notConfigured }
        let output = try await Task.detached(priority: .utility) {
            try AntigravityCLI.runUsage(executable: executable)
        }.value
        return try AntigravityCLI.snapshot(fromUsageReport: output)
    }
}

enum AntigravityCLI {
    static var stateDir: URL { Paths.home.appendingPathComponent(".gemini/antigravity-cli", isDirectory: true) }

    static func locate() -> String? {
        Paths.locateCLI("agy")
    }

    // MARK: Report

    struct Report: Decodable {
        var status: String?
        var response: String?
        var command: Command?

        struct Command: Decodable {
            var name: String?
            var data: DataBlock?
        }

        struct DataBlock: Decodable {
            var groups: [Group]?
        }

        struct Group: Decodable {
            var name: String
            var buckets: [Bucket]?
        }

        struct Bucket: Decodable {
            var id: String?
            var name: String?
            var window: String?
            var remainingFraction: Double?
            var resetTime: String?

            enum CodingKeys: String, CodingKey {
                case id, name, window
                case remainingFraction = "remaining_fraction"
                case resetTime = "reset_time"
            }
        }
    }

    /// Groups as Antigravity reports them: "Gemini Models" is the Gemini quota; "Claude and GPT
    /// models" is Antigravity's separate allowance for third-party models, shown as model-specific.
    static func snapshot(fromUsageReport data: Data, now: Date = Date()) throws -> ProviderSnapshot {
        guard let report = try? JSONDecoder().decode(Report.self, from: data) else {
            throw ProviderError.unexpected("agy returned no usage report (update Antigravity CLI)")
        }
        guard report.status == "SUCCESS", report.command?.name == "usage",
              let groups = report.command?.data?.groups, !groups.isEmpty
        else {
            let text = (report.response ?? "").lowercased()
            if ["sign in", "log in", "login", "auth", "credential"].contains(where: text.contains) {
                throw ProviderError.loginExpired
            }
            throw ProviderError.unexpected("agy usage report failed")
        }

        var windows: [LimitWindow] = []
        for group in groups {
            let isGemini = group.name.lowercased().hasPrefix("gemini")
            let prefix = isGemini ? nil : "third-party"
            let label = isGemini ? nil : "Claude & GPT"
            for bucket in group.buckets ?? [] {
                guard let fraction = bucket.remainingFraction else { continue }
                let seconds: Int? = switch bucket.window {
                case "5h": 5 * 3600
                case "weekly": 7 * 86400
                default: nil
                }
                let kind = WindowKind(durationSeconds: seconds)
                // A bucket nobody has used yet reports the Unix epoch: its window hasn't started.
                let resetsAt = bucket.resetTime.flatMap(parseISODate).flatMap { $0.timeIntervalSince1970 > 0 ? $0 : nil }
                let base = kind.idComponent ?? bucket.id ?? bucket.window ?? "limit"
                let title = WindowKind.title(durationSeconds: seconds)
                windows.append(LimitWindow(
                    id: prefix.map { "\($0)-\(base)" } ?? base,
                    title: label.map { "\($0) \(title)" } ?? title,
                    usedPercent: min(max((1 - fraction) * 100, 0), 100),
                    resetsAt: resetsAt,
                    durationSeconds: seconds,
                    isModelSpecific: !isGemini))
            }
        }
        // Gemini first, 5-hour before weekly, like the other cards.
        windows.sort { a, b in
            if a.isModelSpecific != b.isModelSpecific { return !a.isModelSpecific }
            return (a.durationSeconds ?? .max) < (b.durationSeconds ?? .max)
        }
        return ProviderSnapshot(provider: .gemini, plan: nil, windows: windows, source: .cliProcess, fetchedAt: now)
    }

    // MARK: Process

    static let maxOutput = 1 << 20
    static let minimumVersion = "1.5.22"

    /// Reads why `agy usage` printed no report: it says so on stderr and exits non-zero.
    static func failure(stderr: String) -> ProviderError {
        if stderr.localizedCaseInsensitiveContains("please sign in") { return .loginExpired }
        if stderr.contains(#"unexpected argument "usage""#) {
            return .unexpected("Update Antigravity CLI to \(minimumVersion) or newer to see limits")
        }
        let line = stderr.split(whereSeparator: \.isNewline).first.map(String.init) ?? ""
        return .unexpected(line.isEmpty ? "agy exited without a usage report" : "agy usage: \(line.prefix(200))")
    }

    /// Runs `agy usage --json` in a private empty directory, with logging off (agy otherwise keeps a
    /// log file per run), stdin closed and stderr in a file there (so a chatty stderr can't block
    /// stdout), and kills the process group if it hangs.
    static func runUsage(executable: String, timeout: TimeInterval = 45) throws -> Data {
        let workDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("tinybar-agy-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: workDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: workDir) }
        let stderrURL = workDir.appendingPathComponent("stderr")
        FileManager.default.createFile(atPath: stderrURL.path, contents: nil, attributes: [.posixPermissions: 0o600])
        let stderrHandle = try? FileHandle(forWritingTo: stderrURL)
        defer { try? stderrHandle?.close() }

        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        // The log flag is a global one, so it has to come before the subcommand.
        process.arguments = ["--log-file", "/dev/null", "usage", "--json"]
        process.currentDirectoryURL = workDir
        var env = ProcessInfo.processInfo.environment
        env["PATH"] = Paths.cliPATH(inherited: env["PATH"])
        process.environment = env
        let stdout = Pipe()
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = stdout
        process.standardError = stderrHandle ?? FileHandle.nullDevice

        do { try process.run() } catch { throw ProviderError.unexpected("Could not launch agy: \(error.localizedDescription)") }
        let pid = process.processIdentifier
        let target = getpgid(pid) == pid ? -pid : pid
        // Kill the whole CLI group, including descendants that inherited stdout.
        let watchdog = DispatchWorkItem { kill(target, SIGKILL) }
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + timeout, execute: watchdog)
        defer {
            watchdog.cancel()
            kill(target, SIGKILL)
            process.waitUntilExit()
        }

        var output = Data()
        let handle = stdout.fileHandleForReading
        while output.count <= maxOutput {
            let chunk = handle.availableData
            if chunk.isEmpty { break }
            output.append(chunk)
        }
        guard output.count <= maxOutput else { throw ProviderError.unexpected("agy usage report is too large") }
        process.waitUntilExit()
        try? stderrHandle?.close()
        guard process.terminationReason == .exit, process.terminationStatus == 0, !output.isEmpty else {
            let errData: Data
            if let reader = try? FileHandle(forReadingFrom: stderrURL) {
                defer { try? reader.close() }
                errData = reader.readData(ofLength: 16_384)
            } else {
                errData = Data()
            }
            throw Self.failure(stderr: String(decoding: errData, as: UTF8.self))
        }
        return output
    }
}
