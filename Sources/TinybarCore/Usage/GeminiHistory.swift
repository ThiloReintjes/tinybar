import Foundation
import SQLite3

/// Antigravity CLI conversations, one SQLite database each (SPEC §9, ADR 0017).
public enum GeminiHistory {
    /// The default state folder's conversations, then those of added folders agy keeps its state in.
    public static func conversationsRoots(added: [URL] = AddedLoginFolders.urls()) -> [URL] {
        LogFolderKind.antigravity.logRoots(added: added)
    }

    /// The conversation database a changed path belongs to: `<id>.db` itself or its WAL.
    static func database(of path: String, under roots: [URL]) -> String? {
        for root in roots {
            let prefix = root.path + "/"
            guard path.hasPrefix(prefix) else { continue }
            var name = path.dropFirst(prefix.count)
            if name.hasSuffix("-wal") { name = name.dropLast(4) }
            guard name.hasSuffix(".db"), name.count > 3, !name.contains("/") else { return nil }
            return prefix + name
        }
        return nil
    }

    struct Row {
        /// The API's response id, unique per request even if a conversation is copied.
        var key: String
        var record: UsageRecord
    }

    struct Reading {
        var rows: [Row]
        /// The first generation the next read has to look at again.
        var next: Int64
    }

    /// The finished generations from `start` on, read from a clone of the database and its WAL.
    /// nil if the database couldn't be read as expected, so the next ingest tries again.
    static func read(database: URL, from start: Int64) -> Reading? {
        let fallbackKey = database.deletingPathExtension().lastPathComponent
        return CredentialDatabase.read(database, cloneFirst: true) { handle -> Reading? in
            guard SQLiteDB.hasTable("gen_metadata", in: handle), SQLiteDB.hasTable("steps", in: handle),
                  let indexes = SQLiteDB.rows(handle, "SELECT idx FROM gen_metadata WHERE idx >= ? ORDER BY idx", [.int(start)])
            else { return nil }
            let cwd = SQLiteDB.blob(handle, "SELECT data FROM trajectory_metadata_blob WHERE id = 'main'")
                .flatMap { Proto($0)?.message(1)?.string(1) }
                .flatMap { URL(string: $0)?.path }
            var reading = Reading(rows: [], next: start)
            for row in indexes {
                // One still streaming is read again next time. One that never finished is passed
                // over once a later one has: a conversation runs one generation at a time.
                guard case let .int(index) = row[0], index < .max,
                      let (model, usage, completed) = generation(index, in: handle) else { continue }
                reading.next = index + 1
                // A corrupt or negative count would trap on conversion, so each is bounded first.
                let counts = [2, 3, 5].map { usage.varint($0) ?? 0 }
                guard counts.allSatisfy({ $0 < 1 << 40 }) else { continue }
                let tokens = TokenCounts(input: Int64(counts[0]), output: Int64(counts[1]), cacheRead: Int64(counts[2]))
                guard !tokens.isZero else { continue }
                reading.rows.append(Row(
                    key: usage.string(7).flatMap { $0.isEmpty ? nil : $0 } ?? "\(fallbackKey):\(index)",
                    record: UsageRecord(timestamp: completed, model: model, cwd: cwd, tokens: tokens)))
            }
            return reading
        }
    }

    /// A generation lists the steps it produced. Its first step is the model's reply, which gets a
    /// completion time and the request's usage in one write. The request itself can be tens of
    /// megabytes (inline video), so only the fields needed are read from the blob.
    private static func generation(_ index: Int64, in handle: OpaquePointer) -> (String, Proto, Date)? {
        var blob: OpaquePointer?
        guard sqlite3_blob_open(handle, "main", "gen_metadata", "data", index, 0, &blob) == SQLITE_OK, let blob else {
            sqlite3_blob_close(blob)
            return nil
        }
        defer { sqlite3_blob_close(blob) }
        let size = Int(sqlite3_blob_bytes(blob))
        let top = Proto(count: size) { offset, count in
            var bytes = [UInt8](repeating: 0, count: count)
            guard sqlite3_blob_read(blob, &bytes, Int32(count), Int32(offset)) == SQLITE_OK else { return nil }
            return bytes
        }
        guard let top, let step = top.bytes(2).flatMap({ Proto.varint($0) }).flatMap({ Int64(exactly: $0) }),
              let metadata = SQLiteDB.blob(handle, "SELECT metadata FROM steps WHERE idx = ?", [.int(step)]).flatMap(Proto.init),
              let completed = metadata.message(7), let seconds = completed.varint(1),
              // Before the year 10000, so a corrupt time can't file the tokens under no real day.
              seconds < 253_402_300_800,
              let usage = metadata.message(9),
              let model = top.message(1)?.string(19), !model.isEmpty
        else { return nil }
        // Whole seconds: only the day is kept, and adding the nanoseconds as a Double could round
        // a reply at 23:59:59.999999999 into the next day.
        return (ModelName.normalize(model), usage, Date(timeIntervalSince1970: TimeInterval(seconds)))
    }
}

/// A Protocol Buffers message read through `read(offset, count)`, so a field that isn't needed is
/// skipped without being read.
struct Proto {
    enum Value {
        case varint(UInt64)
        case bytes(Range<Int>)
    }

    private let read: (Int, Int) -> [UInt8]?
    private let fields: [(number: Int, value: Value)]

    init?(_ bytes: [UInt8]) {
        self.init(count: bytes.count) { offset, count in Array(bytes[offset..<offset + count]) }
    }

    init?(count: Int, read: @escaping (Int, Int) -> [UInt8]?) {
        self.init(range: 0..<count, read: read)
    }

    private init?(range: Range<Int>, read: @escaping (Int, Int) -> [UInt8]?) {
        var fields: [(Int, Value)] = []
        var offset = range.lowerBound
        while offset < range.upperBound {
            // A key and a length are at most 10 bytes each.
            guard let header = read(offset, min(20, range.upperBound - offset)) else { return nil }
            var i = 0
            // Field numbers run from 1 to 2^29 - 1. Zeros, as in a misread media field, aren't a message.
            guard let key = Self.varint(header, at: &i), (1..<1 << 29).contains(key >> 3) else { return nil }
            let number = Int(key >> 3)
            switch key & 7 {
            case 0:
                guard let value = Self.varint(header, at: &i) else { return nil }
                fields.append((number, .varint(value)))
                offset += i
            case 1, 5:
                offset += i + (key & 7 == 1 ? 8 : 4)
            case 2:
                guard let length = Self.varint(header, at: &i), length <= UInt64(range.upperBound - offset - i) else { return nil }
                let start = offset + i
                fields.append((number, .bytes(start..<start + Int(length))))
                offset = start + Int(length)
            default:
                return nil
            }
        }
        guard offset == range.upperBound else { return nil }
        self.read = read
        self.fields = fields
    }

    func varint(_ number: Int) -> UInt64? {
        for field in fields where field.number == number { if case let .varint(v) = field.value { return v } }
        return nil
    }

    /// A length-delimited field, refused past `limit` bytes so a corrupt length can't load a request.
    func bytes(_ number: Int, limit: Int = 1 << 16) -> [UInt8]? {
        for field in fields where field.number == number {
            guard case let .bytes(range) = field.value else { continue }
            return range.count <= limit ? read(range.lowerBound, range.count) : nil
        }
        return nil
    }

    func string(_ number: Int) -> String? {
        bytes(number).map { String(decoding: $0, as: UTF8.self) }
    }

    /// A nested message, read through the same source.
    func message(_ number: Int) -> Proto? {
        for field in fields where field.number == number {
            if case let .bytes(range) = field.value { return Proto(range: range, read: read) }
        }
        return nil
    }

    /// The first varint in `bytes`, as in a packed repeated field.
    static func varint(_ bytes: [UInt8]) -> UInt64? {
        var i = 0
        return varint(bytes, at: &i)
    }

    private static func varint(_ bytes: [UInt8], at i: inout Int) -> UInt64? {
        var value: UInt64 = 0
        for shift in stride(from: 0, to: 70, by: 7) {
            guard i < bytes.count else { return nil }
            let byte = bytes[i]
            i += 1
            // The tenth byte holds the 64th bit alone; more would be dropped, not decoded.
            if shift == 63, byte > 1 { return nil }
            value |= UInt64(byte & 0x7F) << UInt64(shift)
            if byte < 0x80 { return value }
        }
        return nil
    }
}
