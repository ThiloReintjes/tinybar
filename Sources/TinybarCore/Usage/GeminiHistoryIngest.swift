import Foundation

extension UsageStore {
    /// `stamp` is the database's and its WAL's size and mtime at the last read, `next` the first
    /// generation that wasn't finished then. Response keys are kept for good, as with OpenCode.
    static let geminiHistorySchema = """
    CREATE TABLE IF NOT EXISTS gemini_cursor (
        path TEXT PRIMARY KEY, inode INTEGER NOT NULL, stamp TEXT NOT NULL, next INTEGER NOT NULL
    ) WITHOUT ROWID;
    CREATE TABLE IF NOT EXISTS gemini_response (key TEXT PRIMARY KEY) WITHOUT ROWID;
    """

    /// Checks only the changed conversations when called from the log watcher. agy writes to a
    /// conversation's WAL, so a change there counts as a change to its database.
    @discardableResult
    func ingestGemini(
        roots: [URL] = GeminiHistory.conversationsRoots(), only: Set<String>? = nil,
        progress: (@Sendable (IngestProgress) -> Void)? = nil
    ) throws -> IngestResult {
        let candidates = only.map(Array.init) ?? roots.flatMap { root in
            ((try? FileManager.default.contentsOfDirectory(atPath: root.path)) ?? []).map { root.path + "/" + $0 }
        }
        var changed: [(path: String, inode: Int64, stamp: String, next: Int64)] = []
        for path in Set(candidates.compactMap { GeminiHistory.database(of: $0, under: roots) }).sorted() {
            guard let stamp = Self.stamp(path) else { continue }
            let signature = "\(stamp.size):\(stamp.mtime)" + (Self.stamp(path + "-wal").map { "/\($0.size):\($0.mtime)" } ?? "")
            let cursor = try db.run("SELECT inode, stamp, next FROM gemini_cursor WHERE path = ?", [.text(path)]).first
            let sameFile = cursor?[0].int == stamp.inode
            if sameFile, cursor?[1].text == signature { continue }
            changed.append((path, stamp.inode, signature, sameFile ? cursor?[2].int ?? 0 : 0))
        }

        var result = IngestResult(filesScanned: 0, bytesRead: 0, recordsAdded: 0)
        for (index, file) in changed.enumerated() {
            // A database that can't be read now keeps its cursor and is tried on its next change.
            if let reading = GeminiHistory.read(database: URL(fileURLWithPath: file.path), from: file.next) {
                try db.transaction {
                    for row in reading.rows {
                        try db.run("INSERT OR IGNORE INTO gemini_response (key) VALUES (?)", [.text(row.key)])
                        guard db.changes > 0 else { continue }
                        try addTokens(day: DayKey.string(for: row.record.timestamp), provider: .gemini, model: row.record.model,
                                      project: projects.project(for: row.record.cwd), row.record.tokens)
                        result.recordsAdded += 1
                    }
                    try db.run("INSERT OR REPLACE INTO gemini_cursor (path, inode, stamp, next) VALUES (?, ?, ?, ?)",
                               [.text(file.path), .int(file.inode), .text(file.stamp), .int(reading.next)])
                }
                result.filesScanned += 1
            }
            progress?(IngestProgress(filesDone: index + 1, filesTotal: changed.count))
        }
        return result
    }
}
