import Foundation

/// When a Limit Window runs out at its current pace (see CONTEXT.md: Run-out Time).
///
/// The pace is the window's own average: the share used so far, divided by the time since the
/// window opened (its reset minus its duration). The average includes the idle hours and nights
/// that will recur before the reset, so it needs no stored history, and one quiet or busy poll
/// barely moves it.
extension LimitWindow {
    /// Before this share of the window has passed, a forecast is mostly noise from 1% steps.
    public static let forecastMinimumElapsed = 0.05

    /// When the window reaches 0% left at its average pace so far, even if that comes after its
    /// Reset (then it lasts until the Reset). nil when it's untouched, already used up, or
    /// can't be forecast (no reset time or duration, or too early in the window). `asOf` is when
    /// `usedPercent` was read.
    public func runOutTime(asOf: Date) -> Date? {
        // A Pool's Accounts don't start or end their windows together, so it has no one pace.
        guard poolRefill == nil, let resetsAt, let duration = durationSeconds, duration > 0 else { return nil }
        let length = TimeInterval(duration)
        let untilReset = resetsAt.timeIntervalSince(asOf)
        guard untilReset > 0, untilReset <= length else { return nil }
        let elapsed = length - untilReset
        guard elapsed >= length * Self.forecastMinimumElapsed else { return nil }

        let used = min(max(usedPercent, 0), 100)
        guard used > 0, used < 100 else { return nil }
        return asOf.addingTimeInterval((100 - used) * elapsed / used)
    }

    /// Whether a Run-out Time comes before this window's Reset, so the limit actually binds.
    public func runsOutBeforeReset(_ runOut: Date) -> Bool {
        resetsAt.map { runOut < $0 } ?? false
    }

    /// Under this many points of Reserve, a window is on pace, so 1% steps don't flip it.
    public static let onPaceMargin = 3.0

    /// What an even pace would have used by now: the share of the window passed, 0...100. nil
    /// when the window can't be forecast.
    public func evenPacePercent(asOf: Date) -> Double? {
        guard runOutTime(asOf: asOf) != nil, let resetsAt, let duration = durationSeconds else { return nil }
        let length = TimeInterval(duration)
        return (length - resetsAt.timeIntervalSince(asOf)) / length * 100
    }

    /// How much less is used than an even pace would have used by now: the share of the window
    /// passed minus the share used. nil unless the window lasts until its Reset.
    public func reservePercent(asOf: Date) -> Double? {
        guard let runOut = runOutTime(asOf: asOf), !runsOutBeforeReset(runOut),
            let even = evenPacePercent(asOf: asOf) else { return nil }
        return even - usedPercent
    }

    /// The Reserve as time: how long the window could go unused and still be on an even pace.
    public func reserveSeconds(asOf: Date) -> TimeInterval? {
        guard let reserve = reservePercent(asOf: asOf), let duration = durationSeconds else { return nil }
        return reserve / 100 * TimeInterval(duration)
    }
}

extension ProviderSnapshot {
    /// The window that runs out first, among those that run out before their Reset.
    public func firstRunOut(includeModelSpecific: Bool = true) -> (window: LimitWindow, at: Date)? {
        windows
            .filter { includeModelSpecific || !$0.isModelSpecific }
            .compactMap { w in w.runOutTime(asOf: fetchedAt).map { (w, $0) } }
            .filter { $0.0.runsOutBeforeReset($0.1) }
            .min { $0.1 < $1.1 }
    }
}

/// What the menu bar shows when no window is pinned (see CONTEXT.md: Pinned Limit, SPEC §6).
public enum AutoLimit {
    /// One Provider as Auto sees it: its Pool's snapshot, and whether every Account of it is Stale.
    public struct Pool: Sendable {
        public var provider: ProviderID
        public var snapshot: ProviderSnapshot
        public var isStale: Bool

        public init(provider: ProviderID, snapshot: ProviderSnapshot, isStale: Bool) {
            self.provider = provider
            self.snapshot = snapshot
            self.isStale = isStale
        }
    }

    /// Of every Pool's windows that aren't model-specific, the one that runs out first before its
    /// Reset; if none does, the one with the least left (ties: the earlier Reset). Stale Pools only
    /// count when nothing else is known. A Pool with a window used up can't be used until that
    /// Reset, so it only counts when every other Pool is used up too: the menu bar follows what
    /// can still be used, not a 0% that stays put for days. With every Pool used up, it shows the
    /// one usable again first: the Pool whose last used-up window resets soonest, by that window.
    public static func pick(_ pools: [Pool]) -> (provider: ProviderID, window: LimitWindow)? {
        let known = pools.filter { $0.snapshot.windows.contains { !$0.isModelSpecific } }
        let fresh = known.filter { !$0.isStale }
        let current = fresh.isEmpty ? known : fresh
        let open = current.filter { !$0.snapshot.isUsedUp }
        guard !open.isEmpty else { return firstBack(current) }

        // A Stale Pool's pace is out of date, so it has no Run-out Time here.
        let runningOut = open.filter { !$0.isStale }.compactMap { pool in
            pool.snapshot.firstRunOut(includeModelSpecific: false)
                .map { (provider: pool.provider, window: $0.window, at: $0.at) }
        }
        if let first = runningOut.min(by: { $0.at < $1.at }) { return (first.provider, first.window) }

        let windows = open.flatMap { pool in
            pool.snapshot.windows.filter { !$0.isModelSpecific }.map { (provider: pool.provider, window: $0) }
        }
        return windows.min {
            ($0.window.remainingPercent, $0.window.resetsAt ?? .distantFuture)
                < ($1.window.remainingPercent, $1.window.resetsAt ?? .distantFuture)
        }
    }

    /// A used-up Pool comes back when the last of its used-up windows resets; a window with no
    /// known Reset never does.
    private static func firstBack(_ pools: [Pool]) -> (provider: ProviderID, window: LimitWindow)? {
        pools.compactMap { pool in
            pool.snapshot.lastUsedUpWindow.map { (provider: pool.provider, window: $0) }
        }.min { ($0.window.resetsAt ?? .distantFuture) < ($1.window.resetsAt ?? .distantFuture) }
    }
}

extension ProviderSnapshot {
    /// Whether a window that isn't model-specific has nothing left, which blocks the whole
    /// Provider (or, for a Pool, every Account of it) until its Reset.
    public var isUsedUp: Bool { !usedUpWindows.isEmpty }

    var usedUpWindows: [LimitWindow] {
        windows.filter { !$0.isModelSpecific && $0.remainingPercent <= 0 }
    }

    /// Of the used-up windows, the one that resets last: the Provider is usable again only then.
    /// A window with no known Reset counts as never resetting.
    public var lastUsedUpWindow: LimitWindow? {
        usedUpWindows.max { ($0.resetsAt ?? .distantFuture) < ($1.resetsAt ?? .distantFuture) }
    }

    /// The account-wide window closest to running out; ties go to the one that resets first.
    public var bindingWindow: LimitWindow? {
        windows.filter { !$0.isModelSpecific }.min {
            ($0.remainingPercent, $0.resetsAt ?? .distantFuture) < ($1.remainingPercent, $1.resetsAt ?? .distantFuture)
        }
    }

    /// What an Overview row leads with, answering "can I use it now?" before "how long will it
    /// last?": a used-up window first (the one usable again last), then the earliest Run-out
    /// Time before a Reset, then the window with the least left. Model-specific windows are left
    /// out. `forecast` is false for a Stale Provider, whose pace is out of date; `runOut` is set
    /// only when the window was picked for its Run-out Time.
    public func headline(forecast: Bool = true) -> (window: LimitWindow, runOut: Date?)? {
        if let usedUp = lastUsedUpWindow { return (usedUp, nil) }
        if forecast, let first = firstRunOut(includeModelSpecific: false) { return (first.window, first.at) }
        return bindingWindow.map { ($0, nil) }
    }
}
