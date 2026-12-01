import Foundation

extension UsageStore {
    private struct LegacyProject: Hashable, Sendable {
        let provider: ProviderID
        let model: String
        let project: String
    }

    private struct ProjectSlot: Hashable, Sendable {
        let day: String
        let provider: ProviderID
        let model: String
        let project: String

        var bindings: [SQLiteDB.Value] {
            [.text(day), .text(provider.rawValue), .text(model), .text(project)]
        }

        var legacyProject: LegacyProject {
            LegacyProject(provider: provider, model: model, project: project)
        }

        static let filter = "WHERE day = ? AND provider = ? AND model = ? AND project = ?"

        init(day: String, provider: ProviderID, model: String, project: String) {
            self.day = day
            self.provider = provider
            self.model = model
            self.project = project
        }

        init?(_ row: [SQLiteDB.Value]) {
            guard let day = row[0].text, let provider = row[1].text.flatMap(ProviderID.init(rawValue:)),
                  let model = row[2].text, let project = row[3].text
            else { return nil }
            self.init(day: day, provider: provider, model: model, project: project)
        }

        func at(_ project: String) -> Self {
            Self(day: day, provider: provider, model: model, project: project)
        }
    }

    private struct ProjectCandidate: Hashable, Sendable {
        let slot: ProjectSlot
        let target: String
        let possibleLegacy: LegacyProject?
    }

    private struct LogIdentity: Hashable {
        let source: LogSource
        let inode: Int64
        let name: String
    }

    private struct CountedLogPrefix {
        let path: String
        let stamp: FileStamp
        let offset: Int64
    }

    /// Repairs old Project names from the logs that still exist. A kept Claude message can move
    /// on its own. Otherwise the logs must identify one destination for the whole daily row.
    public func repairWorktreeProjects(progress: (@Sendable (IngestProgress) -> Void)? = nil) throws {
        try repairWorktreeProjects(
            roots: LogSource.allCases.flatMap { source in source.roots.map { ($0, source) } },
            progress: progress)
    }

    func repairWorktreeProjects(roots: [(URL, LogSource)], progress: (@Sendable (IngestProgress) -> Void)? = nil) throws {
        guard try !hasRepairedWorktreeProjects() else { return }
        var prefixes: [LogIdentity: [CountedLogPrefix]] = [:]
        let decoder = JSONDecoder()
        for row in try db.run("SELECT path, provider, inode, size, mtime, offset, state FROM file_cursor") {
            guard let path = row[0].text, let source = row[1].text.flatMap(LogSource.init(rawValue:)) else { continue }
            if source == .codex, let state = row[6].text,
               let parser = try? decoder.decode(CodexLogParser.self, from: Data(state.utf8)), parser.hasReplayWatermark {
                // Ingest may have skipped previously counted tokens when processing a rewrite.
                continue
            }
            let stamp = FileStamp(inode: row[2].int, size: row[3].int, mtime: row[4].int)
            let offset = row[5].int
            // A login folder can disappear from root discovery while its logs still exist.
            if offset > 0, try !Self.canStatCountedPath(path), source == .codex,
               let archive = Self.archivedCodexPath(for: path) {
                _ = try Self.canStatCountedPath(archive)
            }
            let key = LogIdentity(source: source, inode: stamp.inode, name: (path as NSString).lastPathComponent)
            prefixes[key, default: []].append(CountedLogPrefix(path: path, stamp: stamp, offset: offset))
        }
        var files: [(path: String, source: LogSource, offset: Int64)] = []
        var usedCursors: Set<String> = []
        for (root, source) in roots {
            try Self.walkJSONL(root.path, onFailure: { path, error in
                guard error != ENOENT else { return }
                let below = path.hasSuffix("/") ? path : path + "/"
                func blocked(_ candidate: String) -> Bool { candidate == path || candidate.hasPrefix(below) }
                for (identity, candidates) in prefixes where identity.source == source {
                    for prefix in candidates where prefix.offset > 0 {
                        if blocked(prefix.path) || (source == .codex
                            && Self.archivedCodexPath(for: prefix.path).map(blocked) == true
                            && Self.stamp(prefix.path) == nil) {
                            throw NSError(domain: NSPOSIXErrorDomain, code: Int(error))
                        }
                    }
                }
            }) { path, stamp in
                let key = LogIdentity(source: source, inode: stamp.inode, name: (path as NSString).lastPathComponent)
                guard let candidates = prefixes[key] else { return }
                // As with incremental ingest, only an unchanged or grown file can supply a counted prefix.
                let matches = candidates.filter {
                    $0.offset > 0 && $0.offset <= stamp.size && (stamp == $0.stamp || stamp.size > $0.stamp.size)
                }
                let prefix: CountedLogPrefix
                if let exact = matches.first(where: { $0.path == path }) {
                    prefix = exact
                } else {
                    // A rollout can move to its archive. Other paths with the same inode
                    // and filename may be unread hard links.
                    guard source == .codex else { return }
                    let archived = matches.filter {
                        Self.archivedCodexPath(for: $0.path) == path && Self.stamp($0.path) == nil
                    }
                    guard archived.count == 1, let match = archived.first else { return }
                    prefix = match
                }
                guard usedCursors.insert(prefix.path).inserted else { return }
                files.append((path, source, prefix.offset))
            }
        }

        var pathProjects: [String: (old: String, new: String, possibleLegacyName: String?)?] = [:]
        var destinations: [ProjectSlot: Set<String>] = [:]
        var replayed: [ProjectSlot: TokenCounts] = [:]
        var possibleLiveReplay: [ProjectCandidate: TokenCounts] = [:]
        var liveReplay: [ProjectSlot: TokenCounts] = [:]
        var messages: [String: [ProjectCandidate: TokenCounts]] = [:]

        func record(_ usage: UsageRecord, source: LogSource, messageID: String? = nil) {
            guard let cwd = usage.cwd else { return }
            if pathProjects[cwd] == nil {
                let new = projects.project(for: cwd)
                if new.hasPrefix("/") {
                    let name = ((cwd as NSString).standardizingPath as NSString).lastPathComponent
                    pathProjects[cwd] = (new, new, name)
                } else if let old = projects.legacyName(for: cwd) {
                    pathProjects[cwd] = (old, new, nil)
                } else {
                    pathProjects[cwd] = .some(nil)
                }
            }
            guard let (old, new, possibleLegacyName) = pathProjects[cwd] ?? nil else { return }

            let day = DayKey.string(for: usage.timestamp)
            let model = ModelName.normalize(usage.model)
            let provider = source == .codex ? .codex : ClaudeLogParser.provider(forModel: model)
            let slot = ProjectSlot(day: day, provider: provider, model: model, project: old)
            let candidate = ProjectCandidate(slot: slot, target: new, possibleLegacy: possibleLegacyName.map { slot.at($0).legacyProject })
            if let messageID {
                let earlier = messages[messageID]?[candidate] ?? TokenCounts()
                messages[messageID, default: [:]][candidate] = earlier.mergingCopy(usage.tokens)
            } else if old.hasPrefix("/") {
                possibleLiveReplay[candidate, default: TokenCounts()] += usage.tokens
            } else {
                Self.track(slot, targets: [new], in: &destinations)
                replayed[slot, default: TokenCounts()] += usage.tokens
            }
        }

        for (index, file) in files.enumerated() {
            var codex = CodexLogParser()
            do {
                _ = try JSONLReader.forEachLine(url: URL(fileURLWithPath: file.path), from: 0, until: file.offset) { line in
                    switch file.source {
                    case .claude:
                        if let entry = ClaudeLogParser.parse(line: line) {
                            record(entry.record, source: .claude, messageID: entry.messageID)
                        }
                    case .codex:
                        if let usage = codex.consume(line: line) { record(usage, source: .codex) }
                    }
                }
            } catch let error as NSError where error.domain == NSPOSIXErrorDomain && error.code == Int(ENOENT) {
                // Logs can disappear while the repair runs.
            }
            if (index + 1).isMultiple(of: 200) || index + 1 == files.count {
                progress?(IngestProgress(filesDone: index + 1, filesTotal: files.count))
            }
        }

        try db.transaction {
            // The CLI and the history-import child can both finish a scan.
            guard try !hasRepairedWorktreeProjects() else { return }
            let inconsistent = try inconsistentClaudeSlots()
            var changedSlots: Set<ProjectSlot> = []
            var movedIn: [ProjectSlot: TokenCounts] = [:]
            var retainedAtDestination: [ProjectSlot: TokenCounts] = [:]
            var messageMoves: [(id: String, slot: ProjectSlot, target: String, tokens: TokenCounts)] = []
            for (id, candidates) in messages {
                guard let row = try db.run("""
                    SELECT day, provider, model, project, input, output, cache_write, cache_read
                    FROM claude_message WHERE id = ?
                    """, [.text(id)]).first else {
                    for (candidate, tokens) in candidates {
                        if candidate.slot.project.hasPrefix("/") {
                            if candidates.count == 1 { possibleLiveReplay[candidate, default: TokenCounts()] += tokens }
                        } else {
                            Self.track(candidate.slot, targets: [candidate.target], in: &destinations)
                            if candidates.count == 1 { replayed[candidate.slot, default: TokenCounts()] += tokens }
                        }
                    }
                    continue
                }
                // Kept messages carry their original day even after the time zone changes.
                guard let slot = ProjectSlot(row), !slot.project.isEmpty else { continue }
                let tokens = TokenCounts(input: row[4].int, output: row[5].int, cacheWrite: row[6].int, cacheRead: row[7].int)
                if slot.project.hasPrefix("/") {
                    if candidates.keys.contains(where: { $0.slot.project == slot.project }) {
                        liveReplay[slot, default: TokenCounts()] += tokens
                    }
                    continue
                }
                var targets = Set(candidates.keys.filter { $0.slot.project == slot.project }.map(\.target))
                if !targets.isEmpty {
                    // A kept ID can also have a copy from a checkout that has since been restored.
                    // That live Project is competing evidence for the ID's original attribution.
                    targets.formUnion(candidates.keys.filter { $0.slot.project.hasPrefix("/") }.map(\.target))
                }
                if candidates.keys.contains(where: { $0.target == slot.project }) { targets.insert(slot.project) }
                Self.track(slot, targets: targets, in: &destinations)
                if targets.count == 1, let target = targets.first, target != slot.project, !inconsistent.contains(slot) {
                    messageMoves.append((id, slot, target, tokens))
                } else if targets.contains(slot.project), !inconsistent.contains(slot) {
                    retainedAtDestination[slot, default: TokenCounts()] += tokens
                }
            }
            if !messageMoves.isEmpty {
                // A stats-created snapshot can balance against an unrelated legacy row.
                // A live repo's unexplained usage could already include that whole message.
                let (_, _, unexplainedLive) = try dailyRepairEvidence(
                    liveReplay: liveReplay, possibleLiveReplay: possibleLiveReplay,
                    movedIn: [:], retainedAtDestination: retainedAtDestination)
                for (id, slot, target, tokens) in messageMoves where !unexplainedLive.contains(slot.at(target)) {
                    try moveClaudeMessage(id, from: slot, to: target, tokens: tokens)
                    movedIn[slot.at(target), default: TokenCounts()] += tokens
                    changedSlots.insert(slot)
                }
            }
            let kept = Set(try db.run("""
                SELECT DISTINCT day, provider, model, project FROM claude_message
                WHERE project <> '' AND project NOT LIKE '/%'
                """).compactMap(ProjectSlot.init))
            let (stored, occupied, _) = try dailyRepairEvidence(
                liveReplay: liveReplay, possibleLiveReplay: possibleLiveReplay,
                movedIn: movedIn, retainedAtDestination: retainedAtDestination)
            let byDay = replayed.reduce(into: [LegacyProject: [String: TokenCounts]]()) { totals, entry in
                if !entry.value.isZero { totals[entry.key.legacyProject, default: [:]][entry.key.day] = entry.value }
            }
            // Matching one day's tokens can hide a timezone shift when neighboring days
            // have the same counts, so verify all days under the legacy name together.
            let matching = Set(byDay.compactMap { key, days in stored[key] == days ? key : nil })
            for (slot, projects) in destinations where projects.count == 1 && !kept.contains(slot) {
                guard let target = projects.first, target != slot.project, replayed[slot]?.isZero == false,
                      matching.contains(slot.legacyProject), !occupied.contains(slot.at(target))
                else { continue }
                try moveProject(slot, to: target)
            }
            for slot in changedSlots {
                for table in ["daily_usage", "daily_long_context"] {
                    try db.run("""
                    DELETE FROM \(table) \(ProjectSlot.filter)
                    AND input = 0 AND output = 0 AND cache_write = 0 AND cache_read = 0
                    """, slot.bindings)
                }
            }
            try db.run("INSERT OR REPLACE INTO meta (key, value) VALUES ('worktree_projects', 'done')")
        }
    }

    public func hasRepairedWorktreeProjects() throws -> Bool {
        try db.run("SELECT value FROM meta WHERE key = 'worktree_projects'").first?.first?.text == "done"
    }

    private static func canStatCountedPath(_ path: String) throws -> Bool {
        var metadata = stat()
        if stat(path, &metadata) == 0 { return true }
        let error = errno
        if error == ENOENT || error == ENOTDIR { return false }
        throw NSError(domain: NSPOSIXErrorDomain, code: Int(error))
    }

    private static func track(_ slot: ProjectSlot, targets: Set<String>, in destinations: inout [ProjectSlot: Set<String>]) {
        destinations[slot, default: []].formUnion(targets)
        // A destination can already hold usage. Keep its row in place if another worktree
        // also used its name as an old Project.
        for target in targets where !target.isEmpty {
            destinations[slot.at(target), default: []].insert(target)
        }
    }

    private func dailyRepairEvidence(
        liveReplay: [ProjectSlot: TokenCounts], possibleLiveReplay: [ProjectCandidate: TokenCounts],
        movedIn: [ProjectSlot: TokenCounts], retainedAtDestination: [ProjectSlot: TokenCounts]
    ) throws -> (totals: [LegacyProject: [String: TokenCounts]], occupied: Set<ProjectSlot>, unexplainedLive: Set<ProjectSlot>) {
        var totals: [LegacyProject: [String: TokenCounts]] = [:]
        var occupied: Set<ProjectSlot> = []
        var liveTotals: [ProjectSlot: TokenCounts] = [:]
        for row in try db.run("""
            SELECT day, provider, model, project, input, output, cache_write, cache_read
            FROM daily_usage
            WHERE provider IN ('claude', 'codex')
                AND (input <> 0 OR output <> 0 OR cache_write <> 0 OR cache_read <> 0)
            """) {
            guard let slot = ProjectSlot(row) else { continue }
            var tokens = TokenCounts(input: row[4].int, output: row[5].int, cacheWrite: row[6].int, cacheRead: row[7].int)
            // A contribution already identified and moved by this repair cannot compete for the replay.
            tokens += -(movedIn[slot] ?? TokenCounts())
            guard tokens != TokenCounts() else { continue }
            if slot.project.hasPrefix("/") {
                liveTotals[slot] = tokens
                continue
            }
            // A distinct kept ID can explain an existing destination, but remains part of its daily total.
            if tokens != retainedAtDestination[slot] { occupied.insert(slot) }
            guard !slot.project.isEmpty else { continue }
            totals[slot.legacyProject, default: [:]][slot.day] = tokens
        }
        var explained = liveReplay
        for (candidate, tokens) in possibleLiveReplay {
            // A restored checkout's tokens may still be filed under its old folder name.
            if let legacy = candidate.possibleLegacy, totals[legacy] != nil { continue }
            explained[candidate.slot, default: TokenCounts()] += tokens
        }
        let unexplainedLive = Set(liveTotals.compactMap { slot, tokens in
            explained[slot] == tokens ? nil : slot.at(ProjectResolver.displayName(slot.project))
        })
        occupied.formUnion(unexplainedLive)
        return (totals, occupied, unexplainedLive)
    }

    private func inconsistentClaudeSlots() throws -> Set<ProjectSlot> {
        // A stats backfill can keep a snapshot whose tokens were never added to daily_usage.
        // Validate the whole group before moving anything so one snapshot cannot take another's tokens.
        Set(try db.run("""
        SELECT c.day, c.provider, c.model, c.project
        FROM claude_message c
        LEFT JOIN daily_usage d USING (day, provider, model, project)
        WHERE c.project <> '' AND c.project NOT LIKE '/%'
        GROUP BY c.day, c.provider, c.model, c.project
        HAVING sum(c.input) > coalesce(d.input, 0) OR sum(c.output) > coalesce(d.output, 0)
            OR sum(c.cache_write) > coalesce(d.cache_write, 0) OR sum(c.cache_read) > coalesce(d.cache_read, 0)
        """).compactMap(ProjectSlot.init))
    }

    private func moveClaudeMessage(_ id: String, from slot: ProjectSlot, to target: String, tokens: TokenCounts) throws {
        try addDaily(day: slot.day, provider: slot.provider, model: slot.model, project: slot.project, -tokens)
        try addDaily(day: slot.day, provider: slot.provider, model: slot.model, project: target, tokens)
        if let band = ContextBand.of(tokens),
           let long = try db.run("SELECT input, output, cache_write, cache_read FROM daily_long_context " + ProjectSlot.filter + " AND band = ?", slot.bindings + [.int(band)]).first,
           zip(long.map(\.int), [tokens.input, tokens.output, tokens.cacheWrite, tokens.cacheRead]).allSatisfy({ $0 >= $1 }) {
            try addLong(day: slot.day, provider: slot.provider, model: slot.model, project: slot.project, band: band, -tokens)
            try addLong(day: slot.day, provider: slot.provider, model: slot.model, project: target, band: band, tokens)
        }
        try db.run("UPDATE claude_message SET project = ? WHERE id = ?", [.text(target), .text(id)])
    }

    private func moveProject(_ slot: ProjectSlot, to target: String) throws {
        let merge = """
        input = input + excluded.input, output = output + excluded.output,
        cache_write = cache_write + excluded.cache_write, cache_read = cache_read + excluded.cache_read
        """
        for (table, band) in [("daily_usage", ""), ("daily_long_context", ", band")] {
            try db.run("""
            INSERT INTO \(table) (day, provider, model, project\(band), input, output, cache_write, cache_read)
            SELECT day, provider, model, ?\(band), input, output, cache_write, cache_read
            FROM \(table) \(ProjectSlot.filter)
            ON CONFLICT(day, provider, model, project\(band)) DO UPDATE SET \(merge)
            """, [.text(target)] + slot.bindings)
            try db.run("DELETE FROM \(table) " + ProjectSlot.filter, slot.bindings)
        }
    }
}
