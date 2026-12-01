import Foundation
@testable import TinybarCore
import Testing

private func tempDir() throws -> URL {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).resolvingSymlinksInPath()
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir
}

@Test func deletedAgentWorktreesResolveToTheirRepo() throws {
    let home = try tempDir()
    defer { try? FileManager.default.removeItem(at: home) }
    let resolver = ProjectResolver(home: home)
    let t3 = home.path + "/.t3/worktrees/shop/t3-4d558998-acfce8ebd1d91371"
    #expect(resolver.project(for: t3) == "shop")
    #expect(resolver.project(for: t3 + "/apps/ios") == "shop")
    #expect(resolver.project(for: home.path + "/.codex/worktrees/a1b2/shop/src") == "shop")
    #expect(resolver.project(for: home.path + "/.t3/scratch/2026-11-13-a-question-8fae4292") == ProjectResolver.noProject)
    #expect(resolver.project(for: home.path + "/missing/src") == "src")
    #expect(resolver.legacyName(for: t3 + "/apps/ios") == "ios")
    #expect(resolver.legacyName(for: home.path) == nil)
}

@Test func deletedAgentWorktreeIgnoresUnrelatedGitAncestor() throws {
    let home = try tempDir()
    defer { try? FileManager.default.removeItem(at: home) }
    try FileManager.default.createDirectory(at: home.appendingPathComponent(".git"), withIntermediateDirectories: false)
    let resolver = ProjectResolver(home: home)
    #expect(resolver.project(for: home.path) == home.path)
    #expect(resolver.project(for: home.path + "/.t3/worktrees/shop/w1") == "shop")
    #expect(resolver.project(for: home.path + "/.codex/worktrees/w1/shop/src") == "shop")
    #expect(resolver.project(for: home.path + "/.t3/scratch/question") == ProjectResolver.noProject)
}

@Test func similarlyNamedFoldersInsideAnOrdinaryRepoKeepItsProject() throws {
    let home = try tempDir()
    defer { try? FileManager.default.removeItem(at: home) }
    let repo = home.appendingPathComponent("code/shop")
    let scratch = repo.appendingPathComponent(".t3/scratch/example")
    try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: repo.appendingPathComponent(".git"), withIntermediateDirectories: false)
    let resolver = ProjectResolver(home: home)
    #expect(resolver.project(for: scratch.path) == repo.path)
    #expect(resolver.project(for: repo.appendingPathComponent(".codex/worktrees/1234/other/src").path) == repo.path)
}

@Test func deletedAgentWorktreeRecognizesAnAliasOfTheHomeDirectory() throws {
    let dir = try tempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let home = dir.appendingPathComponent("home")
    let alias = dir.appendingPathComponent("alias")
    try FileManager.default.createDirectory(at: home, withIntermediateDirectories: false)
    try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: home)
    let resolver = ProjectResolver(home: home)
    #expect(resolver.project(for: alias.appendingPathComponent(".t3/worktrees/shop/gone").path) == "shop")
    #expect(resolver.project(for: alias.appendingPathComponent(".t3/scratch/question").path) == ProjectResolver.noProject)
}

@Test func liveAgentWorktreeResolvesToMainRepo() throws {
    let home = try tempDir()
    defer { try? FileManager.default.removeItem(at: home) }
    let repo = home.appendingPathComponent("code/shop")
    try FileManager.default.createDirectory(at: repo.appendingPathComponent(".git/worktrees/w1"), withIntermediateDirectories: true)
    let wt = home.appendingPathComponent(".t3/worktrees/shop/w1")
    try FileManager.default.createDirectory(at: wt.appendingPathComponent("app"), withIntermediateDirectories: true)
    try "gitdir: \(repo.path)/.git/worktrees/w1\n".write(to: wt.appendingPathComponent(".git"), atomically: true, encoding: .utf8)
    let resolver = ProjectResolver(home: home)
    let live = resolver.project(for: wt.appendingPathComponent("app").path)
    let deleted = resolver.project(for: home.path + "/.codex/worktrees/w2/shop/src")
    #expect(live == repo.path)
    let today = DayKey.daysAgo(0)
    let rows = [live, deleted].map {
        DailyUsage(day: today, provider: .codex, model: "gpt-test", project: $0, tokens: TokenCounts(output: 5))
    }
    let summary = UsageSummary.build(rows: rows, range: .today, prices: PriceTable(prices: [:], fetchedAt: nil))
    #expect(summary.projects.map(\.id) == [repo.path])
    #expect(summary.projects.map(\.tokens) == [10])
}

@Test func freshDatabaseSkipsWorktreeRepair() async throws {
    let dir = try tempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let store = try UsageStore(path: dir.appendingPathComponent("db.sqlite"))
    #expect(try await store.hasRepairedWorktreeProjects())
}

private func claudeLine(_ id: String, at: String, cwd: String, output: Int, input: Int = 0) -> String {
    #"{"cwd":"\#(cwd)","type":"assistant","timestamp":"\#(at)","message":{"id":"\#(id)","model":"claude-test","usage":{"input_tokens":\#(input),"output_tokens":\#(output)}}}"# + "\n"
}

@Test(arguments: [false, true])
func unreadableCountedLogLeavesRepairPendingWhileNewUsageIsCounted(unreadableDirectory: Bool) async throws {
    let dir = try tempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let folder = dir.appendingPathComponent("old")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
    let blocked = folder.appendingPathComponent("blocked.jsonl")
    let added = dir.appendingPathComponent("added.jsonl")
    let at = ISO8601DateFormatter().string(from: Date())
    let cwd = dir.path + "/.t3/worktrees/shop/w1"
    try claudeLine("old", at: at, cwd: cwd, output: 7).write(to: blocked, atomically: true, encoding: .utf8)

    let url = dir.appendingPathComponent("db.sqlite")
    let store = try UsageStore(path: url, projects: ProjectResolver(home: dir))
    try await store.ingestClaude(roots: [dir])
    let db = try SQLiteDB(path: url.path)
    try db.exec("""
    DELETE FROM meta WHERE key = 'worktree_projects';
    UPDATE daily_usage SET project = 'w1';
    UPDATE claude_message SET project = 'w1';
    """)

    let files = FileManager.default
    let unreadable = unreadableDirectory ? folder : blocked
    defer { try? files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: unreadable.path) }
    if unreadableDirectory {
        try files.setAttributes([.posixPermissions: 0], ofItemAtPath: folder.path)
        await #expect(throws: NSError(domain: NSPOSIXErrorDomain, code: Int(EACCES))) {
            try await store.repairWorktreeProjects(roots: [])
        }
    }
    try files.setAttributes([.posixPermissions: unreadableDirectory ? 0o100 : 0], ofItemAtPath: unreadable.path)
    await #expect(throws: NSError(domain: NSPOSIXErrorDomain, code: Int(EACCES))) {
        try await store.repairWorktreeProjects(roots: [(dir, .claude)])
    }
    #expect(try await !store.hasRepairedWorktreeProjects())
    #expect(try await store.daily(since: "0000").map(\.project) == ["w1"])
    #expect(try await !store.canIngestWhileRepairPending())

    try await store.markStatsBackfillDone()
    #expect(try await store.canIngestWhileRepairPending())
    try claudeLine("new", at: at, cwd: cwd, output: 11).write(to: added, atomically: true, encoding: .utf8)
    try await store.ingestClaude(roots: [dir])
    let pending = try await store.daily(since: "0000")
    #expect(Dictionary(uniqueKeysWithValues: pending.map { ($0.project, $0.tokens.output) }) == ["w1": 7, "shop": 11])

    try files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: unreadable.path)
    try await store.repairWorktreeProjects(roots: [(dir, .claude)])
    #expect(try await store.hasRepairedWorktreeProjects())
    let repaired = try await store.daily(since: "0000")
    #expect(Dictionary(uniqueKeysWithValues: repaired.map { ($0.project, $0.tokens.output) }) == ["shop": 18])
}

@Test func repairMovesUsageFiledUnderDeletedWorktreeFolders() async throws {
    let dir = try tempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let claude = dir.appendingPathComponent("claude")
    let codex = dir.appendingPathComponent("codex")
    try FileManager.default.createDirectory(at: claude, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: codex, withIntermediateDirectories: true)
    let worktrees = dir.path + "/.t3/worktrees"
    // Two repos' `app` folders on the same day and model, and a worktree folder named by its id.
    try (claudeLine("a", at: "2026-09-25T12:00:00Z", cwd: "\(worktrees)/shop/w1/app", output: 100, input: 150_000)
        + claudeLine("c", at: "2026-09-20T12:00:00Z", cwd: "\(worktrees)/shop/w3", output: 1000))
        .write(to: claude.appendingPathComponent("1.jsonl"), atomically: true, encoding: .utf8)
    try claudeLine("b", at: "2026-09-25T12:00:00Z", cwd: "\(worktrees)/blog/w2/app", output: 10)
        .write(to: claude.appendingPathComponent("2.jsonl"), atomically: true, encoding: .utf8)
    // A Codex turn whose usage lands two days after the turn named its folder.
    try [
        #"{"timestamp":"2026-09-10T12:00:00Z","type":"session_meta","payload":{"id":"s","timestamp":"2026-09-10T12:00:00Z","cwd":"\#(worktrees)/blog/w4"}}"#,
        #"{"timestamp":"2026-09-10T12:00:01Z","type":"turn_context","payload":{"cwd":"\#(worktrees)/blog/w4","model":"gpt-test"}}"#,
        #"{"timestamp":"2026-09-10T12:00:02Z","type":"response_item","payload":{"type":"function_call","arguments":{"cwd":"/"}}}"#,
        #"{"timestamp":"2026-09-12T12:00:00Z","type":"event_msg","payload":{"type":"token_count","info":{"last_token_usage":{"input_tokens":7,"output_tokens":0},"total_token_usage":{"input_tokens":7,"output_tokens":0}}}}"#,
    ].joined(separator: "\n").appending("\n").write(to: codex.appendingPathComponent("r.jsonl"), atomically: true, encoding: .utf8)

    let url = dir.appendingPathComponent("db.sqlite")
    let store = try UsageStore(path: url, projects: ProjectResolver(home: dir))
    try await store.ingestClaude(roots: [claude])
    try await store.ingestCodex(roots: [codex])
    // File it all as earlier versions did.
    let db = try SQLiteDB(path: url.path)
    try db.exec("""
    DELETE FROM meta WHERE key = 'worktree_projects';
    UPDATE daily_usage SET project = 'w3' WHERE project = 'shop' AND output = 1000;
    UPDATE claude_message SET project = 'w3' WHERE id = 'c';
    UPDATE daily_usage SET project = 'w4' WHERE provider = 'codex';
    DELETE FROM daily_usage WHERE output = 10;
    UPDATE daily_usage SET project = 'app', output = 110 WHERE output = 100;
    UPDATE daily_long_context SET project = 'app' WHERE output = 100;
    UPDATE claude_message SET project = 'app' WHERE id IN ('a', 'b');
    INSERT INTO daily_usage (day, provider, model, project, input)
    SELECT day, 'opencode', model, project, 42 FROM daily_usage WHERE provider = 'codex';
    """)

    let roots: [(URL, UsageStore.LogSource)] = [(claude, .claude), (codex, .codex)]
    #expect(try await !store.hasRepairedWorktreeProjects())
    try await store.repairWorktreeProjects(roots: roots)
    func totals() async throws -> [String: Int64] {
        Dictionary(try await store.daily(since: "2026-01-01").map { ("\($0.day) \($0.project)", $0.tokens.total) }, uniquingKeysWith: +)
    }
    let day = { (at: String) in DayKey.string(for: parseISODate(at)!) }
    #expect(try await totals() == [
        "\(day("2026-09-25T12:00:00Z")) shop": 150_100,
        "\(day("2026-09-25T12:00:00Z")) blog": 10,
        "\(day("2026-09-20T12:00:00Z")) shop": 1000,
        "\(day("2026-09-12T12:00:00Z")) blog": 7,
        "\(day("2026-09-12T12:00:00Z")) w4": 42,
    ])
    let rows = try await store.daily(since: "2026-01-01")
    #expect(rows.first { $0.tokens.input == 150_000 }?.long[100_000] == TokenCounts(input: 150_000, output: 100))
    #expect(try await store.hasRepairedWorktreeProjects())
    try await store.repairWorktreeProjects(roots: roots)
    #expect(try await store.daily(since: "2026-01-01") == rows)
}

@Test func repairLeavesAmbiguousUsageWithoutKeptMessages() async throws {
    let dir = try tempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let worktrees = dir.path + "/.t3/worktrees"
    try (claudeLine("a", at: "2026-09-25T12:00:00Z", cwd: "\(worktrees)/shop/w1/app", output: 100)
        + claudeLine("b", at: "2026-09-25T12:00:00Z", cwd: "\(worktrees)/blog/w2/app", output: 10))
        .write(to: dir.appendingPathComponent("1.jsonl"), atomically: true, encoding: .utf8)
    let url = dir.appendingPathComponent("db.sqlite")
    let store = try UsageStore(path: url, projects: ProjectResolver(home: dir))
    try await store.ingestClaude(roots: [dir])
    let db = try SQLiteDB(path: url.path)
    try db.exec("""
    DELETE FROM meta WHERE key = 'worktree_projects';
    DELETE FROM daily_usage WHERE output = 10;
    UPDATE daily_usage SET project = 'app', output = 110;
    DELETE FROM claude_message;
    """)
    try await store.repairWorktreeProjects(roots: [(dir, .claude)])
    #expect(try await store.daily(since: "2026-01-01").map(\.project) == ["app"])
}

@Test func repairUsesStoredDaysForKeptClaudeMessages() async throws {
    let dir = try tempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let worktrees = dir.path + "/.t3/worktrees"
    try (claudeLine("a", at: "2026-09-26T12:00:00Z", cwd: "\(worktrees)/shop/w1/app", output: 100)
        + claudeLine("b", at: "2026-09-25T12:00:00Z", cwd: "\(worktrees)/blog/w2/shop", output: 10))
        .write(to: dir.appendingPathComponent("1.jsonl"), atomically: true, encoding: .utf8)
    let url = dir.appendingPathComponent("db.sqlite")
    let store = try UsageStore(path: url, projects: ProjectResolver(home: dir))
    try await store.ingestClaude(roots: [dir])
    let db = try SQLiteDB(path: url.path)
    // Message a was originally counted on the same local day as message b.
    try db.exec("""
    DELETE FROM meta WHERE key = 'worktree_projects';
    UPDATE daily_usage SET project = 'app', day = date(day, '-1 day') WHERE project = 'shop';
    UPDATE claude_message SET project = 'app', day = date(day, '-1 day') WHERE id = 'a';
    UPDATE daily_usage SET project = 'shop' WHERE project = 'blog';
    UPDATE claude_message SET project = 'shop' WHERE id = 'b';
    """)
    try await store.repairWorktreeProjects(roots: [(dir, .claude)])
    let rows = try await store.daily(since: "2026-01-01")
    #expect(Set(rows.map(\.day)).count == 1)
    #expect(Dictionary(uniqueKeysWithValues: rows.map { ($0.project, $0.tokens.output) }) == ["shop": 100, "blog": 10])
    #expect(try db.run("SELECT project FROM claude_message ORDER BY id").compactMap { $0[0].text } == ["shop", "blog"])
}

@Test func repairPreservesInconsistentClaudeUsage() async throws {
    let dir = try tempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let worktrees = dir.path + "/.t3/worktrees"
    let at = "2026-09-25T12:00:00Z"
    try (claudeLine("a", at: at, cwd: "\(worktrees)/shop/w1/app", output: 100)
        + claudeLine("b", at: at, cwd: "\(worktrees)/blog/w2/app", output: 100))
        .write(to: dir.appendingPathComponent("1.jsonl"), atomically: true, encoding: .utf8)
    let url = dir.appendingPathComponent("db.sqlite")
    let store = try UsageStore(path: url, projects: ProjectResolver(home: dir))
    try await store.ingestClaude(roots: [dir])
    let db = try SQLiteDB(path: url.path)
    // Only one snapshot's tokens are in the daily row, which can happen after a stats backfill.
    try db.exec("""
    DELETE FROM meta WHERE key = 'worktree_projects';
    DELETE FROM daily_usage WHERE project = 'shop';
    UPDATE daily_usage SET project = 'app' WHERE project = 'blog';
    UPDATE claude_message SET project = 'app';
    """)
    try await store.repairWorktreeProjects(roots: [(dir, .claude)])
    let rows = try await store.daily(since: "2026-01-01")
    #expect(rows.map(\.project) == ["app"])
    #expect(rows.map(\.tokens.output) == [100])
    #expect(try db.run("SELECT project FROM claude_message ORDER BY id").compactMap { $0[0].text } == ["app", "app"])
}

@Test func repairLeavesKeptMessagesWhoseLogsWereDeleted() async throws {
    let dir = try tempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let at = "2026-09-25T12:00:00Z"
    let worktrees = dir.path + "/.t3/worktrees"
    let deletedLog = dir.appendingPathComponent("blog.jsonl")
    try claudeLine("a", at: at, cwd: "\(worktrees)/shop/w1/app", output: 100)
        .write(to: dir.appendingPathComponent("shop.jsonl"), atomically: true, encoding: .utf8)
    try claudeLine("b", at: at, cwd: "\(worktrees)/blog/w2/app", output: 10)
        .write(to: deletedLog, atomically: true, encoding: .utf8)
    let url = dir.appendingPathComponent("db.sqlite")
    let store = try UsageStore(path: url, projects: ProjectResolver(home: dir))
    try await store.ingestClaude(roots: [dir])
    try FileManager.default.removeItem(at: deletedLog)
    let db = try SQLiteDB(path: url.path)
    try db.exec("""
    DELETE FROM meta WHERE key = 'worktree_projects';
    DELETE FROM daily_usage WHERE project = 'shop';
    UPDATE daily_usage SET project = 'app', output = 110 WHERE project = 'blog';
    UPDATE claude_message SET project = 'app';
    """)
    try await store.repairWorktreeProjects(roots: [(dir, .claude)])
    let rows = try await store.daily(since: "2026-01-01")
    #expect(Dictionary(uniqueKeysWithValues: rows.map { ($0.project, $0.tokens.output) }) == ["shop": 100, "app": 10])
    #expect(try db.run("SELECT project FROM claude_message ORDER BY id").compactMap { $0[0].text } == ["shop", "app"])
}

@Test func repairLeavesStatsSnapshotWithAnUnexplainedDestination() async throws {
    let dir = try tempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let cwd = dir.path + "/.t3/worktrees/shop/w1/app"
    try claudeLine("snapshot", at: "2026-09-25T12:00:00Z", cwd: cwd, output: 7)
        .write(to: dir.appendingPathComponent("counted.jsonl"), atomically: true, encoding: .utf8)
    let url = dir.appendingPathComponent("db.sqlite")
    let store = try UsageStore(path: url, projects: ProjectResolver(home: dir))
    try await store.ingestClaude(roots: [dir])
    let db = try SQLiteDB(path: url.path)
    // The snapshot's usage was counted before its checkout was deleted. An unrelated old
    // Project with the same token count makes the stats snapshot look backed by that row.
    try db.exec("""
    DELETE FROM meta WHERE key = 'worktree_projects';
    UPDATE daily_usage SET project = '/repo/shop';
    INSERT INTO daily_usage (day, provider, model, project, output)
    SELECT day, provider, model, 'app', 7 FROM daily_usage;
    UPDATE claude_message SET project = 'app';
    """)
    let before = try await store.daily(since: "0000")
    try await store.repairWorktreeProjects(roots: [(dir, .claude)])
    #expect(try await store.daily(since: "0000") == before)
}

private func writeRollout(
    in dir: URL, repo: String, at: String, tokens: Int,
    worktree: String = "1234", folder: String = "app"
) throws {
    let cwd = dir.path + "/.codex/worktrees/\(worktree)/\(repo)/\(folder)"
    try [
        #"{"timestamp":"\#(at)","type":"turn_context","payload":{"cwd":"\#(cwd)","model":"gpt-test"}}"#,
        #"{"timestamp":"\#(at)","type":"event_msg","payload":{"type":"token_count","info":{"last_token_usage":{"input_tokens":\#(tokens)}}}}"#,
    ].joined(separator: "\n").appending("\n")
        .write(to: dir.appendingPathComponent("\(repo)-\(worktree).jsonl"), atomically: true, encoding: .utf8)
}

@Test(arguments: [false, true])
func relatedLegacyTotalsDoNotAddContextBandsToUnrelatedUsage(restored: Bool) async throws {
    let dir = try tempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let at = "2026-09-25T12:00:00Z"
    try writeRollout(in: dir, repo: "shop", at: at, tokens: 300_000)
    try writeRollout(in: dir, repo: "blog", at: at, tokens: 4)
    try writeRollout(in: dir, repo: "shop", at: at, tokens: 1_000, worktree: "5678", folder: "other")
    let url = dir.appendingPathComponent("db.sqlite")
    let original = try UsageStore(path: url, projects: ProjectResolver(home: dir))
    try await original.ingestCodex(roots: [dir])
    let db = try SQLiteDB(path: url.path)
    try db.exec("""
    DELETE FROM meta WHERE key IN ('worktree_projects', 'long_context_backfill');
    DELETE FROM daily_long_context;
    UPDATE daily_usage SET input = 1000 WHERE project = 'shop';
    UPDATE daily_usage SET project = 'app', input = 300004 WHERE project = 'blog';
    """)
    let repo = dir.appendingPathComponent("repo/shop")
    if restored {
        let checkout = dir.appendingPathComponent(".codex/worktrees/1234/shop")
        try FileManager.default.createDirectory(at: checkout.appendingPathComponent("app"), withIntermediateDirectories: true)
        try "gitdir: \(repo.path)/.git/worktrees/1234\n".write(to: checkout.appendingPathComponent(".git"), atomically: true, encoding: .utf8)
        try db.run("UPDATE daily_usage SET project = ? WHERE project = 'shop'", [.text(repo.path)])
    }
    let store = try UsageStore(path: url, projects: ProjectResolver(home: dir))

    try await store.repairWorktreeProjects(roots: [(dir, .codex)])
    #expect(try await store.hasRepairedWorktreeProjects())
    let repaired = try await store.daily(since: "0000")
    let current = restored ? repo.path : "shop"
    #expect(Dictionary(uniqueKeysWithValues: repaired.map { ($0.project, $0.tokens.input) }) == ["app": 300_004, current: 1_000])
    try await store.backfillLongContext()
    #expect(try await store.daily(since: "0000") == repaired)
}

@Test func repairLeavesCodexAggregateWithOnlyPartialReplayEvidence() async throws {
    let dir = try tempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    try writeRollout(in: dir, repo: "shop", at: "2026-09-26T12:00:00Z", tokens: 100)
    try writeRollout(in: dir, repo: "blog", at: "2026-09-25T12:00:00Z", tokens: 10)
    let url = dir.appendingPathComponent("db.sqlite")
    let store = try UsageStore(path: url, projects: ProjectResolver(home: dir))
    try await store.ingestCodex(roots: [dir])
    let db = try SQLiteDB(path: url.path)
    // The old timezone grouped both records on one day, but replay now sees separate days.
    try db.exec("""
    DELETE FROM meta WHERE key = 'worktree_projects';
    DELETE FROM daily_usage WHERE project = 'shop';
    UPDATE daily_usage SET project = 'app', input = 110 WHERE project = 'blog';
    """)
    try await store.repairWorktreeProjects(roots: [(dir, .codex)])
    let rows = try await store.daily(since: "2026-01-01")
    #expect(rows.map(\.project) == ["app"])
    #expect(rows.map(\.tokens.input) == [110])
}

@Test func repairLeavesCodexAggregatesWhoseEqualTotalsShiftedDays() async throws {
    let dir = try tempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    try writeRollout(in: dir, repo: "shop", at: "2026-09-25T12:00:00Z", tokens: 100)
    try writeRollout(in: dir, repo: "blog", at: "2026-09-26T12:00:00Z", tokens: 100)
    let url = dir.appendingPathComponent("db.sqlite")
    let store = try UsageStore(path: url, projects: ProjectResolver(home: dir))
    try await store.ingestCodex(roots: [dir])
    let db = try SQLiteDB(path: url.path)
    // Both records were counted one day earlier. The days overlap and the token counts match.
    try db.exec("""
    DELETE FROM meta WHERE key = 'worktree_projects';
    UPDATE daily_usage SET project = 'app', day = date(day, '-1 day');
    """)
    let old = try await store.daily(since: "2026-01-01")
    try await store.repairWorktreeProjects(roots: [(dir, .codex)])
    #expect(try await store.daily(since: "2026-01-01") == old)
}

private enum RewrittenRollout {
    case onDisk, ingested, backfilled
}

@Test(arguments: [RewrittenRollout.onDisk, .ingested, .backfilled])
private func repairDoesNotTrustARewrittenLogPrefix(_ rewrite: RewrittenRollout) async throws {
    let dir = try tempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    try writeRollout(in: dir, repo: "blog", at: "2026-09-25T12:00:00Z", tokens: 7)
    let log = dir.appendingPathComponent("blog-1234.jsonl")
    let stamp = try #require(UsageStore.stamp(log.path))
    let url = dir.appendingPathComponent("db.sqlite")
    let store = try UsageStore(path: url, projects: ProjectResolver(home: dir))
    try await store.ingestCodex(roots: [dir])
    let db = try SQLiteDB(path: url.path)
    try db.exec("""
    DELETE FROM meta WHERE key = 'worktree_projects';
    UPDATE daily_usage SET project = 'app';
    """)
    let rewritten = try String(contentsOf: log, encoding: .utf8).replacingOccurrences(of: "/blog/app", with: "/shop/app")
    let handle = try FileHandle(forWritingTo: log)
    try handle.write(contentsOf: Data(rewritten.utf8))
    try handle.close()
    let later = Date(timeIntervalSince1970: Double(stamp.mtime) / 1000 + 5)
    try FileManager.default.setAttributes([.modificationDate: later], ofItemAtPath: log.path)
    let changed = try #require(UsageStore.stamp(log.path))
    #expect(changed.inode == stamp.inode)
    #expect(changed.size == stamp.size)
    #expect(changed.mtime != stamp.mtime)

    if rewrite != .onDisk {
        let result = try await store.ingestCodex(roots: [dir])
        #expect(result.filesScanned == 1)
        #expect(result.recordsAdded == 0)
    }
    if rewrite == .backfilled {
        try db.exec("DELETE FROM meta WHERE key = 'stats_backfill_bounds'; DELETE FROM daily_stat;")
        #expect(try await store.backfillStats().filesScanned == 1)
    }
    let old = try await store.daily(since: "2026-01-01")
    let repairStore = try UsageStore(path: url, projects: ProjectResolver(home: dir))
    try await repairStore.repairWorktreeProjects(roots: [(dir, .codex)])
    #expect(try await repairStore.daily(since: "2026-01-01") == old)
}

@Test func repairDoesNotCountAnUnreadHardLinkAsAnotherRollout() async throws {
    let dir = try tempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let at = "2026-09-25T12:00:00Z"
    try writeRollout(in: dir, repo: "shop", at: at, tokens: 7)
    try writeRollout(in: dir, repo: "blog", at: at, tokens: 7)
    let url = dir.appendingPathComponent("db.sqlite")
    let store = try UsageStore(path: url, projects: ProjectResolver(home: dir))
    try await store.ingestCodex(roots: [dir])
    let db = try SQLiteDB(path: url.path)
    try db.exec("""
    DELETE FROM meta WHERE key = 'worktree_projects';
    DELETE FROM daily_usage WHERE project = 'blog';
    UPDATE daily_usage SET project = 'app', input = 14 WHERE project = 'shop';
    """)
    try FileManager.default.removeItem(at: dir.appendingPathComponent("blog-1234.jsonl"))
    let copies = dir.appendingPathComponent("copies")
    try FileManager.default.createDirectory(at: copies, withIntermediateDirectories: false)
    try FileManager.default.linkItem(at: dir.appendingPathComponent("shop-1234.jsonl"),
                                   to: copies.appendingPathComponent("shop-1234.jsonl"))
    let old = try await store.daily(since: "2026-01-01")
    try await store.repairWorktreeProjects(roots: [(dir, .codex)])
    #expect(try await store.daily(since: "2026-01-01") == old)
}

@Test func repairLeavesCodexAggregateWhenReplayCouldAlreadyBelongToLiveRepo() async throws {
    let dir = try tempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let repo = dir.appendingPathComponent("code/shop")
    let worktree = dir.appendingPathComponent(".codex/worktrees/1234/shop")
    try FileManager.default.createDirectory(at: worktree.appendingPathComponent("app"), withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: repo.appendingPathComponent(".git/worktrees/1234"), withIntermediateDirectories: true)
    try "gitdir: \(repo.path)/.git/worktrees/1234\n"
        .write(to: worktree.appendingPathComponent(".git"), atomically: true, encoding: .utf8)
    try writeRollout(in: dir, repo: "shop", at: "2026-09-25T12:00:00Z", tokens: 7)
    let url = dir.appendingPathComponent("db.sqlite")
    let store = try UsageStore(path: url, projects: ProjectResolver(home: dir))
    try await store.ingestCodex(roots: [dir])
    try FileManager.default.removeItem(at: worktree)
    let db = try SQLiteDB(path: url.path)
    try db.exec("""
    DELETE FROM meta WHERE key = 'worktree_projects';
    INSERT INTO daily_usage (day, provider, model, project, input)
    SELECT day, provider, model, 'app', input FROM daily_usage;
    """)
    let old = try await store.daily(since: "2026-01-01")
    #expect(Set(old.map(\.project)) == [repo.path, "app"])
    let repairStore = try UsageStore(path: url, projects: ProjectResolver(home: dir))
    try await repairStore.repairWorktreeProjects(roots: [(dir, .codex)])
    #expect(try await store.daily(since: "2026-01-01") == old)
}

@Test func repairPreservesClaudeMessageAlreadyAtItsDestination() async throws {
    let dir = try tempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let copy = dir.appendingPathComponent("copy")
    try FileManager.default.createDirectory(at: copy, withIntermediateDirectories: false)
    let cwd = dir.path + "/.t3/worktrees"
    let at = "2026-09-25T12:00:00Z"
    try claudeLine("a", at: at, cwd: "\(cwd)/shop/w1/src", output: 100)
        .write(to: dir.appendingPathComponent("shop.jsonl"), atomically: true, encoding: .utf8)
    let url = dir.appendingPathComponent("db.sqlite")
    let store = try UsageStore(path: url, projects: ProjectResolver(home: dir))
    try await store.ingestClaude(roots: [dir])
    try claudeLine("a", at: at, cwd: "\(cwd)/blog/w2/shop", output: 100)
        .write(to: copy.appendingPathComponent("blog.jsonl"), atomically: true, encoding: .utf8)
    try await store.ingestClaude(roots: [copy])
    let db = try SQLiteDB(path: url.path)
    try db.exec("DELETE FROM meta WHERE key = 'worktree_projects'")
    try await store.repairWorktreeProjects(roots: [(dir, .claude)])
    let rows = try await store.daily(since: "2026-01-01")
    #expect(rows.map(\.project) == ["shop"])
    #expect(rows.map(\.tokens.output) == [100])
    #expect(try db.run("SELECT project FROM claude_message").first?.first?.text == "shop")
}

@Test func restoredCheckoutCannotExplainUsageUnderTheLiveRepoIfItsLegacyRowStillExists() async throws {
    let dir = try tempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let repo = dir.appendingPathComponent("code/shop")
    let meta = repo.appendingPathComponent(".git/worktrees")
    let deleted = dir.appendingPathComponent(".codex/worktrees/1234/shop")
    let restored = dir.appendingPathComponent(".codex/worktrees/5678/shop")
    for id in ["1234", "5678"] {
        try FileManager.default.createDirectory(at: meta.appendingPathComponent(id), withIntermediateDirectories: true)
    }
    try FileManager.default.createDirectory(at: deleted.appendingPathComponent("app"), withIntermediateDirectories: true)
    try "gitdir: \(meta.path)/1234\n".write(to: deleted.appendingPathComponent(".git"), atomically: true, encoding: .utf8)
    let at = "2026-09-25T12:00:00Z"
    try writeRollout(in: dir, repo: "shop", at: at, tokens: 7)
    try writeRollout(in: dir, repo: "shop", at: at, tokens: 7, worktree: "5678", folder: "src")
    try writeRollout(in: dir, repo: "blog", at: at, tokens: 7)
    let url = dir.appendingPathComponent("db.sqlite")
    let store = try UsageStore(path: url, projects: ProjectResolver(home: dir))
    try await store.ingestCodex(roots: [dir])
    let db = try SQLiteDB(path: url.path)
    try db.exec("""
    DELETE FROM meta WHERE key = 'worktree_projects';
    UPDATE daily_usage SET project = 'src' WHERE project = 'shop';
    UPDATE daily_usage SET project = 'app' WHERE project = 'blog';
    """)
    try FileManager.default.removeItem(at: dir.appendingPathComponent("blog-1234.jsonl"))
    try FileManager.default.removeItem(at: deleted)
    try FileManager.default.createDirectory(at: restored.appendingPathComponent("src"), withIntermediateDirectories: true)
    try "gitdir: \(meta.path)/5678\n".write(to: restored.appendingPathComponent(".git"), atomically: true, encoding: .utf8)
    let old = try await store.daily(since: "2026-01-01")
    #expect(Set(old.map(\.project)) == [repo.path, "app", "src"])
    let repairStore = try UsageStore(path: url, projects: ProjectResolver(home: dir))
    try await repairStore.repairWorktreeProjects(roots: [(dir, .codex)])
    #expect(try await repairStore.daily(since: "2026-01-01") == old)
}

@Test func repairedClaudeMessagesDoNotBlockTheRemainingAggregate() async throws {
    let dir = try tempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let at = "2026-09-25T12:00:00Z"
    let cwd = dir.path + "/.t3/worktrees/shop/w1/app"
    try (claudeLine("a", at: at, cwd: cwd, output: 7) + claudeLine("b", at: at, cwd: cwd, output: 7))
        .write(to: dir.appendingPathComponent("1.jsonl"), atomically: true, encoding: .utf8)
    let url = dir.appendingPathComponent("db.sqlite")
    let store = try UsageStore(path: url, projects: ProjectResolver(home: dir))
    try await store.ingestClaude(roots: [dir])
    let db = try SQLiteDB(path: url.path)
    try db.exec("""
    DELETE FROM meta WHERE key = 'worktree_projects';
    UPDATE daily_usage SET project = 'app';
    UPDATE claude_message SET project = 'app';
    DELETE FROM claude_message WHERE id = 'b';
    """)
    try await store.repairWorktreeProjects(roots: [(dir, .claude)])
    let rows = try await store.daily(since: "2026-01-01")
    #expect(Dictionary(uniqueKeysWithValues: rows.map { ($0.project, $0.tokens.output) }) == ["shop": 14])
}

@Test func retainedClaudeMessagesCanFullyExplainAnExistingDestination() async throws {
    let dir = try tempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let at = "2026-09-25T12:00:00Z"
    let cwd = dir.path + "/.t3/worktrees/shop/w1"
    try (claudeLine("a", at: at, cwd: cwd + "/shop", output: 7)
         + claudeLine("b", at: at, cwd: cwd + "/app", output: 7))
        .write(to: dir.appendingPathComponent("1.jsonl"), atomically: true, encoding: .utf8)
    let url = dir.appendingPathComponent("db.sqlite")
    let store = try UsageStore(path: url, projects: ProjectResolver(home: dir))
    try await store.ingestClaude(roots: [dir])
    let db = try SQLiteDB(path: url.path)
    try db.exec("""
    DELETE FROM meta WHERE key = 'worktree_projects';
    UPDATE daily_usage SET output = 7 WHERE project = 'shop';
    INSERT INTO daily_usage (day, provider, model, project, output)
    SELECT day, provider, model, 'app', 7 FROM daily_usage WHERE project = 'shop';
    DELETE FROM claude_message WHERE id = 'b';
    """)
    try await store.repairWorktreeProjects(roots: [(dir, .claude)])
    let rows = try await store.daily(since: "2026-01-01")
    #expect(Dictionary(uniqueKeysWithValues: rows.map { ($0.project, $0.tokens.output) }) == ["shop": 14])
}

@Test func repairKeepsClaudeMessageWithAConflictingLiveCopy() async throws {
    let dir = try tempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let worktrees = dir.path + "/.t3/worktrees"
    let at = "2026-09-25T12:00:00Z"
    let file = dir.appendingPathComponent("1.jsonl")
    try (claudeLine("a", at: at, cwd: "\(worktrees)/shop/w1/app", output: 100)
        + claudeLine("a", at: at, cwd: "\(worktrees)/blog/w2/app", output: 100))
        .write(to: file, atomically: true, encoding: .utf8)
    let url = dir.appendingPathComponent("db.sqlite")
    let store = try UsageStore(path: url, projects: ProjectResolver(home: dir))
    try await store.ingestClaude(roots: [dir])
    let db = try SQLiteDB(path: url.path)
    try db.exec("""
    DELETE FROM meta WHERE key = 'worktree_projects';
    UPDATE daily_usage SET project = 'app';
    UPDATE claude_message SET project = 'app';
    """)
    let restored = dir.appendingPathComponent(".t3/worktrees/shop/w1")
    try FileManager.default.createDirectory(at: restored.appendingPathComponent(".git"), withIntermediateDirectories: true)
    let repairStore = try UsageStore(path: url, projects: ProjectResolver(home: dir))
    let old = try await store.daily(since: "2026-01-01")
    try await repairStore.repairWorktreeProjects(roots: [(dir, .claude)])
    #expect(try await store.daily(since: "2026-01-01") == old)
    #expect(try db.run("SELECT project FROM claude_message").first?.first?.text == "app")
}
