import Foundation
@testable import TinybarCore
import Testing

// MARK: Codex log parsing

private func tokenCount(_ ts: String, total: (Int, Int, Int), last: (Int, Int, Int)) -> String {
    """
    {"timestamp":"\(ts)","type":"event_msg","payload":{"type":"token_count","info":{"total_token_usage":{"input_tokens":\(total.0),"cached_input_tokens":\(total.1),"output_tokens":\(total.2)},"last_token_usage":{"input_tokens":\(last.0),"cached_input_tokens":\(last.1),"cache_write_input_tokens":0,"output_tokens":\(last.2)}}}}
    """
}

private func parse(_ lines: [String]) -> [UsageRecord] {
    var parser = CodexLogParser()
    return lines.compactMap { parser.consume(line: Data($0.utf8)) }
}

@Test func countsLastTokenUsageAndSplitsCache() {
    let records = parse([
        #"{"timestamp":"2026-09-25T10:00:00.000Z","type":"session_meta","payload":{"id":"a","timestamp":"2026-09-25T10:00:00.000Z","cwd":"/tmp/x"}}"#,
        #"{"timestamp":"2026-09-25T10:00:01.000Z","type":"turn_context","payload":{"cwd":"/tmp/x","model":"gpt-6-sol"}}"#,
        tokenCount("2026-09-25T10:00:05.000Z", total: (100, 60, 10), last: (100, 60, 10)),
    ])
    #expect(records.count == 1)
    #expect(records[0].model == "gpt-6-sol")
    #expect(records[0].cwd == "/tmp/x")
    #expect(records[0].tokens == TokenCounts(input: 40, output: 10, cacheWrite: 0, cacheRead: 60))
}

@Test func skipsRepeatedTotals() {
    let records = parse([
        tokenCount("2026-09-25T10:00:05.000Z", total: (100, 0, 10), last: (100, 0, 10)),
        tokenCount("2026-09-25T10:00:06.000Z", total: (100, 0, 10), last: (100, 0, 10)),
        tokenCount("2026-09-25T10:00:07.000Z", total: (250, 0, 20), last: (150, 0, 10)),
    ])
    #expect(records.map(\.tokens.input) == [100, 150])
}

@Test func skipsForkReplayedHistory() {
    let records = parse([
        #"{"timestamp":"2026-09-25T10:00:00.100Z","type":"session_meta","payload":{"id":"child","forked_from_id":"parent","timestamp":"2026-09-25T10:00:00.000Z"}}"#,
        // Replayed parent lines, stamped at the fork instant.
        tokenCount("2026-09-25T10:00:00.100Z", total: (1000, 0, 100), last: (1000, 0, 100)),
        tokenCount("2026-09-25T10:00:00.100Z", total: (3000, 0, 300), last: (2000, 0, 200)),
        // The fork's own first response.
        tokenCount("2026-09-25T10:00:09.000Z", total: (3500, 0, 330), last: (500, 0, 30)),
    ])
    #expect(records.count == 1)
    #expect(records[0].tokens.input == 500)
}

@Test func resumesFromEncodedState() throws {
    var parser = CodexLogParser()
    _ = parser.consume(line: Data(#"{"timestamp":"2026-09-25T10:00:01.000Z","type":"turn_context","payload":{"cwd":"/tmp/y","model":"gpt-6-astra"}}"#.utf8))
    _ = parser.consume(line: Data(tokenCount("2026-09-25T10:00:05.000Z", total: (100, 0, 10), last: (100, 0, 10)).utf8))
    var resumed = try JSONDecoder().decode(CodexLogParser.self, from: JSONEncoder().encode(parser))
    // Same total again after resume must still be treated as a repeat.
    #expect(resumed.consume(line: Data(tokenCount("2026-09-25T10:00:06.000Z", total: (100, 0, 10), last: (100, 0, 10)).utf8)) == nil)
    let next = resumed.consume(line: Data(tokenCount("2026-09-25T10:00:07.000Z", total: (150, 0, 12), last: (50, 0, 2)).utf8))
    #expect(next?.model == "gpt-6-astra")
}

@Test func stringFieldUnescapes() {
    let data = Data(#"{"cwd":"/Users/a \"b\"/c","model":"x"}"#.utf8)
    #expect(CodexLogParser.stringField("cwd", in: data) == #"/Users/a "b"/c"#)
}

// MARK: Incremental ingestion

@Test func ingestsOnlyAppendedBytes() async throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let sessions = dir.appendingPathComponent("sessions")
    try FileManager.default.createDirectory(at: sessions, withIntermediateDirectories: true)
    let file = sessions.appendingPathComponent("rollout-a.jsonl")
    let ctx = #"{"timestamp":"2026-09-25T10:00:01.000Z","type":"turn_context","payload":{"cwd":"/nonexistent/proj","model":"gpt-6-sol"}}"#
    try (ctx + "\n" + tokenCount("2026-09-25T10:00:05.000Z", total: (100, 0, 10), last: (100, 0, 10)) + "\n")
        .write(to: file, atomically: true, encoding: .utf8)

    let store = try UsageStore(path: dir.appendingPathComponent("db.sqlite"))
    var r = try await store.ingestCodex(roots: [sessions])
    #expect(r.recordsAdded == 1)

    // Unchanged file: skipped entirely.
    r = try await store.ingestCodex(roots: [sessions])
    #expect(r.filesScanned == 0)

    // Append a new line plus a partial one; only the complete line counts.
    let handle = try FileHandle(forWritingTo: file)
    try handle.seekToEnd()
    try handle.write(contentsOf: Data((tokenCount("2026-09-25T10:00:09.000Z", total: (180, 0, 15), last: (80, 0, 5)) + "\n{\"partial").utf8))
    try handle.close()
    r = try await store.ingestCodex(roots: [sessions])
    #expect(r.recordsAdded == 1)

    let rows = try await store.daily(since: "2026-01-01")
    #expect(rows.count == 1)
    #expect(rows[0].tokens.input == 180)
    #expect(rows[0].tokens.output == 15)
    #expect(rows[0].project == "proj")  // deleted path → last component
}

// MARK: Projects

@Test func worktreeResolvesToMainRepo() throws {
    let fm = FileManager.default
    let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString).resolvingSymlinksInPath()
    let repo = root.appendingPathComponent("repo")
    try fm.createDirectory(at: repo.appendingPathComponent(".git/worktrees/wt"), withIntermediateDirectories: true)
    try fm.createDirectory(at: repo.appendingPathComponent("src"), withIntermediateDirectories: true)
    let wt = root.appendingPathComponent("wt")
    try fm.createDirectory(at: wt.appendingPathComponent("sub"), withIntermediateDirectories: true)
    try "gitdir: \(repo.path)/.git/worktrees/wt\n".write(to: wt.appendingPathComponent(".git"), atomically: true, encoding: .utf8)

    let resolver = ProjectResolver()
    #expect(resolver.project(for: repo.appendingPathComponent("src").path) == repo.path)
    #expect(resolver.project(for: wt.appendingPathComponent("sub").path) == repo.path)
    #expect(resolver.project(for: root.path) == ProjectResolver.noProject)
    #expect(resolver.project(for: nil) == ProjectResolver.noProject)
}

// MARK: Limit Alerts

private func snapshot(_ percent: Double, resets: Date) -> ProviderSnapshot {
    ProviderSnapshot(provider: .codex, plan: nil, windows: [
        LimitWindow(id: "weekly", title: "Weekly", usedPercent: percent, resetsAt: resets, durationSeconds: 7 * 86400),
        LimitWindow(id: "spark-weekly", title: "Spark Weekly", usedPercent: percent, resetsAt: resets, durationSeconds: 7 * 86400, isModelSpecific: true),
    ])
}

@Test func alertsOncePerThresholdPerCycle() {
    var planner = LimitAlertPlanner()
    let reset = Date(timeIntervalSince1970: 2_000_000_000)
    #expect(planner.evaluate(snapshot(50, resets: reset)).isEmpty)
    #expect(planner.evaluate(snapshot(91, resets: reset)).count == 1)
    #expect(planner.evaluate(snapshot(92, resets: reset)).isEmpty)
    #expect(planner.evaluate(snapshot(97, resets: reset)) == [.threshold(provider: .codex, window: "Weekly", percent: 95, resetsAt: reset)])
    // New cycle: reset announced because 90% was crossed.
    let next = reset.addingTimeInterval(7 * 86400)
    #expect(planner.evaluate(snapshot(1, resets: next)) == [.reset(provider: .codex, window: "Weekly")])
}

@Test func noResetAlertBelowNinety() {
    var planner = LimitAlertPlanner()
    let reset = Date(timeIntervalSince1970: 2_000_000_000)
    _ = planner.evaluate(snapshot(60, resets: reset))
    #expect(planner.evaluate(snapshot(0, resets: reset.addingTimeInterval(7 * 86400))).isEmpty)
}

@Test func jumpStraightPastBothThresholdsSendsOne() {
    var planner = LimitAlertPlanner()
    let alerts = planner.evaluate(snapshot(99, resets: Date(timeIntervalSince1970: 2_000_000_000)))
    #expect(alerts.count == 1)
}

// MARK: Pricing

@Test func pricesCachedAndUnknownModels() throws {
    let json = Data(#"{"openai":{"models":{"gpt-6-sol":{"cost":{"input":2,"output":10,"cache_read":0.2}}}}}"#.utf8)
    let table = try PriceTable.parse(json, fetchedAt: nil)
    let cost = table.cost(provider: .codex, model: "gpt-6-sol", tokens: TokenCounts(input: 1_000_000, output: 1_000_000, cacheRead: 1_000_000))
    #expect(abs((cost ?? 0) - 12.2) < 1e-9)
    #expect(table.cost(provider: .codex, model: "codex-auto-review", tokens: TokenCounts(input: 1)) == nil)
}

@Test func summaryMarksUnpriced() throws {
    let table = try PriceTable.parse(Data(#"{"openai":{"models":{"gpt-6-sol":{"cost":{"input":1,"output":1}}}}}"#.utf8), fetchedAt: nil)
    let today = DayKey.string(for: Date())
    let rows = [
        DailyUsage(day: today, provider: .codex, model: "gpt-6-sol", project: "/a/repo", tokens: TokenCounts(input: 1_000_000)),
        DailyUsage(day: today, provider: .codex, model: "mystery", project: "repo", tokens: TokenCounts(input: 5)),
    ]
    let s = UsageSummary.build(rows: rows, range: .today, prices: table)
    #expect(s.hasUnpriced)
    #expect(s.cost == 1)
    #expect(s.projects.count == 1)  // "/a/repo" and deleted "repo" merge by name
}

// MARK: Codex API mapping

@Test func mapsUsageResponse() throws {
    let json = Data(#"""
    {"plan_type":"pro","rate_limit":{"primary_window":{"used_percent":12,"reset_at":1790000000,"limit_window_seconds":18000},
     "secondary_window":{"used_percent":40,"reset_at":1790500000,"limit_window_seconds":604800}},
     "credits":{"has_credits":true,"unlimited":false,"balance":"12.5"},
     "additional_rate_limits":[{"limit_name":"GPT-5.3-Codex-Spark","rate_limit":{"primary_window":{"used_percent":5,"reset_at":1790000000,"limit_window_seconds":18000}}}, {"bogus":true}]}
    """#.utf8)
    let usage = try JSONDecoder().decode(CodexUsageAPI.UsageResponse.self, from: json)
    let s = CodexUsageAPI.snapshot(from: usage, bankedResets: nil)
    #expect(s.plan == "Pro")
    #expect(s.windows.map(\.id) == ["session", "weekly", "gpt-5-3-codex-spark-session"])
    #expect(s.windows[2].isModelSpecific)
    #expect(s.credits?.balance == 12.5)
}

// MARK: Run-out forecast

private func fiveHour(used: Double, elapsedHours: Double, asOf: Date) -> LimitWindow {
    LimitWindow(
        id: "session", title: "5-hour", usedPercent: used,
        resetsAt: asOf.addingTimeInterval((5 - elapsedHours) * 3600), durationSeconds: 5 * 3600)
}

@Test func runOutFollowsTheWindowsAveragePace() {
    let now = Date(timeIntervalSince1970: 2_000_000_000)
    // 50% in 2h: 25% an hour, so the other 50% lasts 2h, an hour before the reset.
    let fast = fiveHour(used: 50, elapsedHours: 2, asOf: now)
    #expect(fast.runOutTime(asOf: now) == now.addingTimeInterval(2 * 3600))
    #expect(fast.runsOutBeforeReset(now.addingTimeInterval(2 * 3600)))
    // 30% in 2h: 70% left needs 4h 40m, after the reset in 3h. Still forecast, so it's known to last.
    let slow = fiveHour(used: 30, elapsedHours: 2, asOf: now)
    let slowRunOut = now.addingTimeInterval(70.0 / 15 * 3600)
    #expect(slow.runOutTime(asOf: now) == slowRunOut)
    #expect(!slow.runsOutBeforeReset(slowRunOut))
}

// MARK: Auto

private func autoPool(
    _ id: ProviderID, weekly: Double, session: Double = 0, weekResetDays: Double = 5, stale: Bool = false, now: Date
) -> AutoLimit.Pool {
    let windows = [
        LimitWindow(id: "session", title: "5-hour", usedPercent: session,
                    resetsAt: now.addingTimeInterval(3 * 3600), durationSeconds: 5 * 3600),
        LimitWindow(id: "weekly", title: "Weekly", usedPercent: weekly,
                    resetsAt: now.addingTimeInterval(weekResetDays * 86400), durationSeconds: 7 * 86400),
    ]
    return AutoLimit.Pool(
        provider: id, snapshot: ProviderSnapshot(provider: id, plan: nil, windows: windows, fetchedAt: now),
        isStale: stale)
}

@Test func autoSkipsAUsedUpProviderWhileAnotherCanStillBeUsed() {
    let now = Date(timeIntervalSince1970: 2_000_000_000)
    // Claude's week is gone for 5 days: the menu bar follows Codex, the one still in use.
    let pick = AutoLimit.pick([autoPool(.claude, weekly: 100, now: now), autoPool(.codex, weekly: 79, now: now)])
    #expect(pick?.provider == .codex)
    #expect(pick?.window.id == "weekly")
    // A spent 5 hours blocks the Provider just the same, until it resets.
    let session = AutoLimit.pick([autoPool(.claude, weekly: 10, session: 100, now: now), autoPool(.codex, weekly: 79, now: now)])
    #expect(session?.provider == .codex)
}

@Test func autoFallsBackToTheFirstResetWhenEverythingIsUsedUp() {
    let now = Date(timeIntervalSince1970: 2_000_000_000)
    // Both used up: the one coming back first, Claude's 5 hours in 3h.
    let pick = AutoLimit.pick([autoPool(.claude, weekly: 0, session: 100, now: now), autoPool(.codex, weekly: 100, now: now)])
    #expect(pick?.provider == .claude)
    #expect(pick?.window.id == "session")
    // Claude's 5 hours come back in 3h but its week in 5 days; Codex's week tomorrow.
    let blocked = AutoLimit.pick([
        autoPool(.claude, weekly: 100, session: 100, now: now),
        autoPool(.codex, weekly: 100, weekResetDays: 1, now: now),
    ])
    #expect(blocked?.provider == .codex)
    #expect(blocked?.window.id == "weekly")
    // A used-up Pool's other window running out doesn't matter: it's blocked either way.
    let forecast = AutoLimit.pick([
        autoPool(.claude, weekly: 100, session: 79, now: now),
        autoPool(.codex, weekly: 30, session: 100, now: now),
    ])
    #expect(forecast?.provider == .codex)
    #expect(forecast?.window.id == "session")
    // A used-up window with no known Reset never comes back: within its Pool it's the last to
    // reset, and any Pool with a known Reset comes back before it.
    let claude = autoPool(.claude, weekly: 0, session: 100, now: now)
    var undated = claude.snapshot
    undated.windows.append(LimitWindow(id: "monthly", title: "Monthly", usedPercent: 100, resetsAt: nil, durationSeconds: nil))
    #expect(undated.lastUsedUpWindow?.id == "monthly")
    let never = AutoLimit.pick([
        AutoLimit.Pool(provider: .claude, snapshot: undated, isStale: false),
        autoPool(.codex, weekly: 100, weekResetDays: 1, now: now),
    ])
    #expect(never?.provider == .codex)
    #expect(never?.window.id == "weekly")
}

@Test func autoStillShowsTheLeastLeftAmongUsableProviders() {
    let now = Date(timeIntervalSince1970: 2_000_000_000)
    let pick = AutoLimit.pick([autoPool(.claude, weekly: 40, now: now), autoPool(.codex, weekly: 79, now: now)])
    #expect(pick?.provider == .codex)
    // Stale Pools count only when nothing else is known, used up or not.
    let stale = AutoLimit.pick([autoPool(.claude, weekly: 100, now: now), autoPool(.codex, weekly: 10, stale: true, now: now)])
    #expect(stale?.provider == .claude)
    #expect(AutoLimit.pick([autoPool(.codex, weekly: 10, stale: true, now: now)])?.provider == .codex)
}

@Test func reserveIsTheShareOfTheWindowPassedMinusTheShareUsed() throws {
    let now = Date(timeIntervalSince1970: 2_000_000_000)
    // 30% used with 40% of the window gone.
    let slow = try #require(fiveHour(used: 30, elapsedHours: 2, asOf: now).reservePercent(asOf: now))
    #expect(abs(slow - 10) < 0.001)
    // Runs out before the reset, or can't be forecast: nothing in reserve.
    #expect(fiveHour(used: 50, elapsedHours: 2, asOf: now).reservePercent(asOf: now) == nil)
    #expect(fiveHour(used: 0, elapsedHours: 2, asOf: now).reservePercent(asOf: now) == nil)
    #expect(fiveHour(used: 1, elapsedHours: 10.0 / 60, asOf: now).reservePercent(asOf: now) == nil)
    // Only a reserve that rounds to at least 1% is worth naming.
    #expect(Format.reserve(33.07) == "33% in reserve")
    #expect(Format.reserve(0.5) == "1% in reserve")
    #expect(Format.reserve(0.4) == nil)
}

/// #42: the Reserve shows as time to spare, and the bar marks where an even pace would be.
@Test func paceShowsAsTimeToSpareAndAnEvenPaceMark() throws {
    let now = Date(timeIntervalSince1970: 2_000_000_000)
    // 30% used with 40% of a 5-hour window gone: 10% of 5 hours to spare.
    let slow = fiveHour(used: 30, elapsedHours: 2, asOf: now)
    #expect(abs(try #require(slow.evenPacePercent(asOf: now)) - 40) < 0.001)
    #expect(abs(try #require(slow.reserveSeconds(asOf: now)) - 1800) < 0.001)
    #expect(Format.spare(1800) == "30m to spare")
    #expect(Format.spare(2 * 86400 + 9 * 3600 + 120) == "2d 9h to spare")
    // Over pace: the mark stays, nothing to spare.
    let fast = fiveHour(used: 50, elapsedHours: 2, asOf: now)
    #expect(fast.evenPacePercent(asOf: now) != nil)
    #expect(fast.reserveSeconds(asOf: now) == nil)
    // No forecast, no mark: untouched, or too early in the window.
    #expect(fiveHour(used: 0, elapsedHours: 2, asOf: now).evenPacePercent(asOf: now) == nil)
    #expect(fiveHour(used: 1, elapsedHours: 10.0 / 60, asOf: now).evenPacePercent(asOf: now) == nil)
}

@Test func noRunOutWhenItCantBeForecast() {
    let now = Date(timeIntervalSince1970: 2_000_000_000)
    // Too early: 10 minutes is under 5% of the window, however fast it went.
    #expect(fiveHour(used: 20, elapsedHours: 10.0 / 60, asOf: now).runOutTime(asOf: now) == nil)
    // Untouched, used up, or a reset time that doesn't fit the window.
    #expect(fiveHour(used: 0, elapsedHours: 2, asOf: now).runOutTime(asOf: now) == nil)
    #expect(fiveHour(used: 100, elapsedHours: 2, asOf: now).runOutTime(asOf: now) == nil)
    #expect(fiveHour(used: 50, elapsedHours: 6, asOf: now).runOutTime(asOf: now) == nil)
    var noDuration = fiveHour(used: 90, elapsedHours: 2, asOf: now)
    noDuration.durationSeconds = nil
    #expect(noDuration.runOutTime(asOf: now) == nil)
}

@Test func firstRunOutPicksTheEarliestWindowThatBinds() {
    let now = Date(timeIntervalSince1970: 2_000_000_000)
    let weekly = LimitWindow(
        id: "weekly", title: "Weekly", usedPercent: 60,
        resetsAt: now.addingTimeInterval(4 * 86400), durationSeconds: 7 * 86400)  // runs out in 2d
    let session = fiveHour(used: 75, elapsedHours: 3, asOf: now)  // runs out in 1h, resets in 2h
    var opus = session
    opus.id = "opus"
    opus.usedPercent = 90  // runs out in 20m, but model-specific
    opus.isModelSpecific = true
    var ending = fiveHour(used: 90, elapsedHours: 4.75, asOf: now)  // runs out in 32m, but resets in 15m
    ending.id = "ending"
    let snapshot = ProviderSnapshot(
        provider: .claude, plan: nil, windows: [weekly, session, opus, ending], fetchedAt: now)
    #expect(snapshot.firstRunOut()?.window.id == "opus")
    #expect(snapshot.firstRunOut(includeModelSpecific: false)?.window.id == "session")
    #expect(snapshot.firstRunOut(includeModelSpecific: false)?.at == now.addingTimeInterval(3600))
}

@Test func headlineLeadsWithAUsedUpWindowBeforeAForecast() {
    let now = Date(timeIntervalSince1970: 2_000_000_000)
    // Codex in the bug report: the 5-hour window used up, the weekly one forecast to run out.
    let weekly = LimitWindow(
        id: "weekly", title: "Weekly", usedPercent: 60,
        resetsAt: now.addingTimeInterval(4 * 86400), durationSeconds: 7 * 86400)  // runs out in 2d
    let usedUp = fiveHour(used: 100, elapsedHours: 4, asOf: now)
    let blocked = ProviderSnapshot(provider: .codex, plan: nil, windows: [weekly, usedUp], fetchedAt: now)
    #expect(blocked.firstRunOut()?.window.id == "weekly")
    #expect(blocked.headline()?.window.id == "session")
    #expect(blocked.headline()?.runOut == nil)

    // Both used up: the one that resets last, when it's usable again.
    var weeklyUsedUp = weekly
    weeklyUsedUp.usedPercent = 100
    let both = ProviderSnapshot(provider: .codex, plan: nil, windows: [usedUp, weeklyUsedUp], fetchedAt: now)
    #expect(both.headline()?.window.id == "weekly")

    // A used-up model-specific window doesn't block the Provider.
    var opus = usedUp
    opus.id = "opus"
    opus.isModelSpecific = true
    let session = fiveHour(used: 20, elapsedHours: 4, asOf: now)  // lasts until reset
    let modelOnly = ProviderSnapshot(provider: .claude, plan: nil, windows: [weekly, session, opus], fetchedAt: now)
    #expect(modelOnly.headline()?.window.id == "weekly")
    #expect(modelOnly.headline()?.runOut == now.addingTimeInterval(2 * 86400))

    // Without a forecast (a Stale Provider), the least left, even when another runs out first:
    // 5 hours with 30% left lasts until its Reset, the week with 40% left runs out in 2d.
    let lasting = fiveHour(used: 70, elapsedHours: 4.9, asOf: now)
    let fresh = ProviderSnapshot(provider: .claude, plan: nil, windows: [weekly, lasting], fetchedAt: now)
    #expect(fresh.headline()?.window.id == "weekly")
    #expect(fresh.headline(forecast: false)?.window.id == "session")
    #expect(fresh.headline(forecast: false)?.runOut == nil)
    let healthy = ProviderSnapshot(
        provider: .claude, plan: nil, windows: [fiveHour(used: 30, elapsedHours: 4, asOf: now)], fetchedAt: now)
    #expect(healthy.headline()?.window.id == "session")
    #expect(healthy.headline()?.runOut == nil)
}

/// The Overview row and the menu bar's Auto, with only this Provider, pick the same window.
@Test func overviewRowMatchesAutoForOneProvider() {
    let now = Date(timeIntervalSince1970: 2_000_000_000)
    let weekly = LimitWindow(
        id: "weekly", title: "Weekly", usedPercent: 60,
        resetsAt: now.addingTimeInterval(4 * 86400), durationSeconds: 7 * 86400)
    var weeklyUsedUp = weekly
    weeklyUsedUp.usedPercent = 100
    let cases: [[LimitWindow]] = [
        [weekly, fiveHour(used: 100, elapsedHours: 3, asOf: now)],  // #69: 5-hour used up, weekly forecast
        [weeklyUsedUp, fiveHour(used: 100, elapsedHours: 3, asOf: now)],
        [weekly, fiveHour(used: 50, elapsedHours: 2, asOf: now)],
        [weekly, fiveHour(used: 70, elapsedHours: 4.9, asOf: now)],
        [fiveHour(used: 30, elapsedHours: 4, asOf: now)],
    ]
    for windows in cases {
        let snapshot = ProviderSnapshot(provider: .codex, plan: nil, windows: windows, fetchedAt: now)
        for stale in [false, true] {
            let auto = AutoLimit.pick([.init(provider: .codex, snapshot: snapshot, isStale: stale)])
            #expect(snapshot.headline(forecast: !stale)?.window.id == auto?.window.id)
        }
    }
}

@Test func parsesLogTimestampsWithoutAFormatter() throws {
    let formatter = ISO8601DateFormatter()
    formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    for raw in ["2026-10-15T07:52:26.877Z", "2024-02-29T23:59:59.001Z", "1999-12-31T00:00:00.5Z"] {
        #expect(parseUTCTimestamp(raw) == formatter.date(from: raw))
    }
    #expect(parseUTCTimestamp("2026-10-15T07:52:26Z") == ISO8601DateFormatter().date(from: "2026-10-15T07:52:26Z"))
    #expect(parseUTCTimestamp("2026-10-15T07:52:26+02:00") == nil)
    #expect(parseISODate("2026-10-15T07:52:26+02:00") != nil)
}

@Test func countsFileChangeLinesFromRawJSON() {
    let line = #"{"timestamp":"2026-10-15T07:52:26.877Z","type":"event_msg","payload":{"type":"item_completed","item":{"type":"FileChange","id":"x","changes":{"/a.txt":{"type":"add","content":"one\n\nthree \"q\"\n"},"/b.txt":{"type":"update","unified_diff":"--- a\n+++ b\n@@ -1,2 +1,2 @@\n-old\n+new\n+-- added comment\n keep"},"/c.txt":{"type":"delete","content":"x\ny"}},"status":"completed"}}}"#
    let (added, removed) = Data(line.utf8).withUnsafeBytes { CodexLogParser.fileChangeLines($0) }
    #expect(added == 3 + 2)
    #expect(removed == 1 + 2)
    var parser = CodexLogParser()
    var events: [StatEvent] = []
    _ = parser.consume(line: Data(line.utf8)) { events.append($0) }
    #expect(events.first?.values[StatKey.linesAdded] == 5)
    #expect(events.first?.values[StatKey.tool("Edit")] == 1)
}
