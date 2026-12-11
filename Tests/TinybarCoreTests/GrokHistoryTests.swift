import Foundation
import Testing
@testable import TinybarCore

/// Updates from the signed Grok CLI 1.0.96 against Scripts/verify-grok.py's mock.
/// Session and prompt identifiers are shortened and fields irrelevant to ingestion are omitted.
private enum GrokLog {
    static let spawn = #"{"timestamp":1796074881,"timestamp_us":1796074881672695,"method":"_x.ai/session/update","params":{"sessionId":"parent","update":{"sessionUpdate":"subagent_spawned","parent_prompt_id":"spawn","child_session_id":"child","subagent_type":"general-purpose","effective_context_source":"new","model":"grok-4.5"},"_meta":{"agentTimestampMs":1796074881631}}}"#
    static let finish = #"{"timestamp":1796074881,"timestamp_us":1796074881965794,"method":"_x.ai/session/update","params":{"sessionId":"parent","update":{"sessionUpdate":"subagent_finished","child_session_id":"child","status":"completed","turns":1,"tokens_used":450,"will_wake":false},"_meta":{"agentTimestampMs":1796074881965}}}"#
    static let parentTurn = #"{"timestamp":1796074882,"timestamp_us":1796074882062963,"method":"_x.ai/session/update","params":{"sessionId":"parent","update":{"sessionUpdate":"turn_completed","prompt_id":"spawn","stop_reason":"end_turn","usage":{"inputTokens":2900,"outputTokens":430,"cachedReadTokens":1900,"cacheCreationTokens":0,"reasoningTokens":300,"costUsdTicks":37000000000,"modelUsage":{"grok-4.6-served":{"inputTokens":2500,"outputTokens":380,"cachedReadTokens":1800,"cacheCreationTokens":0,"reasoningTokens":280,"costUsdTicks":35000000000},"grok-4.5-served":{"inputTokens":400,"outputTokens":50,"cachedReadTokens":100,"cacheCreationTokens":0,"reasoningTokens":20,"costUsdTicks":2000000000}}}},"_meta":{"agentTimestampMs":1796074882062}}}"#
    static let resume = #"{"timestamp":1796074882,"timestamp_us":1796074882350778,"method":"_x.ai/session/update","params":{"sessionId":"parent","update":{"sessionUpdate":"turn_completed","prompt_id":"resume","stop_reason":"end_turn","usage":{"inputTokens":2000,"outputTokens":40,"cachedReadTokens":1800,"cacheCreationTokens":0,"reasoningTokens":0,"costUsdTicks":7000000000,"modelUsage":{"grok-4.6-served":{"inputTokens":2000,"outputTokens":40,"cachedReadTokens":1800,"cacheCreationTokens":0,"reasoningTokens":0,"costUsdTicks":7000000000}}}},"_meta":{"agentTimestampMs":1796074882350}}}"#
    static let childTurn = #"{"timestamp":1796074881,"timestamp_us":1796074881912976,"method":"_x.ai/session/update","params":{"sessionId":"child","update":{"sessionUpdate":"turn_completed","prompt_id":"childTurn","stop_reason":"end_turn","usage":{"inputTokens":400,"outputTokens":50,"cachedReadTokens":100,"cacheCreationTokens":0,"reasoningTokens":20,"costUsdTicks":2000000000,"modelUsage":{"grok-4.5-served":{"inputTokens":400,"outputTokens":50,"cachedReadTokens":100,"cacheCreationTokens":0,"reasoningTokens":20,"costUsdTicks":2000000000}}}},"_meta":{"agentTimestampMs":1796074881912}}}"#
    static let newForkTurn = #"{"timestamp":1796074882,"timestamp_us":1796074882713064,"method":"_x.ai/session/update","params":{"sessionId":"fork","update":{"sessionUpdate":"turn_completed","prompt_id":"newForkTurn","stop_reason":"end_turn","usage":{"inputTokens":2500,"outputTokens":60,"cachedReadTokens":2000,"cacheCreationTokens":0,"reasoningTokens":10,"costUsdTicks":9000000000,"modelUsage":{"grok-4.6-served":{"inputTokens":2500,"outputTokens":60,"cachedReadTokens":2000,"cacheCreationTokens":0,"reasoningTokens":10,"costUsdTicks":9000000000}}}},"_meta":{"agentTimestampMs":1796074882713}}}"#
    static let backgroundSpawn = #"{"timestamp":1796074883,"timestamp_us":1796074883116921,"method":"_x.ai/session/update","params":{"sessionId":"background","update":{"sessionUpdate":"subagent_spawned","parent_prompt_id":"backgroundSpawn","child_session_id":"backgroundChild","subagent_type":"general-purpose","effective_context_source":"new","model":"grok-4.5"},"_meta":{"agentTimestampMs":1796074883051}}}"#
    static let incomplete = #"{"timestamp":1796074883,"timestamp_us":1796074883238152,"method":"_x.ai/session/update","params":{"sessionId":"background","update":{"sessionUpdate":"turn_completed","prompt_id":"backgroundSpawn","stop_reason":"end_turn","usage":{"inputTokens":2600,"outputTokens":390,"cachedReadTokens":1900,"cacheCreationTokens":0,"reasoningTokens":290,"modelUsage":{"grok-4.6-served":{"inputTokens":2600,"outputTokens":390,"cachedReadTokens":1900,"cacheCreationTokens":0,"reasoningTokens":290}},"usageIsIncomplete":true}},"_meta":{"agentTimestampMs":1796074883238}}}"#
    static let backgroundFinish = #"{"timestamp":1796074883,"timestamp_us":1796074883389567,"method":"_x.ai/session/update","params":{"sessionId":"background","update":{"sessionUpdate":"subagent_finished","child_session_id":"backgroundChild","status":"completed","turns":1,"tokens_used":450,"will_wake":true},"_meta":{"agentTimestampMs":1796074883389}}}"#
    static let backgroundChildTurn = #"{"timestamp":1796074883,"timestamp_us":1796074883344255,"method":"_x.ai/session/update","params":{"sessionId":"backgroundChild","update":{"sessionUpdate":"turn_completed","prompt_id":"backgroundChildTurn","stop_reason":"end_turn","usage":{"inputTokens":400,"outputTokens":50,"cachedReadTokens":100,"cacheCreationTokens":0,"reasoningTokens":20,"costUsdTicks":2000000000,"modelUsage":{"grok-4.5-served":{"inputTokens":400,"outputTokens":50,"cachedReadTokens":100,"cacheCreationTokens":0,"reasoningTokens":20,"costUsdTicks":2000000000}}}},"_meta":{"agentTimestampMs":1796074883344}}}"#
    static let free = #"{"timestamp":1796074883,"timestamp_us":1796074883909077,"method":"_x.ai/session/update","params":{"sessionId":"long","update":{"sessionUpdate":"turn_completed","prompt_id":"free","stop_reason":"end_turn","usage":{"inputTokens":300,"outputTokens":20,"cachedReadTokens":0,"cacheCreationTokens":0,"reasoningTokens":0,"modelUsage":{"grok-4.6-served":{"inputTokens":300,"outputTokens":20,"cachedReadTokens":0,"cacheCreationTokens":0,"reasoningTokens":0}}}},"_meta":{"agentTimestampMs":1796074883909}}}"#
}

private struct GrokFixture {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("grok-\(UUID())")
    let store: UsageStore
    let checkout: URL
    var root: URL { dir.appendingPathComponent("sessions") }
    var database: URL { dir.appendingPathComponent("usage.sqlite") }

    init() throws {
        checkout = dir.appendingPathComponent("my proj ü #1")
        try FileManager.default.createDirectory(at: checkout.appendingPathComponent(".git"), withIntermediateDirectories: true)
        store = try UsageStore(path: dir.appendingPathComponent("usage.sqlite"))
    }

    func write(_ lines: [String], session: String, folder: String? = nil, replacing: Bool = false) throws -> URL {
        let safe = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_.~")
        let name = try folder ?? #require(checkout.path.addingPercentEncoding(withAllowedCharacters: safe))
        let sessionDir = root.appendingPathComponent(name).appendingPathComponent(session)
        try FileManager.default.createDirectory(at: sessionDir, withIntermediateDirectories: true)
        let url = sessionDir.appendingPathComponent("updates.jsonl")
        if replacing || !FileManager.default.fileExists(atPath: url.path) {
            try content(lines).write(to: url, atomically: true, encoding: .utf8)
        } else {
            let handle = try FileHandle(forWritingTo: url)
            defer { try? handle.close() }
            try handle.seekToEnd()
            try handle.write(contentsOf: Data(content(lines).utf8))
        }
        return url
    }

    private func content(_ lines: [String]) -> String { lines.map { $0 + "\n" }.joined() }
    func remove() { try? FileManager.default.removeItem(at: dir) }
}

@Test func grokInputIncludesItsCachedTokensAndOutputItsReasoning() async throws {
    let f = try GrokFixture()
    defer { f.remove() }
    // The real Responses backend has no cache writes. Also exercise the Messages bucket.
    let line = GrokLog.childTurn.replacingOccurrences(of: #""cacheCreationTokens":0"#, with: #""cacheCreationTokens":40"#)
    _ = try f.write([line], session: "child")
    try await f.store.ingestGrok(root: f.root)
    let rows = try await f.store.daily(since: "0000", provider: .grok)
    let row = try #require(rows.first)
    #expect(rows.count == 1)
    #expect(row.model == "grok-4.5-served")
    #expect(row.project == f.checkout.path)
    #expect(row.tokens == TokenCounts(input: 260, output: 50, cacheWrite: 40, cacheRead: 100))
    #expect(PriceTable.empty.cost(row) == 0.2)
}

@Test func grokForkKeepsThePromptAndTimeAndAddsOnlyNewTurns() async throws {
    let f = try GrokFixture()
    defer { f.remove() }
    _ = try f.write([GrokLog.resume], session: "parent")
    #expect(try await f.store.ingestGrok(root: f.root).recordsAdded == 1)
    let copy = GrokLog.resume.replacingOccurrences(of: #""sessionId":"parent""#, with: #""sessionId":"fork""#)
    _ = try f.write([copy], session: "fork")
    #expect(try await f.store.ingestGrok(root: f.root).recordsAdded == 0)
    _ = try f.write([GrokLog.newForkTurn], session: "fork")
    #expect(try await f.store.ingestGrok(root: f.root).recordsAdded == 1)
    let rows = try await f.store.daily(since: "0000", provider: .grok)
    let row = try #require(rows.first)
    #expect(row.tokens.total == 4600)
    #expect(PriceTable.empty.cost(row) == 1.6)
}

@Test func grokReusedPromptIDsAndReplacedLogs() async throws {
    let f = try GrokFixture()
    defer { f.remove() }
    let file = try f.write([GrokLog.resume, GrokLog.free.replacingOccurrences(of: #""prompt_id":"free""#, with: #""prompt_id":"resume""#)], session: "parent")
    #expect(try await f.store.ingestGrok(root: f.root).recordsAdded == 2)
    // Truncate in place. The inode stays the same and the new offset must start at zero.
    let handle = try FileHandle(forWritingTo: file)
    try handle.truncate(atOffset: UInt64(GrokLog.resume.utf8.count + 1))
    try handle.close()
    let shrunk = try await f.store.ingestGrok(root: f.root)
    #expect(shrunk.bytesRead == Int64(GrokLog.resume.utf8.count + 1))
    #expect(shrunk.recordsAdded == 0)
    _ = try f.write([GrokLog.resume, GrokLog.newForkTurn], session: "parent", replacing: true)
    #expect(try await f.store.ingestGrok(root: f.root).recordsAdded == 1)
    #expect(try await f.store.ingestGrok(root: f.root).filesScanned == 0)
}

@Test func grokSubagentsCountFromTheirOwnSessionsAcrossIncrementalReads() async throws {
    let f = try GrokFixture()
    defer { f.remove() }
    _ = try f.write([GrokLog.spawn], session: "parent")
    try await f.store.ingestGrok(root: f.root)
    let child = try f.write([GrokLog.childTurn], session: "child")
    _ = try f.write([GrokLog.finish], session: "parent")
    try await f.store.ingestGrok(root: f.root)
    _ = try FileManager.default.removeItem(at: child)
    _ = try f.write([GrokLog.parentTurn], session: "parent")
    try await f.store.ingestGrok(root: f.root)
    let fork = [GrokLog.spawn, GrokLog.finish, GrokLog.parentTurn].map {
        $0.replacingOccurrences(of: #""sessionId":"parent""#, with: #""sessionId":"fork""#)
    }
    _ = try f.write(fork, session: "fork")
    #expect(try await f.store.ingestGrok(root: f.root).recordsAdded == 0)

    _ = try f.write([GrokLog.backgroundSpawn, GrokLog.incomplete], session: "background")
    try await f.store.ingestGrok(root: f.root)
    _ = try f.write([GrokLog.backgroundChildTurn], session: "backgroundChild")
    _ = try f.write([GrokLog.backgroundFinish], session: "background")
    try await f.store.ingestGrok(root: f.root)
    let rows = try await f.store.daily(since: "0000", provider: .grok)
    let helper = try #require(rows.first { $0.model == "grok-4.5-served" })
    #expect(helper.tokens.total == 900)
    #expect(helper.reportedCost == 0.4)
    #expect(!helper.hasUnpriced)
    let parent = try #require(rows.first { $0.model == "grok-4.6-served" })
    #expect(parent.tokens.total == 5870)
    #expect(parent.reportedCost == 3.5)
    #expect(parent.hasUnpriced)
    let date = Date(timeIntervalSince1970: 1_796_074_882)
    let usage = UsageSummary.build(rows: rows, range: .today, prices: .empty, now: date)
    #expect(usage.cost == 3.9 && usage.hasUnpriced)
    let stats = StatsSummary.build(usage: rows, stats: [], allDays: [parent.day], range: .week, prices: .empty, now: date)
    #expect(stats.cost == 3.9 && stats.hasUnpriced)
    #expect(stats.bars.last?.hasUnpriced == true)
    #expect(stats.tokensByProvider[.grok] == 6770)
    #expect(stats.activityCoverage.isEmpty)
}

@Test func grokLongDirectoryAndUnpricedTurns() async throws {
    let f = try GrokFixture()
    defer { f.remove() }
    let long = try f.write([GrokLog.free], session: "long", folder: "repo-81340af76502e848")
    let cwd = long.deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent(".cwd")
    try f.checkout.path.write(to: cwd, atomically: true, encoding: .utf8)
    try await f.store.ingestGrok(root: f.root)
    let rows = try await f.store.daily(since: "0000", provider: .grok)
    let row = try #require(rows.first)
    #expect(row.project == f.checkout.path)
    #expect(row.tokens.total == 320)
    #expect(PriceTable.empty.cost(row) == nil)
    #expect(row.hasUnpriced)
}

@Test func grokIngestAllOnlyChecksPathsFromTheWatcher() async throws {
    let f = try GrokFixture()
    defer { f.remove() }
    let first = try f.write([GrokLog.resume], session: "parent")
    let other = try f.write([GrokLog.free], session: "long")
    #expect(try await f.store.ingestAll(only: [], grokRoot: f.root).filesScanned == 0)
    #expect(try await f.store.ingestAll(only: [first.path], grokRoot: f.root).filesScanned == 1)
    #expect(try await f.store.daily(since: "0000", provider: .grok).first?.tokens.total == 2040)
    #expect(try await f.store.ingestAll(only: [other.path], grokRoot: f.root).recordsAdded == 1)
}

@Test func grokMigrationPreservesVersionNineHistory() async throws {
    let f = try GrokFixture()
    defer { f.remove() }
    let db = try SQLiteDB(path: f.database.path)
    try db.exec("""
    DROP TABLE grok_cursor;
    DROP TABLE grok_record;
    DROP TABLE grok_key;
    DROP TABLE grok_child;
    PRAGMA user_version = 9;
    INSERT INTO daily_usage (day, provider, model, project, input)
    VALUES ('2026-09-10', 'codex', 'existing', '', 42);
    """)
    let migrated = try UsageStore(path: f.database)
    #expect(try db.run("PRAGMA user_version").first?.first?.int == 11)
    #expect(try db.run("SELECT name FROM sqlite_master WHERE type = 'table' AND name GLOB 'grok_*' ORDER BY name").compactMap { $0[0].text }
            == ["grok_child", "grok_cursor", "grok_key", "grok_record"])
    #expect(try await migrated.daily(since: "0000", provider: .codex).first?.tokens.input == 42)
}

@Test func grokAChildImportedLaterRevisesItsParentOnlyOnce() async throws {
    let f = try GrokFixture()
    defer { f.remove() }
    let parent = try f.write([GrokLog.spawn, GrokLog.finish, GrokLog.parentTurn], session: "parent")
    try await f.store.ingestGrok(root: f.root, only: [parent.path])
    #expect(try await f.store.daily(since: "0000", provider: .grok).map(\.tokens.total).reduce(0, +) == 3330)

    // The child's complete log arrives later in a different checkout.
    let other = f.dir.appendingPathComponent("helper")
    try FileManager.default.createDirectory(at: other.appendingPathComponent(".git"), withIntermediateDirectories: true)
    let folder = "%2F" + other.path.dropFirst().replacingOccurrences(of: "/", with: "%2F")
    let child = try f.write([GrokLog.childTurn], session: "child", folder: folder)
    try await f.store.ingestGrok(root: f.root, only: [child.path])
    let rows = try await f.store.daily(since: "0000", provider: .grok)
    #expect(rows.count == 2)
    #expect(rows.map(\.tokens.total).reduce(0, +) == 3330)
    #expect(rows.first { $0.model == "grok-4.5-served" }?.project == other.path)
    #expect(rows.first { $0.model == "grok-4.5-served" }?.reportedCost == 0.2)

    // A newer partial copy of the child cannot replace its saved usage for parent subtraction.
    let partial = try f.write(["{}"], session: "child")
    try await f.store.ingestGrok(root: f.root, only: [partial.path])
    let fork = try f.write([GrokLog.spawn, GrokLog.finish, GrokLog.parentTurn].map {
        $0.replacingOccurrences(of: #""sessionId":"parent""#, with: #""sessionId":"fork""#)
    }, session: "fork")
    #expect(try await f.store.ingestGrok(root: f.root, only: [fork.path]).recordsAdded == 0)
    #expect(Set(try await f.store.daily(since: "0000", provider: .grok)) == Set(rows))
}

@Test func grokSecondsOnlyFinishIncludesChildWithinTheSameSecond() async throws {
    let f = try GrokFixture()
    defer { f.remove() }
    // The child's turn is at 1796074881912 ms, within the finish's reported second.
    let finish = GrokLog.finish
        .replacingOccurrences(of: #","timestamp_us":1796074881965794"#, with: "")
        .replacingOccurrences(of: #","_meta":{"agentTimestampMs":1796074881965}"#, with: "")
    _ = try f.write([GrokLog.spawn, finish, GrokLog.parentTurn], session: "parent")
    _ = try f.write([GrokLog.childTurn], session: "child")
    try await f.store.ingestGrok(root: f.root)
    let rows = try await f.store.daily(since: "0000", provider: .grok)
    #expect(rows.map(\.tokens.total).reduce(0, +) == 3330)
    #expect(rows.compactMap(\.reportedCost).reduce(0, +) == 3.7)
}

@Test func grokUsesMicrosecondsBeforeSecondsAndRequiresAPromptID() async throws {
    let f = try GrokFixture()
    defer { f.remove() }
    // A real fork reserializes the top-level timestamp. Keep the microsecond field to exercise
    // the fallback when the envelope lacks an agent timestamp.
    let parent = GrokLog.resume.replacingOccurrences(of: #","_meta":{"agentTimestampMs":1796074882350}"#, with: "")
    let copy = parent.replacingOccurrences(of: #""timestamp":1796074882"#, with: #""timestamp":1796074999"#)
    let noPrompt = GrokLog.free.replacingOccurrences(of: #","prompt_id":"free""#, with: "")
    _ = try f.write([parent, noPrompt], session: "parent")
    _ = try f.write([copy], session: "fork")
    try await f.store.ingestGrok(root: f.root)
    let rows = try await f.store.daily(since: "0000", provider: .grok)
    #expect(rows.map(\.tokens.total).reduce(0, +) == 2040)
}
