import Foundation
import Testing
@testable import TinybarCore

/// Protocol Buffers as the Antigravity CLI writes its conversations, built by hand. Field numbers
/// and their order follow real databases; identifiers and counts are made up.
private enum PB {
    static func varint(_ value: UInt64) -> [UInt8] {
        var value = value, out: [UInt8] = []
        repeat {
            out.append(UInt8(value & 0x7F) | (value >= 0x80 ? 0x80 : 0))
            value >>= 7
        } while value > 0
        return out
    }

    static func int(_ number: Int, _ value: UInt64) -> [UInt8] { varint(UInt64(number << 3)) + varint(value) }
    static func bytes(_ number: Int, _ value: [UInt8]) -> [UInt8] { varint(UInt64(number << 3 | 2)) + varint(UInt64(value.count)) + value }
    static func string(_ number: Int, _ value: String) -> [UInt8] { bytes(number, Array(value.utf8)) }
    static func time(_ number: Int, _ seconds: Int64, nanos: UInt64 = 250_000_000) -> [UInt8] {
        bytes(number, int(1, UInt64(seconds)) + int(2, nanos))
    }
}

private struct Usage {
    var input: UInt64 = 0, output: UInt64 = 0, cached: UInt64 = 0
    var response: String? = nil

    /// Output is thinking plus text; 1 and 6 aren't token counts.
    var encoded: [UInt8] {
        var out = PB.int(1, 1532) + PB.int(2, input) + PB.int(3, output)
        if cached > 0 { out += PB.int(5, cached) }
        out += PB.int(6, 24)
        if let response { out += PB.string(7, response) }
        return out + PB.int(9, output / 3) + PB.int(10, output - output / 3)
    }
}

private struct Conversation {
    let url: URL
    /// Kept open, so writes stay in the WAL as while agy runs.
    let db: SQLiteDB

    init(root: URL, id: String, workspace: URL) throws {
        url = root.appendingPathComponent("\(id).db")
        db = try SQLiteDB(path: url.path)
        try db.exec("""
        CREATE TABLE steps (idx integer, step_type integer NOT NULL DEFAULT 0, metadata blob, step_payload blob, PRIMARY KEY (idx));
        CREATE TABLE gen_metadata (idx integer, data blob, size integer NOT NULL DEFAULT 0, PRIMARY KEY (idx));
        CREATE TABLE trajectory_metadata_blob (id text DEFAULT "main", data blob, PRIMARY KEY (id));
        """)
        let uri = workspace.absoluteString
        try insert("trajectory_metadata_blob (id, data)", "'main'", PB.bytes(1, PB.string(1, uri) + PB.string(2, uri)))
    }

    /// The generation's request comes first and can be large; its usage and model follow.
    func generation(_ index: Int, steps: [Int], model: String? = "gemini-4-neon", usage: Usage, request: Int = 0) throws {
        var generation = request > 0 ? PB.bytes(1, [UInt8](repeating: 0x41, count: request / 2)) + PB.bytes(2, [UInt8](repeating: 0x42, count: request / 2)) : []
        generation += PB.int(3, 1532) + PB.bytes(4, usage.encoded) + PB.bytes(11, PB.int(1, 7))
        if let model { generation += PB.string(19, model) }
        generation += PB.bytes(20, PB.string(1, "used_claude") + PB.string(2, "false"))
        let packed = steps.flatMap { PB.varint(UInt64($0)) }
        let data = (steps.isEmpty ? [] : PB.bytes(2, packed)) + PB.string(4, "trajectory") + PB.bytes(1, generation)
        try insert("gen_metadata (idx, data, size)", "\(index)", data, extra: ", \(data.count)")
    }

    /// The reply step gets its completion time and the request's usage in one write.
    func step(_ index: Int, created: Int64, completed: Int64?, nanos: UInt64 = 250_000_000, usage: Usage) throws {
        var metadata = PB.time(1, created) + PB.int(3, 2)
        if let completed {
            metadata += PB.time(6, completed - 1) + PB.time(7, completed, nanos: nanos) + PB.time(8, completed) + PB.bytes(9, usage.encoded)
        }
        try db.run("DELETE FROM steps WHERE idx = ?", [.int(Int64(index))])
        try insert("steps (idx, metadata)", "\(index)", metadata)
    }

    private func insert(_ table: String, _ key: String, _ blob: [UInt8], extra: String = "") throws {
        let hex = blob.map { String(format: "%02X", $0) }.joined()
        try db.exec("INSERT OR REPLACE INTO \(table) VALUES (\(key), X'\(hex)'\(extra))")
    }
}

private struct GeminiFixture {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("gemini-\(UUID())")
    let store: UsageStore
    let checkout: URL
    var root: URL { dir.appendingPathComponent("conversations") }

    init() throws {
        checkout = dir.appendingPathComponent("my proj")
        try FileManager.default.createDirectory(at: checkout.appendingPathComponent(".git"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: dir.appendingPathComponent("conversations"), withIntermediateDirectories: true)
        store = try UsageStore(path: dir.appendingPathComponent("usage.sqlite"))
    }

    func conversation(_ id: String) throws -> Conversation { try Conversation(root: root, id: id, workspace: checkout) }
    func ingest(only: Set<String>? = nil) async throws -> UsageStore.IngestResult { try await store.ingestGemini(roots: [root], only: only) }
    func rows() async throws -> [DailyUsage] { try await store.daily(since: "0000", provider: .gemini) }
    func remove() { try? FileManager.default.removeItem(at: dir) }
}

private let completed: Int64 = 1_796_298_626

@Test func geminiCountsAFinishedGenerationOnTheDayItCompleted() async throws {
    let f = try GeminiFixture()
    defer { f.remove() }
    let c = try f.conversation("c1")
    let usage = Usage(input: 8187, output: 607, cached: 13231, response: "r1")
    try c.generation(0, steps: [1, 2], model: "Gemini-4-Neon", usage: usage)
    try c.step(1, created: completed - 12, completed: completed, usage: usage)
    try c.step(2, created: completed, completed: nil, usage: usage)

    #expect(try await f.ingest().recordsAdded == 1)
    let rows = try await f.rows()
    let row = try #require(rows.first)
    #expect(rows.count == 1)
    #expect(row.model == "gemini-4-neon")
    #expect(row.project == f.checkout.path)
    #expect(row.day == DayKey.string(for: Date(timeIntervalSince1970: Double(completed))))
    #expect(row.tokens == TokenCounts(input: 8187, output: 607, cacheRead: 13231))
}

@Test func geminiWaitsForAStreamingGenerationAndCountsItOnce() async throws {
    let f = try GeminiFixture()
    defer { f.remove() }
    let c = try f.conversation("c1")
    let first = Usage(input: 1000, output: 100, response: "r1")
    let second = Usage(input: 200, output: 20, cached: 1100, response: "r2")
    try c.generation(0, steps: [1], usage: first)
    try c.step(1, created: completed - 5, completed: completed, usage: first)
    try c.generation(1, steps: [2], usage: Usage())
    try c.step(2, created: completed + 1, completed: nil, usage: Usage())

    #expect(try await f.ingest().recordsAdded == 1)
    #expect(try await f.ingest().filesScanned == 0)

    try c.generation(1, steps: [2], usage: second)
    try c.step(2, created: completed + 1, completed: completed + 9, usage: second)
    #expect(try await f.ingest().recordsAdded == 1)
    try c.step(3, created: completed + 10, completed: nil, usage: Usage())
    #expect(try await f.ingest().recordsAdded == 0)
    #expect(try await f.rows().map(\.tokens.total).reduce(0, +) == 1100 + 1320)
}

@Test func geminiPassesOverAGenerationThatNeverFinished() async throws {
    let f = try GeminiFixture()
    defer { f.remove() }
    let c = try f.conversation("c1")
    let usage = Usage(input: 500, output: 50, response: "r2")
    // An interrupted request keeps its row, with no model, steps or tokens.
    try c.generation(0, steps: [], model: nil, usage: Usage(), request: 4096)
    try c.generation(1, steps: [1], usage: usage)
    try c.step(1, created: completed - 5, completed: completed, usage: usage)

    #expect(try await f.ingest().recordsAdded == 1)
    let cursor = try SQLiteDB(path: f.dir.appendingPathComponent("usage.sqlite").path)
        .run("SELECT next FROM gemini_cursor").first?.first?.int
    #expect(cursor == 2)
}

@Test func geminiSkipsALargeRequestWithoutReadingIt() async throws {
    let f = try GeminiFixture()
    defer { f.remove() }
    let c = try f.conversation("c1")
    // Bigger than the 64 KB a single field may load, so only skipping it can reach the model.
    let usage = Usage(input: 4_000_000, output: 900, cached: 120_000, response: "r1")
    try c.generation(0, steps: [1], usage: usage, request: 3_000_000)
    try c.step(1, created: completed - 30, completed: completed, usage: usage)

    #expect(try await f.ingest().recordsAdded == 1)
    let row = try #require(try await f.rows().first)
    #expect(row.tokens == TokenCounts(input: 4_000_000, output: 900, cacheRead: 120_000))
    #expect(row.long[ContextBand.sizes.last!] == row.tokens)
}

@Test func geminiCountsAResponseOnceAcrossCopiedConversations() async throws {
    let f = try GeminiFixture()
    defer { f.remove() }
    let usage = Usage(input: 300, output: 30, response: "same")
    for id in ["original", "copy"] {
        let c = try f.conversation(id)
        try c.generation(0, steps: [1], usage: usage)
        try c.step(1, created: completed - 5, completed: completed, usage: usage)
    }
    let other = try f.conversation("other")
    let unnamed = Usage(input: 40, output: 4)
    try other.generation(0, steps: [1], usage: unnamed)
    try other.step(1, created: completed - 5, completed: completed, usage: unnamed)

    #expect(try await f.ingest().recordsAdded == 2)
    #expect(try await f.rows().map(\.tokens.total).reduce(0, +) == 330 + 44)
}

@Test func geminiSkipsAnImpossibleCountAndKeysAnEmptyResponseIdByItsPlace() async throws {
    let f = try GeminiFixture()
    defer { f.remove() }
    let c = try f.conversation("c1")
    // A negative proto3 int64 is a ten-byte varint above Int64.max.
    let corrupt = Usage(input: UInt64.max, output: 10, response: "bad")
    let first = Usage(input: 100, output: 10, response: "")
    let second = Usage(input: 200, output: 20, response: "")
    for (index, usage) in [corrupt, first, second].enumerated() {
        try c.generation(index, steps: [index + 1], usage: usage)
        try c.step(index + 1, created: completed - 5, completed: completed, usage: usage)
    }

    #expect(try await f.ingest().recordsAdded == 2)
    #expect(try await f.rows().map(\.tokens.total).reduce(0, +) == 110 + 220)
}

@Test func geminiIngestAllOnlyChecksConversationsFromTheWatcher() async throws {
    let f = try GeminiFixture()
    defer { f.remove() }
    let usage = Usage(input: 100, output: 10, response: "r1")
    let c = try f.conversation("c1")
    try c.generation(0, steps: [1], usage: usage)
    try c.step(1, created: completed - 5, completed: completed, usage: usage)
    let grok = f.dir.appendingPathComponent("grok")
    let wal = c.url.path + "-wal"
    #expect(FileManager.default.fileExists(atPath: wal))

    #expect(try await f.store.ingestAll(only: [], grokRoot: grok, geminiRoots: [f.root], openCodeDatabase: nil).filesScanned == 0)
    #expect(try await f.store.ingestAll(only: [f.root.appendingPathComponent("c1.db-shm").path], grokRoot: grok, geminiRoots: [f.root], openCodeDatabase: nil).filesScanned == 0)
    #expect(try await f.store.ingestAll(only: [wal], grokRoot: grok, geminiRoots: [f.root], openCodeDatabase: nil).recordsAdded == 1)
    #expect(try await f.store.ingestAll(only: [wal, c.url.path], grokRoot: grok, geminiRoots: [f.root], openCodeDatabase: nil).filesScanned == 0)
}

@Test func geminiMigrationPreservesVersionTenHistory() async throws {
    let f = try GeminiFixture()
    defer { f.remove() }
    let path = f.dir.appendingPathComponent("usage.sqlite")
    let db = try SQLiteDB(path: path.path)
    try db.exec("""
    DROP TABLE gemini_cursor;
    DROP TABLE gemini_response;
    PRAGMA user_version = 10;
    INSERT INTO daily_usage (day, provider, model, project, input) VALUES ('2026-09-10', 'codex', 'existing', '', 42);
    """)
    let migrated = try UsageStore(path: path)
    #expect(try db.run("PRAGMA user_version").first?.first?.int == 11)
    #expect(try db.run("SELECT name FROM sqlite_master WHERE type = 'table' AND name GLOB 'gemini_*' ORDER BY name").compactMap { $0[0].text }
            == ["gemini_cursor", "gemini_response"])
    #expect(try await migrated.daily(since: "0000", provider: .codex).first?.tokens.input == 42)
}

@Test func geminiPricesComeFromMakersTablesAndUnknownModelsStayUnpriced() throws {
    let json = #"""
    {"anthropic":{"models":{"claude-opus-5-5":{"cost":{"input":5,"output":25}}}},
     "openai":{"models":{"gpt-6-astra":{"cost":{"input":6,"output":30}}}},
     "google":{"models":{"gemini-4-neon":{"cost":{"input":3,"output":15,"cache_read":0.15}}}}}
    """#
    let table = try PriceTable.parse(Data(json.utf8), fetchedAt: nil)
    let tokens = TokenCounts(input: 1_000_000, output: 100_000, cacheRead: 2_000_000)
    #expect(table.cost(provider: .gemini, model: "gemini-4-neon", tokens: tokens) == 3 + 1.5 + 0.3)
    #expect(table.price(provider: .gemini, model: "claude-opus-5-5")?.input == 5)
    #expect(table.price(provider: .gemini, model: "claude-opus-5-5-20260101")?.output == 25)
    #expect(table.price(provider: .gemini, model: "gpt-6-astra")?.output == 30)
    #expect(table.cost(provider: .gemini, model: "gemini-3.8-flash-n", tokens: tokens) == nil)
}

/// A state folder agy was pointed at by another app, as `--gemini-dir` with `--app-data-dir` does.
private func stateFolder(in dir: URL, _ name: String, marker: String? = "conversation_summaries.db") throws -> URL {
    let folder = dir.appendingPathComponent(name, isDirectory: true)
    try FileManager.default.createDirectory(at: folder.appendingPathComponent("conversations"), withIntermediateDirectories: true)
    if let marker { try Data().write(to: folder.appendingPathComponent(marker)) }
    return folder
}

@Test func geminiCountsAnAddedStateFolderAndAConversationInBothOnce() async throws {
    let f = try GeminiFixture()
    defer { f.remove() }
    let state = try stateFolder(in: f.dir, "app state")
    let elsewhere = try stateFolder(in: f.dir, "not agy", marker: nil)
    let roots = agyKind(defaultFolder: f.dir).logRoots(added: [state, elsewhere, state])
    #expect(roots == [f.root, state.appendingPathComponent("conversations")].map { $0.resolvingSymlinksInPath() })

    let shared = Usage(input: 100, output: 10, response: "shared")
    let own = Usage(input: 200, output: 20, response: "own")
    let original = try f.conversation("c1")
    try original.generation(0, steps: [1], usage: shared)
    try original.step(1, created: completed - 5, completed: completed, usage: shared)
    let copy = try Conversation(root: state.appendingPathComponent("conversations"), id: "c1", workspace: f.checkout)
    try copy.generation(0, steps: [1], usage: shared)
    try copy.step(1, created: completed - 5, completed: completed, usage: shared)
    try copy.generation(1, steps: [2], usage: own)
    try copy.step(2, created: completed - 2, completed: completed, usage: own)

    let both = [f.root, roots[1]]
    #expect(try await f.store.ingestGemini(roots: both).recordsAdded == 2)
    #expect(try await f.rows().map(\.tokens.total).reduce(0, +) == 110 + 220)

    // The watcher's paths in the added folder are matched to it too.
    let later = Usage(input: 300, output: 30, response: "later")
    try copy.generation(2, steps: [3], usage: later)
    try copy.step(3, created: completed - 1, completed: completed, usage: later)
    let grok = f.dir.appendingPathComponent("grok")
    #expect(try await f.store.ingestAll(only: [copy.url.path + "-wal"], grokRoot: grok, geminiRoots: both, openCodeDatabase: nil).recordsAdded == 1)
}

/// Antigravity's table with its default folder somewhere a test controls.
private func agyKind(defaultFolder: URL) -> LogFolderKind {
    let agy = LogFolderKind.antigravity
    return LogFolderKind(provider: agy.provider, cli: agy.cli, variable: agy.variable, files: agy.files, logs: agy.logs,
                         defaultFolder: { defaultFolder })
}

@Test func aMissingDefaultAgyFolderIsNotALogRoot() throws {
    let f = try GeminiFixture()
    defer { f.remove() }
    // Its watcher would fall back to the nearest existing parent, often the home folder.
    let missing = f.dir.appendingPathComponent("no agy yet")
    #expect(agyKind(defaultFolder: missing).logRoots(added: []).isEmpty)
    try FileManager.default.createDirectory(at: missing.appendingPathComponent("conversations"), withIntermediateDirectories: true)
    #expect(agyKind(defaultFolder: missing).logRoots(added: []) == [missing.appendingPathComponent("conversations").resolvingSymlinksInPath()])
}

@Test func geminiSkipsAGenerationAtTheLastIndexWithoutTrapping() async throws {
    let f = try GeminiFixture()
    defer { f.remove() }
    let c = try f.conversation("c1")
    let usage = Usage(input: 100, output: 10, response: "r1")
    try c.generation(Int(Int64.max), steps: [1], usage: usage)
    try c.step(1, created: completed - 5, completed: completed, usage: usage)
    #expect(try await f.ingest().recordsAdded == 0)
}

@Test func geminiPassesOverAnImpossibleCompletionTime() async throws {
    let f = try GeminiFixture()
    defer { f.remove() }
    let c = try f.conversation("c1")
    let corrupt = Usage(input: 100, output: 10, response: "r1")
    try c.generation(0, steps: [1], usage: corrupt)
    try c.step(1, created: completed - 5, completed: 1 << 62, usage: corrupt)
    #expect(try await f.ingest().recordsAdded == 0)
    #expect(try await f.rows().isEmpty)
}

@Test func geminiCountsAReplyInTheLastNanosecondOfADayOnThatDay() async throws {
    let f = try GeminiFixture()
    defer { f.remove() }
    let c = try f.conversation("c1")
    let usage = Usage(input: 100, output: 10, response: "r1")
    let lastSecond = Int64(Calendar.current.startOfDay(for: Date(timeIntervalSince1970: Double(completed))).timeIntervalSince1970) - 1
    try c.generation(0, steps: [1], usage: usage)
    try c.step(1, created: lastSecond - 5, completed: lastSecond, nanos: 999_999_999, usage: usage)
    #expect(try await f.ingest().recordsAdded == 1)
    #expect(try await f.rows().map(\.day) == [DayKey.string(for: Date(timeIntervalSince1970: Double(lastSecond)))])
}

@Test func aMessageWithAnInvalidFieldNumberIsRejected() {
    #expect(Proto(PB.int(1, 5))?.varint(1) == 5)
    // Zero-filled bytes read as field 0 over and over, as a media field misread after a flipped bit would.
    #expect(Proto([UInt8](repeating: 0, count: 4096)) == nil)
    #expect(Proto(PB.varint(1 << 32) + PB.varint(5)) == nil)
}

@Test func aVarintPastSixtyFourBitsIsRejected() {
    #expect(Proto.varint([UInt8](repeating: 0xFF, count: 9) + [0x01]) == .max)
    #expect(Proto.varint([UInt8](repeating: 0x80, count: 9) + [0x02]) == nil)
    #expect(Proto.varint([UInt8](repeating: 0x80, count: 10) + [0x00]) == nil)
}

@Test func onlyAnAgyStateFolderIsAddedForItsLogs() throws {
    let f = try GeminiFixture()
    defer { f.remove() }
    #expect(AddedLoginFolders.logKinds(in: try stateFolder(in: f.dir, "acp")).map(\.provider) == [.gemini])
    #expect(AddedLoginFolders.logKinds(in: try stateFolder(in: f.dir, "installed", marker: "installation_id")).map(\.provider) == [.gemini])
    #expect(AddedLoginFolders.logKinds(in: try stateFolder(in: f.dir, "bare", marker: nil)).isEmpty)
    #expect(AddedLoginFolders.logKinds(in: f.dir).isEmpty, "conversations alone, no agy files")
    // It holds no login: limits stay with `agy -p /usage`.
    #expect(AddedLoginFolders.providers(in: try stateFolder(in: f.dir, "acp2")).isEmpty)
    let prompt = AddedLoginFolders.agentPrompt(domain: "d")
    #expect(prompt.contains("Antigravity CLI"))
    #expect(prompt.contains("--gemini-dir"))
    #expect(prompt.contains("conversation_summaries.db"))
}
