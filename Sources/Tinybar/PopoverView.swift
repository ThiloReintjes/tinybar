import TinybarCore
import SwiftUI

/// Where the popover is. Every page is one click from every other through the tab bar.
enum Page: Hashable {
    case overview
    case provider(ProviderID)
    case settings
    /// One subscription's settings, a level below Settings.
    case subscription
    /// How Tinybar counts: where each number comes from.
    case about

    /// Pages reached from the footer: they replace the tab bar with a header and a way back.
    var isAside: Bool { self == .settings || self == .subscription || self == .about }
}

/// The pages sit side by side on one strip that slides under a fixed window. Switching tabs moves
/// the strip and the popover never changes size, so nothing jumps. Only the pages on screen are
/// built; the rest hold their place empty.
struct PopoverView: View {
    let model: AppModel
    @State private var page: Page
    /// Which subscription the Settings page below the first level shows.
    @State private var subscription = ProviderID.claude
    /// Pages still sliding out while the strip moves to `page`.
    @State private var leaving: Set<Page> = []
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    static let width: CGFloat = 344
    /// Fixed so the popover keeps its size (and its arrow its place) across pages. Longer pages
    /// scroll inside it.
    static let contentHeight: CGFloat = 540

    init(model: AppModel, page: Page = .overview, subscription: ProviderID = .claude) {
        self.model = model
        _page = State(initialValue: page)
        _subscription = State(initialValue: subscription)
    }

    private var pages: [Page] {
        [.overview] + model.enabledProviders.map(Page.provider) + [.settings, .subscription, .about]
    }

    var body: some View {
        VStack(spacing: 0) {
            ZStack {
                TabBar(model: model, page: page, select: go)
                    .opacity(page.isAside ? 0 : 1)
                    .allowsHitTesting(!page.isAside)
                AsideHeader(title: asideTitle) { go(page == .subscription ? .settings : .overview) }
                    .opacity(page.isAside ? 1 : 0)
                    .allowsHitTesting(page.isAside)
            }
            .padding(.horizontal, 12)
            .padding(.top, 12)
            .padding(.bottom, 6)

            HStack(alignment: .top, spacing: 0) {
                ForEach(pages, id: \.self) { p in
                    // Only the page on screen and any sliding away are built. Building every page
                    // at once left ~17 MB behind after the popover closed.
                    Group {
                        if p == page || leaving.contains(p) {
                            ScrollView {
                                content(p)
                                    .padding(.horizontal, 14)
                                    .padding(.top, 6)
                                    .padding(.bottom, 12)
                            }
                            .scrollIndicators(.never)
                        } else {
                            Color.clear
                        }
                    }
                    .frame(width: Self.width, height: Self.contentHeight)
                    .accessibilityHidden(p != page)
                }
            }
            .frame(width: Self.width, alignment: .leading)
            .offset(x: -CGFloat(pages.firstIndex(of: page) ?? 0) * Self.width)
            .clipped()
            .mask(ScrollEdgeFade())

            Footer(model: model, page: page, select: go)
        }
        .frame(width: Self.width)
        .environment(\.showsUsed, model.settings.showsUsedPercentage)
        .background(GlassTint())
        .background(TabShortcuts(model: model, select: go))
        .onChange(of: model.enabledProviders) { _, enabled in
            if case let .provider(id) = page, !enabled.contains(id) { page = .overview }
        }
    }

    @ViewBuilder
    private func content(_ p: Page) -> some View {
        switch p {
        case .overview: OverviewPage(model: model, open: { go(.provider($0)) })
        case let .provider(id): ProviderPage(model: model, id: id)
        case .settings: SettingsPage(model: model) { id in
            subscription = id
            go(.subscription)
        }
        case .subscription: SubscriptionPage(model: model, id: subscription)
        case .about: AboutPage(model: model, visible: page == .about)
        }
    }

    private var asideTitle: String {
        switch page {
        case .about: "How Tinybar counts"
        case .subscription: subscription.displayName
        default: "Settings"
        }
    }

    private func go(_ next: Page) {
        guard next != page else { return }
        let from = page
        leaving.insert(from)
        withAnimation(reduceMotion ? nil : Motion.page) {
            page = next
        } completion: {
            leaving.remove(from)
        }
    }
}

/// Tints the popover's glass towards the window background. The glass alone passes through
/// whatever is behind it, so a light window under a dark popover left secondary text grey on
/// grey. The tint caps how far the backdrop can drift from the appearance while some of it still
/// shows through. Reduce Transparency already makes the glass opaque, so the tint steps aside.
private struct GlassTint: View {
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    var body: some View {
        Color(nsColor: .windowBackgroundColor)
            .opacity(reduceTransparency ? 0 : 0.55)
            .ignoresSafeArea()
    }
}

/// Content softens into the chrome above and below instead of meeting a hard edge.
private struct ScrollEdgeFade: View {
    var body: some View {
        VStack(spacing: 0) {
            LinearGradient(colors: [.clear, .black], startPoint: .top, endPoint: .bottom).frame(height: 6)
            Color.black
            LinearGradient(colors: [.black, .clear], startPoint: .top, endPoint: .bottom).frame(height: 14)
        }
    }
}

// MARK: Tab bar

/// A single glass capsule: Overview plus one tab per subscription. The selection is a lens that
/// slides between tabs.
private struct TabBar: View {
    let model: AppModel
    let page: Page
    let select: (Page) -> Void
    @Namespace private var lens

    /// Five names don't fit in the popover: then only the selected tab has one, and the others
    /// make room for it.
    private var crowded: Bool { model.enabledProviders.count > 4 }

    var body: some View {
        HStack(spacing: 2) {
            tab(.overview) {
                Image(systemName: "square.grid.2x2.fill")
                    .font(.system(size: 11, weight: .semibold))
                    .frame(width: 18)
                    .accessibilityLabel("Overview")
            }
            ForEach(model.enabledProviders, id: \.self) { id in
                tab(.provider(id)) {
                    HStack(spacing: 5) {
                        ProviderDot(id: id)
                            .opacity(model.providers[id]?.isStale == true ? 0.35 : 1)
                        if !crowded || page == .provider(id) { Text(id.displayName) }
                    }
                    .accessibilityLabel(id.displayName)
                }
                .help(id.displayName)
            }
        }
        .padding(3)
        .background(Capsule().fill(.primary.opacity(0.05)))
        .overlay(Capsule().strokeBorder(.primary.opacity(0.06), lineWidth: 0.5))
    }

    private func tab(_ target: Page, @ViewBuilder label: () -> some View) -> some View {
        let selected = page == target
        let shrinks = target == .overview || (crowded && !selected && page != .overview)
        return Button { select(target) } label: {
            label()
                .font(.system(size: 12, weight: selected ? .semibold : .medium))
                .lineLimit(1)
                .foregroundStyle(selected ? .primary : .secondary)
                .padding(.horizontal, 9)
                .frame(maxWidth: shrinks ? nil : .infinity, minHeight: 26)
                .background {
                    if selected {
                        Capsule()
                            .fill(.background.opacity(0.9))
                            .shadow(color: .black.opacity(0.12), radius: 3, y: 1)
                            .overlay(Capsule().strokeBorder(.primary.opacity(0.08), lineWidth: 0.5))
                            .matchedGeometryEffect(id: "lens", in: lens)
                    }
                }
                .contentShape(Capsule())
        }
        .buttonStyle(PressScale())
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

/// Instant feedback on press, before the click commits.
private struct PressScale: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.94 : 1)
            .animation(.spring(response: 0.2, dampingFraction: 1), value: configuration.isPressed)
    }
}

/// 0 for Overview, 1–4 for the subscriptions, and ← → to step through them.
private struct TabShortcuts: View {
    let model: AppModel
    let select: (Page) -> Void

    var body: some View {
        let pages = [Page.overview] + model.enabledProviders.map { Page.provider($0) }
        ZStack {
            ForEach(Array(pages.enumerated()), id: \.offset) { i, page in
                Button("") { select(page) }
                    .keyboardShortcut(KeyEquivalent(Character(String(i))), modifiers: [])
            }
        }
        .opacity(0)
        .accessibilityHidden(true)
    }
}

private struct AsideHeader: View {
    let title: String
    let back: () -> Void

    var body: some View {
        HStack {
            Button(action: back) {
                Image(systemName: "chevron.left")
                    .font(.system(size: 12, weight: .semibold))
                    .frame(width: 26, height: 26)
                    .contentShape(Circle())
            }
            .buttonStyle(PressScale())
            .background(Circle().fill(.primary.opacity(0.06)))
            .keyboardShortcut(.cancelAction)
            .accessibilityLabel("Back")
            Spacer()
            Text(title).font(.system(size: 13, weight: .semibold))
            Spacer()
            Color.clear.frame(width: 26, height: 26)
        }
        .frame(height: 32)
    }
}

// MARK: Overview

private struct OverviewPage: View {
    let model: AppModel
    let open: (ProviderID) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            if model.enabledProviders.isEmpty {
                EmptyState()
            } else {
                VStack(spacing: 0) {
                    ForEach(model.enabledProviders, id: \.self) { id in
                        Button { open(id) } label: { OverviewRow(model: model, id: id) }
                            .buttonStyle(RowButtonStyle())
                        if id != model.enabledProviders.last {
                            Divider().padding(.leading, 64).padding(.trailing, 12).opacity(0.5)
                        }
                    }
                }
                .platter(cornerRadius: 16)
            }
            UsagePanel(model: model, summaries: model.usage)
        }
    }
}

/// One subscription at a glance: its rings, the limit closest to running out and when that
/// resets. The whole row opens the detail page.
private struct OverviewRow: View {
    let model: AppModel
    let id: ProviderID

    var body: some View {
        let state = model.providers[id]
        let snapshot = state?.snapshot
        let stale = state?.isStale ?? false
        let headline = snapshot?.headline(forecast: !stale)
        let binding = headline?.window

        HStack(spacing: 12) {
            LimitRings(windows: snapshot?.ringWindows ?? [], provider: id, lineWidth: 4, gap: 1.5, dimmed: stale)
                .frame(width: 38, height: 38)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(id.displayName).font(.system(size: 14, weight: .semibold))
                    if let plan = snapshot?.plan {
                        Text(plan).font(.system(size: 12)).foregroundStyle(.secondary)
                    }
                    if model.pinned?.0 == id {
                        Image(systemName: "pin.fill")
                            .font(.system(size: 9))
                            .foregroundStyle(.tertiary)
                            .help(model.isAuto ? "Shown in the menu bar: it's the closest to running out" : "Pinned to the menu bar")
                            .accessibilityLabel("Shown in the menu bar")
                    }
                }
                subtitle(state: state, snapshot: snapshot, headline: headline)
                    .font(.system(size: 12))
                    .lineLimit(1)
                if let state, state.hasSeveralAccounts {
                    AccountBar(accounts: state.accounts, provider: id)
                        .padding(.top, 4)
                }
            }
            // Takes what the figure beside it leaves, so the bar can't crowd that out.
            .frame(maxWidth: .infinity, alignment: .leading)
            if let binding {
                PercentText(percent: binding.remainingPercent, size: 20)
                    .opacity(stale ? 0.5 : 1)
            } else if snapshot == nil, state?.error == nil {
                ProgressView().controlSize(.small)
            }
            Image(systemName: "chevron.right")
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(.quaternary)
        }
        .padding(.vertical, 10)
        .padding(.horizontal, 12)
        .contentShape(Rectangle())
    }

    @ViewBuilder
    private func subtitle(
        state: ProviderState?, snapshot: ProviderSnapshot?, headline: (window: LimitWindow, runOut: Date?)?
    ) -> some View {
        if let error = state?.error {
            Label(StaleText.short(id: id, error: error), systemImage: "exclamationmark.triangle.fill")
                .labelStyle(TightLabel())
                .foregroundStyle(.orange)
        } else if let incident = model.loudIncident(id) {
            HStack(spacing: 3) {
                StatusLight(severity: incident.severity, size: 5)
                Text(incident.title)
            }
            .foregroundStyle(incident.severity == .maintenance ? AnyShapeStyle(.secondary) : AnyShapeStyle(incident.severity.color))
            .help(incident.summary)
        } else if let headline, let runOut = headline.runOut {
            Text("\(headline.window.title) runs out in \(Format.countdown(to: runOut))")
                .foregroundStyle(.orange)
        } else if let headline {
            Text(ResetText.short(headline.window)).foregroundStyle(.secondary)
        } else if state?.snapshot != nil {
            Text(snapshot?.windows.isEmpty == false ? "Model-specific limits only" : "No limits reported")
                .foregroundStyle(.secondary)
        } else {
            Text("Checking…").foregroundStyle(.secondary)
        }
    }
}

private struct TightLabel: LabelStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 4) {
            configuration.icon.font(.system(size: 10))
            configuration.title
        }
    }
}

private struct EmptyState: View {
    var body: some View {
        VStack(spacing: 8) {
            LimitRings(windows: [], provider: nil, lineWidth: 5)
                .frame(width: 44, height: 44)
            Text("No subscriptions found").font(.system(size: 13, weight: .semibold))
            Text("Sign in with `claude`, `codex` or `agy`, or open Cursor. Tinybar picks them up on its next check.")
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 20)
        .padding(.horizontal, 16)
        .platter(cornerRadius: 16)
    }
}

enum StaleText {
    static func short(id: ProviderID, error: ProviderError) -> String {
        switch error {
        case .loginExpired: "Login expired"
        case .notConfigured: "Not signed in"
        case .rateLimited: "Paused, provider asked to slow down"
        case .network: "Offline"
        case .unexpected: "Couldn't read limits"
        }
    }

    /// The first command in a message, between backticks, for the copy button. A backtick escaped
    /// inside it, from a folder's name (`LoginFolder.shell`), doesn't end it.
    static func command(in message: String) -> String? {
        guard let start = message.firstIndex(of: "`") else { return nil }
        var escaped = false
        var i = message.index(after: start)
        while i < message.endIndex {
            let c = message[i]
            if c == "`", !escaped { return String(message[message.index(after: start)..<i]) }
            escaped = c == "\\" && !escaped
            i = message.index(after: i)
        }
        return nil
    }

    /// `hint` is what renews this login, when it isn't the Provider's own default login.
    static func long(id: ProviderID, error: ProviderError, hint: String? = nil) -> String {
        switch error {
        case .loginExpired:
            "Login expired. To refresh it, \((hint ?? id.loginHint).replacingOccurrences(of: " once to refresh", with: " once"))."
        case .notConfigured:
            "Not signed in. To sign in, \((hint ?? id.loginHint).replacingOccurrences(of: " once to refresh", with: ""))."
        case .rateLimited: "\(id.displayName) asked Tinybar to slow down. It tries again on the next check."
        case let .network(message): "Couldn't reach \(id.displayName): \(message)"
        case let .unexpected(message): message
        }
    }
}

/// One segment per Account, filled to what its tightest window has left (or has used, with "Show
/// percentages as used"). The Pool's number sits beside it; this shows how that's shared out.
private struct AccountBar: View {
    let accounts: [Account]
    let provider: ProviderID
    @Environment(\.showsUsed) private var showsUsed

    var body: some View {
        HStack(spacing: 3) {
            ForEach(accounts) { account in
                // No reading: an empty segment, and no made-up percentage in its tip.
                let left = account.snapshot?.bindingWindow?.remainingPercent
                let fill = left.map { shownPercent(left: $0, used: showsUsed) } ?? 0
                GeometryReader { g in
                    ZStack(alignment: .leading) {
                        Capsule().fill(provider.color.opacity(0.18))
                        Capsule()
                            .fill(provider.color)
                            .opacity(account.isActive ? 1 : 0.6)
                            .frame(width: fill > 0 ? max(g.size.width * fill / 100, 5) : 0)
                    }
                }
                .frame(height: 5)
                .opacity(account.isStale ? 0.45 : 1)
                .contentShape(Rectangle())
                .help(AccountBar.tip(account, left: left, used: showsUsed))
                .accessibilityElement()
                .accessibilityLabel(AccountBar.tip(account, left: left, used: showsUsed))
            }
        }
    }

    private static func tip(_ account: Account, left: Double?, used: Bool) -> String {
        let reading = left.map { PercentText.phrase(left: $0, used: used) } ?? "no reading"
        return "\(account.displayName): \(reading)" + (account.isStale ? ", login expired" : "")
    }
}

// MARK: Provider detail

private struct ProviderPage: View {
    let model: AppModel
    let id: ProviderID
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let state = model.providers[id]
        let snapshot = state?.snapshot
        let stale = state?.isStale ?? false

        VStack(alignment: .leading, spacing: 14) {
            Hero(id: id, state: state)

            ForEach(model.incidents[id] ?? [], id: \.self) { incident in
                if model.isQuiet(incident) {
                    QuietIncident(incident: incident)
                } else {
                    IncidentBanner(incident: incident) {
                        withAnimation(reduceMotion ? Motion.reduced : Motion.page) { model.quiet(incident) }
                    }
                }
            }

            if let state, let error = state.error {
                let messages = Set(state.accounts.compactMap { account in
                    account.error.map { StaleText.long(id: id, error: $0, hint: account.loginHint) }
                })
                let message = messages.count > 1
                    ? "Couldn't refresh these accounts. See each account below for details."
                    : messages.first ?? StaleText.long(id: id, error: error)
                StaleBanner(message: message, since: snapshot?.fetchedAt)
            }

            if state?.hasSeveralAccounts == true, let state {
                AccountList(model: model, id: id, accounts: state.accounts)
            } else if let windows = snapshot?.windows, !windows.isEmpty {
                VStack(spacing: 0) {
                    ForEach(windows) { window in
                        WindowRow(
                            window: window, provider: id,
                            forecastAsOf: stale ? nil : snapshot?.fetchedAt,
                            pinned: model.isPinned(id, window), auto: model.isAuto, dimmed: stale
                        ) { model.pin(id, window) }
                        if window.id != windows.last?.id {
                            Divider().padding(.horizontal, 14).opacity(0.5)
                        }
                    }
                }
                .platter(cornerRadius: 16)
            }

            if let snapshot, snapshot.hasExtras {
                Extras(snapshot: snapshot)
            }

            if id == .claude, model.offersClaudeSwap {
                ClaudeSwapOffer(model: model)
            }

            if let summaries = model.providerUsage[id] {
                UsagePanel(model: model, summaries: summaries, allAccounts: state?.hasSeveralAccounts == true)
            }
        }
    }
}

/// A Provider's Accounts, each opening in place to its Limit Windows. One is open at a time, the
/// Active Account to begin with, so the page stays short however many there are.
private struct AccountList: View {
    let model: AppModel
    let id: ProviderID
    let accounts: [Account]
    /// Which one the user opened. Until they choose, it's the Active Account.
    @State private var chosen: String??
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        VStack(spacing: 0) {
            ForEach(accounts) { account in
                let isOpen = (chosen ?? accounts.first(where: \.isActive)?.id) == account.id
                Button {
                    withAnimation(reduceMotion ? Motion.reduced : Motion.page) { chosen = .some(isOpen ? nil : account.id) }
                } label: {
                    AccountRow(account: account, provider: id, isOpen: isOpen)
                }
                .buttonStyle(RowButtonStyle())
                .accessibilityAddTraits(isOpen ? .isSelected : [])
                if isOpen {
                    details(account)
                        .transition(.opacity)
                }
                if account.id != accounts.last?.id {
                    Divider().padding(.horizontal, 14).opacity(0.5)
                }
            }
        }
        .platter(cornerRadius: 16)
    }

    private func details(_ account: Account) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            if let error = account.error {
                StaleBanner(message: StaleText.long(id: id, error: error, hint: account.loginHint),
                            since: account.snapshot?.fetchedAt)
                    .padding(.horizontal, 10)
                    .padding(.bottom, 4)
            }
            if let snapshot = account.snapshot {
                ForEach(snapshot.windows) { window in
                    WindowRow(
                        window: window, provider: id,
                        forecastAsOf: account.isStale ? nil : snapshot.fetchedAt,
                        pinned: model.isPinned(id, window, account: account), auto: false, dimmed: account.isStale
                    ) { model.pin(id, window, account: account) }
                }
                if snapshot.hasExtras {
                    Extras(snapshot: snapshot, onPlatter: false)
                }
            }
        }
    }
}

/// An Account at a glance: small rings, its name, and what its 5-hour and weekly windows have left.
private struct AccountRow: View {
    let account: Account
    let provider: ProviderID
    let isOpen: Bool
    @Environment(\.showsUsed) private var showsUsed

    var body: some View {
        HStack(spacing: 10) {
            LimitRings(windows: account.snapshot?.ringWindows ?? [], provider: provider, lineWidth: 3, gap: 1, dimmed: account.isStale)
                .frame(width: 26, height: 26)
            VStack(alignment: .leading, spacing: 1) {
                Text(account.displayName)
                    .font(.system(size: 13, weight: .semibold))
                    .lineLimit(1)
                    .truncationMode(.middle)
                if account.isActive || account.snapshot?.plan != nil {
                    HStack(spacing: 5) {
                        if account.isActive {
                            Text("in use")
                                .fontWeight(.semibold)
                                .foregroundStyle(provider.color)
                        }
                        if let plan = account.snapshot?.plan {
                            Text(plan).foregroundStyle(.secondary)
                        }
                    }
                    .font(.system(size: 11))
                    .lineLimit(1)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            if let error = account.error {
                Text(StaleText.short(id: provider, error: error))
                    .font(.system(size: 11))
                    .foregroundStyle(.orange)
                    .lineLimit(1)
                    .fixedSize()
            } else {
                Text(figures)
                    .font(.system(size: 11).monospacedDigit())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .fixedSize()
            }
            Image(systemName: "chevron.right")
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(.quaternary)
                .rotationEffect(.degrees(isOpen ? 90 : 0))
        }
        .padding(.vertical, 8)
        .padding(.horizontal, 12)
        .contentShape(Rectangle())
    }

    private var figures: String {
        let windows = account.snapshot?.windows.filter { !$0.isModelSpecific } ?? []
        return windows.compactMap { w -> String? in
            let shown = Int(shownPercent(left: w.remainingPercent, used: showsUsed).rounded())
            return switch w.kind {
            case .session: "5h \(shown)"
            case .weekly: "wk \(shown)"
            case .other: nil
            }
        }.joined(separator: " · ")
    }
}

/// claude-swap is installed and not turned on: one quiet line, gone once used or dismissed.
private struct ClaudeSwapOffer: View {
    let model: AppModel

    var body: some View {
        HStack(spacing: 8) {
            Button { model.setReadClaudeSwap(true) } label: {
                HStack(spacing: 4) {
                    Text("claude-swap is installed.").foregroundStyle(.secondary)
                    Text("Show its accounts").fontWeight(.medium).foregroundStyle(ProviderID.claude.color)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Reads the accounts it manages with `cswap list`, which may renew idle logins itself. You can turn this off in Settings.")
            Spacer(minLength: 4)
            Button { model.settings.claudeSwapHintDismissed = true } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 9, weight: .semibold))
                    .frame(width: 18, height: 18)
                    .contentShape(Circle())
            }
            .buttonStyle(PressScale())
            .foregroundStyle(.tertiary)
            .accessibilityLabel("Dismiss")
        }
        .font(.system(size: 12))
        .padding(.leading, 12)
        .padding(.trailing, 8)
        .padding(.vertical, 8)
        .platter(cornerRadius: 12)
    }
}

/// The detail page's one large element: the rings, with the tightest limit set beside them.
private struct Hero: View {
    let id: ProviderID
    let state: ProviderState?

    var body: some View {
        let snapshot = state?.snapshot
        let binding = snapshot?.bindingWindow
        HStack(spacing: 16) {
            ZStack {
                LimitRings(
                    windows: snapshot?.ringWindows ?? [], provider: id,
                    lineWidth: 9, gap: 3, dimmed: state?.isStale ?? false)
                if let binding {
                    PercentText(percent: binding.remainingPercent, size: 17)
                }
            }
            .frame(width: 92, height: 92)

            VStack(alignment: .leading, spacing: 3) {
                Text(id.displayName)
                    .font(.system(size: 22, weight: .bold, design: .rounded))
                    .tracking(-0.4)
                if let plan = snapshot?.plan {
                    Text(plan).font(.system(size: 13, weight: .medium)).foregroundStyle(.secondary)
                }
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 4)
        .padding(.top, 4)
    }
}

/// The provider's own word on an outage. Opens the incident on its status page; the ✕ quiets it.
private struct IncidentBanner: View {
    let incident: Incident
    let quiet: () -> Void

    var body: some View {
        Button { NSWorkspace.shared.open(incident.url) } label: {
            HStack(alignment: .top, spacing: 8) {
                StatusLight(severity: incident.severity, size: 7)
                    .padding(.top, 1)
                VStack(alignment: .leading, spacing: 2) {
                    Text(incident.title)
                        .font(.system(size: 12, weight: .semibold))
                        .fixedSize(horizontal: false, vertical: true)
                    Text(incident.summary)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    if let updated = incident.updatedAt {
                        Text("Updated \(updated.formatted(date: Calendar.current.isDateInToday(updated) ? .omitted : .abbreviated, time: .shortened)) on \(incident.page)")
                            .foregroundStyle(.tertiary)
                    }
                }
                // Room for the ✕, which sits over the banner rather than in its button.
                Spacer(minLength: 22)
            }
            .font(.system(size: 12))
            .multilineTextAlignment(.leading)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.vertical, 11)
            .padding(.leading, 9)
            .padding(.trailing, 12)
            .background(incident.severity.color.opacity(0.1), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            .contentShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        }
        .buttonStyle(PressScale())
        .help("Open on \(incident.page)")
        .overlay(alignment: .topTrailing) {
            Button(action: quiet) {
                Image(systemName: "xmark")
                    .font(.system(size: 9, weight: .semibold))
                    .frame(width: 18, height: 18)
                    .contentShape(Circle())
            }
            .buttonStyle(PressScale())
            .foregroundStyle(.tertiary)
            .padding(.top, 7)
            .padding(.trailing, 7)
            .help("Quiet until it gets worse")
            .accessibilityLabel("Quiet")
        }
    }
}

/// A quieted Incident: one line where its banner was, still opening it on its status page.
private struct QuietIncident: View {
    let incident: Incident

    var body: some View {
        Button { NSWorkspace.shared.open(incident.url) } label: {
            HStack(spacing: 4) {
                StatusLight(severity: incident.severity, size: 5)
                Text(incident.title)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
            .font(.system(size: 12))
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.leading, 11)
            .contentShape(Rectangle())
        }
        .buttonStyle(PressScale())
        .help("\(incident.summary). Open on \(incident.page)")
    }
}

private struct StaleBanner: View {
    let message: String
    let since: Date?
    @State private var copied = false

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(.orange)
            VStack(alignment: .leading, spacing: 2) {
                Text(message)
                    .fixedSize(horizontal: false, vertical: true)
                if let since {
                    Text("Showing the numbers from \(since.formatted(date: Calendar.current.isDateInToday(since) ? .omitted : .abbreviated, time: .shortened)).")
                        .foregroundStyle(.secondary)
                }
            }
            if let command = StaleText.command(in: message) {
                Spacer(minLength: 0)
                Button {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(command, forType: .string)
                    copied = true
                } label: {
                    Image(systemName: copied ? "checkmark" : "doc.on.doc")
                        .font(.system(size: 10, weight: .semibold))
                        .frame(width: 18, height: 18)
                        .contentShape(Rectangle())
                }
                .buttonStyle(PressScale())
                .foregroundStyle(.secondary)
                .help(copied ? "Copied" : "Copy \(command)")
                .accessibilityLabel(copied ? "Copied" : "Copy command")
                .task(id: copied) {
                    guard copied else { return }
                    try? await Task.sleep(for: .seconds(2))
                    copied = false
                }
            }
        }
        .onChange(of: message) { copied = false }
        .font(.system(size: 12))
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(12)
        .background(.orange.opacity(0.1), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
    }
}

/// One Limit Window. Clicking it pins it to the menu bar.
private struct WindowRow: View {
    let window: LimitWindow
    let provider: ProviderID
    /// When the window's usage was read, for its forecast. nil while Stale: the pace is out of date.
    let forecastAsOf: Date?
    let pinned: Bool
    /// Shown because it's the closest to running out, not because the user pinned it.
    let auto: Bool
    let dimmed: Bool
    let onPin: () -> Void

    var body: some View {
        Button(action: onPin) {
            VStack(alignment: .leading, spacing: 7) {
                HStack(alignment: .firstTextBaseline) {
                    Text(window.title).font(.system(size: 13, weight: .medium))
                    Image(systemName: pinned ? "pin.fill" : "pin")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(pinned && !auto ? AnyShapeStyle(provider.color)
                            : pinned ? AnyShapeStyle(.tertiary) : AnyShapeStyle(.quaternary))
                    Spacer()
                    PercentText(percent: window.remainingPercent, size: 17)
                }
                RemainingBar(
                    fraction: window.remainingPercent / 100, provider: provider,
                    evenPace: forecastAsOf.flatMap { window.evenPacePercent(asOf: $0) }.map { 1 - $0 / 100 })
                if let resetsAt = window.resetsAt {
                    HStack {
                        Text(ResetText.long(resetsAt)).foregroundStyle(.secondary)
                        Spacer(minLength: 8)
                        if let runOut {
                            if window.runsOutBeforeReset(runOut) {
                                Text("Runs out in \(Format.countdown(to: runOut))")
                                    .fontWeight(.medium)
                                    .foregroundStyle(.orange)
                            } else {
                                Text(paceText).foregroundStyle(.secondary)
                            }
                        }
                    }
                    .font(.system(size: 11).monospacedDigit())
                    .lineLimit(1)
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 11)
            .contentShape(Rectangle())
        }
        .buttonStyle(RowButtonStyle())
        .opacity(dimmed ? 0.55 : 1)
        .help(help)
        .accessibilityValue(reserveText ?? "")
        .accessibilityHint(pinHelp)
    }

    /// When the window runs out at its pace so far, before or after its reset.
    private var runOut: Date? { forecastAsOf.flatMap { window.runOutTime(asOf: $0) } }
    /// How far under an even pace the window is, when it lasts until its reset.
    private var reserve: Double? { forecastAsOf.flatMap { window.reservePercent(asOf: $0) } }
    private var reserveText: String? { reserve.flatMap(Format.reserve) }

    /// For a window that lasts until its Reset: "2d 9h to spare", or "On pace" when it's close.
    private var paceText: String {
        guard let asOf = forecastAsOf, let reserve, reserve >= LimitWindow.onPaceMargin,
              let spare = window.reserveSeconds(asOf: asOf) else { return "On pace" }
        // More to spare than the reset countdown beside it shows reads as a contradiction.
        guard let resetsAt = window.resetsAt, spare < resetsAt.timeIntervalSinceNow else { return "Lasts until reset" }
        return Format.spare(spare)
    }

    private var help: String {
        guard let reserveText else { return pinHelp }
        return "\(reserveText): you've used that much less than an even pace by now. \(pinHelp)"
    }

    private var pinHelp: String {
        switch (pinned, auto) {
        case (true, true): "In the menu bar because it's the closest to running out. Click to keep it there."
        case (true, false): "Pinned to the menu bar. Click to show whichever limit is closest to running out."
        default: "Click to pin to the menu bar"
        }
    }
}

extension ProviderSnapshot {
    var hasExtras: Bool {
        extraUsage != nil
            || creditsUsed != nil
            || credits?.hasCredits == true
            || bankedResets?.contains(where: \.isAvailable) == true
    }
}

/// Everything beyond the windows: credits, banked resets, pay-as-you-go spend.
private struct Extras: View {
    let snapshot: ProviderSnapshot
    /// Inside an Account's row there's a platter already.
    var onPlatter = true

    var body: some View {
        let lines = VStack(spacing: 0) {
            if let credits = snapshot.credits, credits.hasCredits {
                line("Credits", icon: "circle.hexagongrid", value: credits.unlimited
                    ? "Unlimited"
                    : credits.balance.map { $0.formatted(.number.precision(.significantDigits(1...6))) } ?? "—")
            }
            if let banked = snapshot.bankedResets?.filter(\.isAvailable), !banked.isEmpty {
                let next = banked.compactMap(\.expiresAt).min()
                line(
                    "\(banked.count) banked reset\(banked.count == 1 ? "" : "s")",
                    icon: "arrow.counterclockwise",
                    value: next.map { "next expires in \(Format.countdown(to: $0))" } ?? "")
            }
            if let used = snapshot.creditsUsed {
                line("AI credits used", icon: "circle.hexagongrid", value: used.formatted(.number.precision(.fractionLength(0...2))))
            }
            if let extra = snapshot.extraUsage {
                line(snapshot.provider == .cursor ? "On-demand spend" : "Extra usage", icon: "creditcard", value: extra.formatted)
            }
        }
        .padding(.vertical, 4)
        if onPlatter { lines.platter(cornerRadius: 16) } else { lines }
    }

    private func line(_ title: String, icon: String, value: String) -> some View {
        HStack(spacing: 10) {
            Image(systemName: icon)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(snapshot.provider.color)
                .frame(width: 16)
            Text(title)
            Spacer()
            Text(value).foregroundStyle(.secondary).monospacedDigit()
        }
        .font(.system(size: 12))
        .padding(.horizontal, 14)
        .padding(.vertical, 7)
    }
}

// MARK: Usage

/// Tokens, Theoretical Cost, top models and projects over a range. The overview shows all
/// subscriptions stacked; a detail page shows only its own.
private struct UsagePanel: View {
    let model: AppModel
    let summaries: [UsageRange: UsageSummary]
    /// A Provider's page with several Accounts: logs can't be split between them.
    var allAccounts = false
    @AppStorage("usageRange") private var rangeRaw = UsageRange.week.rawValue

    var body: some View {
        let range = UsageRange(rawValue: rangeRaw) ?? .week
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .center) {
                Text("Usage").font(.system(size: 13, weight: .semibold))
                Spacer()
                Picker("Range", selection: $rangeRaw) {
                    ForEach(UsageRange.allCases) { Text($0.label).tag($0.rawValue) }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .controlSize(.small)
                .frame(width: 140)
            }
            .padding(.horizontal, 4)

            if let progress = model.importProgress {
                ProgressView(value: progress) {
                    Text("Reading your history…").font(.system(size: 11)).foregroundStyle(.secondary)
                }
                .controlSize(.small)
                .padding(.horizontal, 4)
            }

            if let summary = summaries[range] {
                VStack(alignment: .leading, spacing: 12) {
                    HStack(alignment: .firstTextBaseline) {
                        VStack(alignment: .leading, spacing: 1) {
                            Text(Format.tokens(summary.totalTokens))
                                .font(.system(size: 24, weight: .semibold, design: .rounded))
                                .tracking(-0.5)
                                .monospacedDigit()
                            Text(allAccounts ? "tokens, all accounts" : "tokens").font(.system(size: 11)).foregroundStyle(.secondary)
                        }
                        Spacer()
                        VStack(alignment: .trailing, spacing: 1) {
                            Text(Format.cost(summary.cost) + (summary.cost != nil && summary.hasUnpriced ? "+" : ""))
                                .font(.system(size: 24, weight: .semibold, design: .rounded))
                                .tracking(-0.5)
                                .monospacedDigit()
                                .help(summary.hasUnpriced
                                    ? "The total covers tokens with a known cost. Grok costs come from the CLI's logs."
                                    : "Costs use current API prices, or the CLI's logged cost for Grok.")
                            let grokOnly = !summary.days.isEmpty && summary.days.allSatisfy { $0.provider == .grok }
                            let label = grokOnly ? "logged by Grok" : "at API prices"
                            Text(range == .today ? "\(label), so far today" : label)
                                .font(.system(size: 11)).foregroundStyle(.secondary)
                        }
                    }
                    if range != .today, !summary.days.isEmpty {
                        UsageBars(days: summary.days, range: range)
                            .frame(height: 80)
                    }
                    Breakdown(title: "Models", lines: summary.models, total: summary.totalTokens)
                    Breakdown(
                        title: "Projects", lines: PopoverSnapshotOptions.projects(summary.projects),
                        total: summary.totalTokens)
                }
                .padding(14)
                .platter(cornerRadius: 16)
            } else if model.importProgress == nil {
                Text("Nothing used yet.")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 4)
            }
        }
    }
}

// MARK: Footer

private struct Footer: View {
    let model: AppModel
    let page: Page
    let select: (Page) -> Void

    var body: some View {
        HStack(spacing: 6) {
            if model.updater.release != nil {
                UpdatePill(updater: model.updater)
            } else {
                Group {
                    if model.isRefreshing {
                        Text("Checking…")
                    } else if let updated = model.lastUpdated {
                        Text("Checked \(updated.formatted(date: .omitted, time: .shortened))")
                    }
                }
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .padding(.leading, 6)
            }
            Spacer()
            FooterButton(icon: "arrow.clockwise", label: "Check now") { model.checkNow() }
            .disabled(model.isRefreshing)
            .keyboardShortcut("r")
            FooterButton(icon: "chart.bar.xaxis", label: "Stats") { model.openStats() }
                .keyboardShortcut("s")
            FooterButton(icon: "info.circle", label: "How Tinybar counts") {
                select(page == .about ? .overview : .about)
            }
            .keyboardShortcut("i")
            FooterButton(icon: "gearshape", label: "Settings") {
                select(page == .settings || page == .subscription ? .overview : .settings)
            }
            .keyboardShortcut(",")
            FooterButton(icon: "power", label: "Quit Tinybar") { NSApp.terminate(nil) }
                .keyboardShortcut("q")
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
    }
}

/// Takes the footer's status slot while a newer Tinybar exists: one click installs it.
private struct UpdatePill: View {
    let updater: Updater
    @State private var copied = false

    var body: some View {
        Button(action: act) {
            HStack(spacing: 5) {
                switch updater.state {
                case .preparing:
                    ProgressView().controlSize(.mini).scaleEffect(0.8).frame(width: 12, height: 12)
                    Text("Updating…")
                case .failed:
                    Image(systemName: "exclamationmark.triangle.fill").font(.system(size: 10))
                    Text(copied ? "Command copied" : "Update failed")
                default:
                    Image(systemName: "arrow.down.circle.fill").font(.system(size: 12))
                    Text("Update to \(updater.release?.version ?? "")")
                }
            }
            .font(.system(size: 11, weight: .semibold))
            .foregroundStyle(tint)
            .padding(.leading, 7)
            .padding(.trailing, 10)
            .frame(height: 24)
            .background(Capsule().fill(tint.opacity(0.14)))
            .contentShape(Capsule())
        }
        .buttonStyle(PressScale())
        .disabled({ if case .preparing = updater.state { true } else { false } }())
        .help(help)
        .accessibilityLabel(help)
    }

    private var tint: Color {
        if case .failed = updater.state { .orange } else { .accentColor }
    }

    private var help: String {
        switch updater.state {
        case .preparing: "Downloading with Homebrew. Tinybar restarts when it's ready."
        case let .failed(_, reason): "\(reason) Click to copy the command to run in Terminal: \(Updater.command)"
        default: updater.installsWithHomebrew
            ? "Install Tinybar \(updater.release?.version ?? "") and restart"
            : "Open the download page for Tinybar \(updater.release?.version ?? "")"
        }
    }

    private func act() {
        if case .failed = updater.state {
            updater.copyCommand()
            copied = true
        } else {
            updater.install()
        }
    }
}

private struct FooterButton: View {
    let icon: String
    let label: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.system(size: 12, weight: .medium))
                .frame(width: 26, height: 26)
                .contentShape(Circle())
        }
        .buttonStyle(PressScale())
        .foregroundStyle(.secondary)
        .help(label)
        .accessibilityLabel(label)
    }
}

// MARK: About

/// How Tinybar counts, with how much of the last 30 days' tokens Activity was counted from. That
/// share is read only while the page is showing.
private struct AboutPage: View {
    let model: AppModel
    let visible: Bool
    @State private var coverage: [ProviderID: Double] = [:]

    var body: some View {
        CountingNotes(coverage: coverage, range: .month)
            .padding(14)
            .platter()
            .padding(.top, 4)
            .task(id: "\(visible)|\(model.lastUpdated?.timeIntervalSince1970 ?? 0)|\(model.isRefreshing)") {
                guard visible, !model.isRefreshing else { return }
                let next = await model.statsSummary(.month)
                guard !Task.isCancelled, let next else { return }
                coverage = next.activityCoverage
            }
    }
}

// MARK: Settings

/// Settings' first level: a row per subscription, each opening its own page, then what applies to
/// them all. Short enough to take in at a glance (SPEC §7).
private struct SettingsPage: View {
    let model: AppModel
    let open: (ProviderID) -> Void

    var body: some View {
        @Bindable var settings = model.settings
        VStack(alignment: .leading, spacing: 18) {
            SettingsSection("Subscriptions", footer: "Tinybar turns on each subscription it finds a login for.") {
                ForEach(ProviderID.allCases, id: \.self) { id in
                    SubscriptionRow(model: model, id: id, first: id == ProviderID.allCases.first) { open(id) }
                }
            }
            OtherLoginsSection(model: model)
            SettingsSection("General") {
                SettingsToggle(isOn: $settings.launchAtLogin, first: true) { Text("Launch at login") }
                SettingsToggle(isOn: $settings.notificationsEnabled) { Text("Notify when a limit is nearly used up") }
                SettingsToggle(isOn: Binding(
                    get: { !settings.hidePercentage }, set: { settings.hidePercentage = !$0 }))
                {
                    Text("Show percentage in menu bar")
                }
                SettingsToggle(isOn: $settings.showsUsedPercentage) { Text("Show percentages as used") }
                SettingsToggle(isOn: Binding(
                    get: { model.isAuto },
                    set: { auto in
                        if auto { settings.pinnedLimit = nil } else if let (id, w) = model.pinned { model.pin(id, w) }
                    }))
                {
                    Text("Show the limit closest to running out")
                }
            }
            HStack(spacing: 4) {
                if let version = model.updater.current {
                    Text("Tinybar \(version)").textSelection(.enabled)
                    Text("·")
                }
                Button("Report a bug") { NSWorkspace.shared.open(bugReportURL) }
                    .buttonStyle(.plain)
                    .foregroundStyle(Color.accentColor)
            }
            .font(.system(size: 11))
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity)
        }
        .padding(.top, 4)
    }

    /// The bug report form on GitHub, with the version fields filled in from their ids.
    private var bugReportURL: URL {
        let os = ProcessInfo.processInfo.operatingSystemVersion
        var url = URLComponents(string: "https://github.com/ThiloReintjes/tinybar/issues/new")!
        url.queryItems = [
            URLQueryItem(name: "template", value: "bug_report.yml"),
            URLQueryItem(name: "version", value: model.updater.current),
            URLQueryItem(name: "macos", value: "\(os.majorVersion).\(os.minorVersion).\(os.patchVersion)"),
        ]
        return url.url!
    }
}

/// A subscription on Settings' first level: whether it's on and whose it is, opening its page.
private struct SubscriptionRow: View {
    let model: AppModel
    let id: ProviderID
    var first = false
    let open: () -> Void

    private var status: String {
        guard let state = model.providers[id] else { return "Off" }
        if state.hasSeveralAccounts { return "\(state.accounts.count) accounts" }
        // The only Account may be a folder's, with no default login.
        if let only = state.accounts.first, only.displayName != id.displayName { return only.displayName }
        return model.defaultLoginName(id) ?? "On"
    }

    var body: some View {
        VStack(spacing: 0) {
            if !first { Divider().padding(.leading, 14) }
            Button(action: open) {
                HStack(spacing: 8) {
                    ProviderDot(id: id, size: 7)
                    Text(id.displayName).font(.system(size: 13))
                    Spacer(minLength: 8)
                    Text(status)
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Image(systemName: "chevron.right")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(.tertiary)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("\(id.displayName), \(status)")
        }
    }
}

/// One subscription's settings: whether Tinybar reads it, its logins and where each comes from,
/// and its browser fallback.
private struct SubscriptionPage: View {
    let model: AppModel
    let id: ProviderID

    private var loginFooter: String? {
        switch id {
        case .copilot:
            "Copilot reads your Copilot CLI, editor plugin or gh login. If only the Copilot CLI has it, macOS asks for Keychain access: choose Always Allow."
        case .cursor:
            "If Cursor encrypts its login, macOS asks for access to Cursor Safe Storage. Choose Always Allow to remember access across launches."
        default: nil
        }
    }

    var body: some View {
        @Bindable var settings = model.settings
        VStack(alignment: .leading, spacing: 18) {
            SettingsSection(nil, footer: loginFooter) {
                SettingsToggle(isOn: Binding(get: { model.providers[id] != nil }, set: { model.setEnabled(id, $0) }), first: true) {
                    Text("Show \(id.displayName)")
                }
            }
            if LoginFolderKind.of(id) != nil {
                AccountsSection(model: model, id: id)
            }
            if id.hasBrowserFallback {
                SettingsSection(
                    "Browser fallback",
                    footer: "When the CLI login is missing or expired, read your signed-in browser session instead. Chromium browsers ask once for Keychain access.")
                {
                    let _ = settings.browserFallbackRevision
                    SettingsToggle(isOn: Binding(
                        get: { settings.isBrowserFallbackEnabled(id) },
                        set: {
                            settings.setBrowserFallback(id, $0)
                            if $0 { Task { await model.refresh(force: true) } }
                        }),
                        first: true)
                    {
                        Text("Read \(id.webDomain)")
                    }
                }
            }
        }
        .padding(.top, 4)
    }
}

/// One subscription's logins and where each comes from (SPEC §15).
private struct AccountsSection: View {
    let model: AppModel
    let id: ProviderID

    private enum Row: Hashable {
        case main
        case folder(LoginFolder)
        case proxy(ProxyLogin, name: String)
        case swap
        case user(id: String, name: String, place: String)
    }

    /// The default login first, then the others in the order they're found.
    private var rows: [Row] {
        var rows: [Row] = [.main]
        rows += model.loginFolders.filter { $0.provider == id }.map(Row.folder)
        let proxyLogins = model.proxyScan.logins.filter { $0.provider == id }
        let proxyNames = AccountRoster.merge(proxyLogins.map { $0.account() })
        rows += zip(proxyLogins, proxyNames).map { .proxy($0, name: $1.displayName) }
        if id == .claude, model.isClaudeSwapInstalled { rows.append(.swap) }
        if id == .copilot {
            rows += (model.providers[id]?.accounts ?? []).compactMap { account in
                model.copilotUserPlaces[account.id].map { Row.user(id: account.id, name: account.displayName, place: $0) }
            }
        }
        return rows
    }

    var body: some View {
        @Bindable var settings = model.settings
        SettingsSection("Accounts", footer: footer) {
            ForEach(Array(rows.enumerated()), id: \.element) { i, row in
                switch row {
                case .main:
                    AccountSourceRow(
                        id: id, name: model.defaultLoginName(id) ?? "\(id.displayName) login",
                        detail: LoginFolderKind.defaultFolder(of: id).map { "Default · \(Paths.abbreviated($0))" } ?? "Default",
                        first: i == 0) { EmptyView() }
                case let .folder(folder):
                    AccountSourceRow(
                        id: folder.provider, name: model.loginFolderNames[folder] ?? folder.place,
                        detail: folder.isAdded ? "Added · \(folder.place)" : folder.place, first: i == 0)
                    {
                        if folder.isAdded {
                            RemoveButton { model.removeLoginFolder(folder.url) }
                        } else {
                            Toggle("", isOn: Binding(
                                get: { settings.isLoginFolderEnabled(folder) },
                                set: { model.setLoginFolder(folder, enabled: $0) }))
                                .labelsHidden().toggleStyle(.switch).controlSize(.mini)
                        }
                    }
                case let .proxy(login, name):
                    AccountSourceRow(
                        id: login.provider, name: name,
                        detail: login.folder.path == CLIProxyAPI.defaultFolder().path
                            ? "Read from CLIProxyAPI"
                            : "Read from CLIProxyAPI in \(Paths.abbreviated(login.folder))",
                        first: i == 0)
                    {
                        Toggle("", isOn: Binding(
                            get: { settings.isProxyLoginEnabled(login) },
                            set: { model.setProxyLogin(login, enabled: $0) }))
                            .labelsHidden().toggleStyle(.switch).controlSize(.mini)
                            .accessibilityLabel(name)
                    }
                case let .user(_, name, place):
                    AccountSourceRow(id: id, name: name, detail: place, first: i == 0) {
                        EmptyView()
                    }
                case .swap:
                    SettingsToggle(isOn: Binding(
                        get: { settings.readClaudeSwap },
                        set: { model.setReadClaudeSwap($0) }),
                        first: i == 0)
                    {
                        Text("Read accounts from claude-swap")
                    }
                }
            }
        }
    }

    /// Where else Tinybar looks for this subscription's logins.
    private var footer: String {
        var parts: [String] = []
        if let prefix = LoginFolderKind.of(id)?.homePrefix {
            parts.append("Folders in your home starting with \(prefix) are read too.")
        }
        if id == .copilot { parts.append("So is every user the Copilot CLI and gh are signed in as.") }
        parts.append("Add a login kept elsewhere under Other logins in Settings.")
        if id == .claude || id == .codex {
            if model.proxyScan.folders.contains(where: \.isDefault) {
                parts.append("Accounts CLIProxyAPI keeps in ~/.cli-proxy-api are read too.")
            }
            if let count = model.proxyUnreadable[id]?.count, count > 0 {
                parts.append(count == 1
                    ? "Tinybar couldn't read 1 CLIProxyAPI file."
                    : "Tinybar couldn't read \(count) CLIProxyAPI files.")
            }
        }
        if id == .claude, let error = model.claudeSwapError {
            parts.append("claude-swap: \(error).")
        } else if id == .claude, model.isClaudeSwapInstalled {
            parts.append("claude-swap may renew idle logins itself when Tinybar asks for their limits.")
        }
        return parts.joined(separator: " ")
    }
}

/// Adding a login kept anywhere else, by hand or by the user's agent, and the added folders that
/// hold none Tinybar can read (SPEC §15).
private struct OtherLoginsSection: View {
    let model: AppModel
    @State private var copied = false

    private var addedProxyFolders: [URL] { model.proxyScan.folders.filter { !$0.isDefault && $0.hasLogins }.map(\.url) }

    var body: some View {
        SettingsSection(
            "Other logins",
            footer: "For a login kept outside the folders Tinybar looks in, like another app's CODEX_HOME. Your coding agent can find them from the prompt.")
        {
            let folders = addedProxyFolders + model.addedFoldersWithoutLogin
            ForEach(Array(folders.enumerated()), id: \.element) { i, url in
                let place = Paths.abbreviated(url)
                let isProxy = addedProxyFolders.contains(url)
                AccountSourceRow(
                    id: nil, name: isProxy ? "CLIProxyAPI · \(place)" : place,
                    detail: addedFolderDetail(url, isProxy: isProxy),
                    first: i == 0)
                {
                    RemoveButton { model.removeLoginFolder(url) }
                }
            }
            VStack(spacing: 0) {
                if !folders.isEmpty { Divider().padding(.leading, 14) }
                HStack {
                    Button("Add folder…") { LoginFolderPicker.choose(model: model) }
                        .help("A login folder kept anywhere else, like a CODEX_HOME")
                    Spacer(minLength: 8)
                    Button(copied ? "Copied" : "Copy prompt for your agent") {
                        let pasteboard = NSPasteboard.general
                        pasteboard.clearContents()
                        pasteboard.setString(AddedLoginFolders.agentPrompt(domain: Self.domain), forType: .string)
                        copied = true
                    }
                    .help("Paste it into your coding agent: it finds the logins and adds them here")
                }
                .buttonStyle(.plain)
                .foregroundStyle(Color.accentColor)
                .font(.system(size: 12, weight: .medium))
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
            }
            .task(id: copied) {
                guard copied else { return }
                try? await Task.sleep(for: .seconds(2))
                copied = false
            }
        }
    }

    private func addedFolderDetail(_ url: URL, isProxy: Bool) -> String {
        if isProxy { return "Added folder" }
        if let kind = AddedLoginFolders.logKinds(in: url).first { return "\(kind.cli) logs, counted for tokens" }
        return Paths.isDefaultConfigDir(url) || CLIProxyAPI.isDefaultFolder(url) || LogFolderKind.all.contains(where: { $0.isDefault(url) })
            ? "A default login, read already" : "No login Tinybar can read here"
    }

    /// Where Tinybar's settings live, for the agent's `defaults write`.
    private static var domain: String { Bundle.main.bundleIdentifier ?? ProcessInfo.processInfo.processName }
}

/// One login: whose it is, and where Tinybar reads it.
private struct AccountSourceRow<Trailing: View>: View {
    let id: ProviderID?
    let name: String
    let detail: String
    var first = false
    @ViewBuilder let trailing: Trailing

    var body: some View {
        VStack(spacing: 0) {
            if !first { Divider().padding(.leading, 14) }
            HStack(spacing: 8) {
                if let id { ProviderDot(id: id, size: 7) } else { Circle().fill(.quaternary).frame(width: 7, height: 7) }
                VStack(alignment: .leading, spacing: 1) {
                    Text(name).font(.system(size: 13)).lineLimit(1).truncationMode(.middle)
                    Text(detail).font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                }
                .help(detail)
                Spacer(minLength: 8)
                trailing
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
        }
    }
}

private struct RemoveButton: View {
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: "minus.circle").font(.system(size: 13))
        }
        .buttonStyle(.plain)
        .foregroundStyle(.secondary)
        .help("Stop reading this folder")
        .accessibilityLabel("Remove")
    }
}

/// Picks a login folder anywhere on the Mac. The panel turns down a folder with no login before it
/// closes, since the popover it came from has closed by then.
@MainActor
private enum LoginFolderPicker {
    private static var check: FolderCheck?

    static func choose(model: AppModel) {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.showsHiddenFiles = true
        panel.prompt = "Add"
        panel.message = "Choose a folder holding a Claude Code, Codex, Grok, Copilot CLI, OpenCode or CLIProxyAPI login, or the Antigravity CLI's conversations."
        let check = FolderCheck()
        self.check = check
        panel.delegate = check
        NSApp.activate(ignoringOtherApps: true)
        panel.begin { response in
            self.check = nil
            if response == .OK, let url = panel.url { model.addLoginFolder(url) }
            model.showPopover()
        }
    }

    private final class FolderCheck: NSObject, NSOpenSavePanelDelegate {
        func panel(_ sender: Any, validate url: URL) throws {
            // A CLI's default folder can still hold another CLI's login.
            let native = AddedLoginFolders.nativeProviders(in: url)
            if native.contains(where: { !Paths.isDefaultConfigDir(url, of: $0) }) { return }
            if !AddedLoginFolders.logKinds(in: url).isEmpty { return }
            let isDefaultProxyFolder = CLIProxyAPI.isDefaultFolder(url)
            if !isDefaultProxyFolder && !CLIProxyAPI.providers(in: url).isEmpty { return }
            if isDefaultProxyFolder || Paths.isDefaultConfigDir(url) || LogFolderKind.all.contains(where: { $0.isDefault(url) }) {
                throw refusal("Tinybar already reads this folder automatically.")
            }
            throw refusal("There's no login Tinybar can read in this folder. Choose the folder a CLI keeps its login in, like a CODEX_HOME.")
        }

        private func refusal(_ message: String) -> NSError {
            NSError(domain: "Tinybar", code: 1, userInfo: [NSLocalizedDescriptionKey: message])
        }
    }
}

/// A titled platter of rows, like the limit cards. Drawn by hand
/// rather than with a grouped `Form`, whose section backgrounds mis-measure in the fixed-size
/// popover and leave the last row outside its card.
private struct SettingsSection<Content: View>: View {
    let title: String?
    var footer: String?
    @ViewBuilder let content: Content

    init(_ title: String?, footer: String? = nil, @ViewBuilder content: () -> Content) {
        self.title = title
        self.footer = footer
        self.content = content()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            if let title {
                Text(title)
                    .font(.system(size: 13, weight: .semibold))
                    .padding(.horizontal, 4)
            }
            VStack(spacing: 0) { content }
                .platter()
            if let footer {
                Text(footer)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 4)
            }
        }
    }
}

/// A row with a hairline above it, except the first in its section.
private struct SettingsToggle<Label: View>: View {
    @Binding var isOn: Bool
    var first = false
    @ViewBuilder let label: Label

    var body: some View {
        VStack(spacing: 0) {
            if !first { Divider().padding(.leading, 14) }
            HStack {
                label.font(.system(size: 13))
                Spacer(minLength: 8)
                Toggle(isOn: $isOn) { label }
                    .labelsHidden()
                    .toggleStyle(.switch)
                    .controlSize(.mini)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
        }
    }
}
