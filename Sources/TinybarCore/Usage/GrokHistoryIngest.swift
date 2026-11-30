import Foundation

extension UsageStore {
    static let grokHistorySchema = """
    CREATE TABLE IF NOT EXISTS grok_cursor (
        path TEXT PRIMARY KEY, inode INTEGER NOT NULL, size INTEGER NOT NULL,
        mtime INTEGER NOT NULL, offset INTEGER NOT NULL
    ) WITHOUT ROWID;
    CREATE TABLE IF NOT EXISTS grok_record (
        id INTEGER PRIMARY KEY, day TEXT NOT NULL, model TEXT NOT NULL, project TEXT NOT NULL,
        input INTEGER NOT NULL, output INTEGER NOT NULL, cache_write INTEGER NOT NULL, cache_read INTEGER NOT NULL,
        cost_ticks INTEGER
    );
    CREATE INDEX IF NOT EXISTS grok_record_daily ON grok_record (day, model, project);
    CREATE TABLE IF NOT EXISTS grok_key (
        key TEXT PRIMARY KEY, record INTEGER NOT NULL, turn TEXT NOT NULL, session TEXT NOT NULL,
        millis INTEGER NOT NULL, gross TEXT
    ) WITHOUT ROWID;
    CREATE INDEX IF NOT EXISTS grok_key_session ON grok_key (session, millis);
    CREATE INDEX IF NOT EXISTS grok_key_turn ON grok_key (turn);
    CREATE TABLE IF NOT EXISTS grok_child (
        path TEXT NOT NULL, child TEXT NOT NULL, prompt TEXT NOT NULL, finished INTEGER NOT NULL,
        turn TEXT,
        PRIMARY KEY (path, child)
    ) WITHOUT ROWID;
    CREATE INDEX IF NOT EXISTS grok_child_turn ON grok_child (turn);
    CREATE INDEX IF NOT EXISTS grok_child_session ON grok_child (child);
    """

    /// Checks only the changed session logs when called from the log watcher.
    @discardableResult
    func ingestGrok(
        root: URL = GrokHistory.sessionsRoot(), only: Set<String>? = nil,
        progress: (@Sendable (IngestProgress) -> Void)? = nil
    ) throws -> IngestResult {
        var changed: [(String, FileStamp)] = []
        func check(_ path: String, _ stamp: FileStamp) throws {
            guard GrokHistory.folders(of: path, under: root) != nil else { return }
            if try grokCursor(path)?.stamp != stamp { changed.append((path, stamp)) }
        }
        if let only {
            for path in only where GrokHistory.folders(of: path, under: root) != nil {
                if let stamp = Self.stamp(path) { try check(path, stamp) }
            }
        } else {
            try Self.walkJSONL(root.path, check)
        }

        var result = IngestResult(filesScanned: 0, bytesRead: 0, recordsAdded: 0)
        changed.sort { ($0.1.mtime, $0.0) < ($1.1.mtime, $1.0) }
        for (index, (path, _)) in changed.enumerated() {
            do {
                try db.transaction {
                    if let read = try ingestGrokFile(path, root: root) {
                        result.filesScanned += 1
                        result.bytesRead += read.bytes
                        result.recordsAdded += read.records
                    }
                }
            } catch let error as NSError where error.domain == NSPOSIXErrorDomain && error.code == Int(ENOENT) {
                // A session removed after discovery is gone; keep the totals already on disk.
            }
            progress?(IngestProgress(filesDone: index + 1, filesTotal: changed.count))
        }
        return result
    }

    private typealias Spend = GrokHistory.Spend

    private func ingestGrokFile(_ path: String, root: URL) throws -> (bytes: Int64, records: Int)? {
        // Check under the write lock in case an import advanced this cursor.
        let cursor = try grokCursor(path)
        guard let stamp = Self.stamp(path), cursor?.stamp != stamp,
              let folders = GrokHistory.folders(of: path, under: root)
        else { return nil }
        let offset = cursor.flatMap {
            $0.stamp.inode == stamp.inode && stamp.size > $0.stamp.size ? $0.offset : nil
        } ?? 0
        var added = 0
        var changedSessions = Set<String>()
        let pathValue = SQLiteDB.Value.text(path)
        if offset == 0 { try db.run("DELETE FROM grok_child WHERE path = ? AND turn IS NULL", [pathValue]) }
        let project = projects.project(for: GrokHistory.cwd(of: folders.cwd, under: root))
        let end = try JSONLReader.forEachLine(url: URL(fileURLWithPath: path), from: offset, until: stamp.size) { line in
            switch GrokHistory.event(line) {
            case let .spawned(child, prompt):
                try db.run("INSERT OR IGNORE INTO grok_child (path, child, prompt, finished) VALUES (?, ?, ?, 0)",
                           [pathValue, .text(child), .text(prompt)])
            case let .finished(child, millis):
                // 0 is pending, 1 means finished without its own timestamp.
                try db.run("UPDATE grok_child SET finished = ? WHERE path = ? AND child = ? AND turn IS NULL",
                           [.int(millis ?? 1), pathValue, .text(child)])
            case let .turn(turn):
                let prompt: [SQLiteDB.Value] = [pathValue, .text(turn.prompt)]
                if let millis = turn.millis, !turn.models.isEmpty {
                    let key = "grok:\(turn.prompt):\(millis)"
                    try db.run("""
                    UPDATE grok_child SET turn = ?, finished = CASE WHEN finished = 1 THEN ? ELSE finished END
                    WHERE path = ? AND prompt = ? AND finished > 0 AND turn IS NULL
                    """, [.text(key), .int(millis)] + prompt)
                    let session = turn.origin ?? folders.session
                    let day = DayKey.string(for: Date(timeIntervalSince1970: Double(millis) / 1000))
                    let deductions = try grokDeductions(turn: key)
                    for (model, spend) in turn.models {
                        if try countGrok(turn: key, session: session, millis: millis, day: day, model: model,
                                         project: project, spend: spend, deductions: deductions) {
                            added += 1
                            changedSessions.insert(session)
                        }
                    }
                }
                // A finish after this turn must not be attributed to a later reuse of its prompt id.
                try db.run("DELETE FROM grok_child WHERE path = ? AND prompt = ? AND turn IS NULL", prompt)
            case nil:
                break
            }
        }
        for session in changedSessions { try reconcileGrokParents(of: session) }
        try db.run("INSERT OR REPLACE INTO grok_cursor VALUES (?, ?, ?, ?, ?)",
                   [pathValue, .int(stamp.inode), .int(stamp.size), .int(stamp.mtime), .int(end)])
        return (end - offset, added)
    }

    private func grokCursor(_ path: String) throws -> Cursor? {
        guard let row = try db.run("SELECT inode, size, mtime, offset FROM grok_cursor WHERE path = ?", [.text(path)]).first else { return nil }
        return Cursor(stamp: FileStamp(inode: row[0].int, size: row[1].int, mtime: row[2].int), offset: row[3].int, state: nil)
    }

    /// The records already counted in folded child sessions, before their own deductions.
    /// The same relation can be present in several copies of a parent log.
    private func grokDeductions(turn: String) throws -> (folded: Bool, models: [String: Spend]) {
        var totals: [String: Spend] = [:]
        let records = try db.run("""
        SELECT r.model, r.input, r.output, r.cache_write, r.cache_read, r.cost_ticks, k.gross
        FROM (SELECT child, max(finished) AS finished FROM grok_child WHERE turn = ? GROUP BY child) AS link
        LEFT JOIN grok_key AS k ON k.session = link.child AND k.millis <= link.finished
        LEFT JOIN grok_record AS r ON r.id = k.record
        """, [.text(turn)])
        for row in records {
            guard let model = row[0].text else { continue }
            let spend = Self.grokGross(row[6]) ?? Spend(row[1...5])
            if totals[model] == nil { totals[model] = spend }
            else { totals[model]?.add(spend) }
        }
        return (!records.isEmpty, totals)
    }

    /// If a child is imported after its parent, revise the parent in the same transaction that
    /// counts the child. This covers either read order and a child log restored from a backup.
    private func reconcileGrokParents(of child: String) throws {
        for row in try db.run("SELECT DISTINCT turn FROM grok_child WHERE child = ? AND turn IS NOT NULL", [.text(child)]) {
            guard let turn = row[0].text else { continue }
            let deductions = try grokDeductions(turn: turn).models
            let rows = try db.run("""
            SELECT r.id, r.day, r.model, r.project, r.input, r.output, r.cache_write, r.cache_read, r.cost_ticks, k.gross
            FROM grok_key AS k JOIN grok_record AS r ON r.id = k.record WHERE k.turn = ?
            """, [.text(turn)])
            for row in rows {
                guard let day = row[1].text, let model = row[2].text, let project = row[3].text,
                      let gross = Self.grokGross(row[9]) else { continue }
                try updateGrok(row[0], day: day, model: model, project: project,
                               old: Spend(row[4...8]), new: gross.subtracting(deductions[model]))
            }
        }
    }

    /// A fork preserves the prompt and timestamp, even though its session ID changes.
    private func countGrok(
        turn: String, session: String, millis: Int64, day: String, model: String, project: String, spend: Spend,
        deductions: (folded: Bool, models: [String: Spend])
    ) throws -> Bool {
        let key = SQLiteDB.Value.text(turn + ":" + model)
        let table = """
        SELECT r.id, r.day, r.project, r.input, r.output, r.cache_write, r.cache_read, r.cost_ticks, k.gross
        FROM grok_key AS k JOIN grok_record AS r ON r.id = k.record WHERE k.key = ?
        """
        if let row = try db.run(table, [key]).first {
            let previous = Spend(row[3...7])
            let previousGross = Self.grokGross(row[8]) ?? previous
            let gross = previousGross.merging(spend)
            let net = gross.subtracting(deductions.models[model])
            let grossChanged = deductions.folded && (row[8].text == nil || gross != previousGross)
            guard grossChanged || net != previous else { return false }
            if grossChanged {
                try db.run("UPDATE grok_key SET gross = ? WHERE key = ?", [try Self.grokGrossValue(gross), key])
            }
            try updateGrok(row[0], day: row[1].text ?? day, model: model, project: row[2].text ?? project, old: previous, new: net)
        } else {
            let net = spend.subtracting(deductions.models[model])
            try db.run("INSERT INTO grok_record (day, model, project, input, output, cache_write, cache_read, cost_ticks) VALUES (?, ?, ?, ?, ?, ?, ?, ?)",
                       [.text(day), .text(model), .text(project)] + net.bindings)
            try db.run("INSERT INTO grok_key (key, record, turn, session, millis, gross) VALUES (?, last_insert_rowid(), ?, ?, ?, ?)",
                       [key, .text(turn), .text(session), .int(millis), try Self.grokGrossValue(deductions.folded ? spend : nil)])
            if !net.tokens.isZero { try addTokens(day: day, provider: .grok, model: model, project: project, net.tokens) }
        }
        return true
    }

    private func updateGrok(_ id: SQLiteDB.Value, day: String, model: String, project: String, old: Spend, new: Spend) throws {
        guard old != new else { return }
        if old.tokens != new.tokens {
            var delta = new.tokens
            delta += -old.tokens
            try addDaily(day: day, provider: .grok, model: model, project: project, delta)
            if let band = ContextBand.of(old.tokens) { try addLong(day: day, provider: .grok, model: model, project: project, band: band, -old.tokens) }
            if let band = ContextBand.of(new.tokens) { try addLong(day: day, provider: .grok, model: model, project: project, band: band, new.tokens) }
            if new.tokens.isZero {
                try db.run("""
                DELETE FROM daily_usage WHERE day = ? AND provider = 'grok' AND model = ? AND project = ?
                AND input = 0 AND output = 0 AND cache_write = 0 AND cache_read = 0
                """, [.text(day), .text(model), .text(project)])
            }
        }
        try db.run("UPDATE grok_record SET input = ?, output = ?, cache_write = ?, cache_read = ?, cost_ticks = ? WHERE id = ?",
                   new.bindings + [id])
    }

    private static func grokGross(_ value: SQLiteDB.Value) -> Spend? {
        value.text.flatMap { try? JSONDecoder().decode(Spend.self, from: Data($0.utf8)) }
    }

    private static func grokGrossValue(_ spend: Spend?) throws -> SQLiteDB.Value {
        guard let spend else { return .null }
        return .text(String(decoding: try JSONEncoder().encode(spend), as: UTF8.self))
    }

    struct GrokDay: Hashable {
        let day: String
        let model: String
        let project: String
    }

    func grokReportedCosts(since: String) throws -> [GrokDay: (known: Double?, partial: Bool)] {
        let rows = try db.run("""
        SELECT day, model, project, sum(cost_ticks), count(cost_ticks) < count(*)
        FROM grok_record WHERE day >= ? AND (input > 0 OR output > 0 OR cache_write > 0 OR cache_read > 0)
        GROUP BY day, model, project
        """, [.text(since)])
        return Dictionary(uniqueKeysWithValues: rows.compactMap { row in
            guard let day = row[0].text, let model = row[1].text, let project = row[2].text else { return nil }
            let key = GrokDay(day: day, model: model, project: project)
            let cost = row[3].optionalInt.map { Double($0) / GrokHistory.ticksPerDollar }
            return (key, (cost, row[4].int != 0))
        })
    }
}

private extension GrokHistory.Spend {
    init(_ values: ArraySlice<SQLiteDB.Value>) {
        let i = values.startIndex
        self.init(tokens: TokenCounts(input: values[i].int, output: values[i + 1].int,
                                      cacheWrite: values[i + 2].int, cacheRead: values[i + 3].int),
                  ticks: values[i + 4].optionalInt)
    }

    var bindings: [SQLiteDB.Value] {
        [.int(tokens.input), .int(tokens.output), .int(tokens.cacheWrite), .int(tokens.cacheRead), ticks.map(SQLiteDB.Value.int) ?? .null]
    }
}
