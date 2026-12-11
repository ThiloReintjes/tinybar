import Charts
import TinybarCore
import SwiftUI

// MARK: Surfaces
//
// The popover itself is the Liquid Glass layer on macOS 26. Everything inside is a tinted fill
// on that glass, never a second glass layer: glass on glass loses its legibility.

extension View {
    /// The quiet surface content sits on: a faint fill, so it never competes with the glass.
    func platter(cornerRadius: CGFloat = 14) -> some View {
        background {
            RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                .fill(.primary.opacity(0.045))
                .overlay {
                    RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                        .strokeBorder(.primary.opacity(0.06), lineWidth: 0.5)
                }
        }
    }
}

enum Motion {
    /// Critically damped: pages and selection move without overshoot.
    static let page = Animation.spring(response: 0.35, dampingFraction: 1)
    static let reduced = Animation.easeOut(duration: 0.15)
}

// MARK: Used or left

extension EnvironmentValues {
    /// Settings' "Show percentages as used": figures and fills count up as a window is used.
    @Entry var showsUsed = false
}

/// What a figure or fill shows for a share left (0...100): that share, or what's used of it.
func shownPercent(left: Double, used: Bool) -> Double {
    used ? 100 - min(max(left, 0), 100) : left
}

// MARK: Rings

/// Concentric rings, one per Limit Window, longest outside. Each ring is full when the window is
/// untouched and empties as it is used, like the ring in the menu bar. With "Show percentages as
/// used" it fills as the window is used instead.
struct LimitRings: View {
    let windows: [LimitWindow]
    /// nil draws neutral grey rings (empty state).
    let provider: ProviderID?
    var lineWidth: CGFloat = 4.5
    var gap: CGFloat = 2
    var dimmed = false
    @Environment(\.showsUsed) private var showsUsed

    var body: some View {
        let track = (provider?.color ?? .secondary).opacity(0.16)
        ZStack {
            if windows.isEmpty {
                Circle().stroke(track, lineWidth: lineWidth).padding(lineWidth / 2)
            }
            ForEach(Array(windows.enumerated()), id: \.element.id) { i, window in
                Ring(
                    fraction: shownPercent(left: window.remainingPercent, used: showsUsed) / 100,
                    provider: provider, track: track, lineWidth: lineWidth)
                    .padding(CGFloat(i) * (lineWidth + gap) + lineWidth / 2)
            }
        }
        .aspectRatio(1, contentMode: .fit)
        .saturation(dimmed ? 0 : 1)
        .opacity(dimmed ? 0.55 : 1)
        .accessibilityElement()
        .accessibilityLabel(windows.map { "\($0.title) \(PercentText.phrase(left: $0.remainingPercent, used: showsUsed))" }
            .joined(separator: ", "))
    }

    private struct Ring: View {
        let fraction: Double
        let provider: ProviderID?
        let track: Color
        let lineWidth: CGFloat

        var body: some View {
            let f = min(max(fraction, 0), 1)
            ZStack {
                Circle().stroke(track, lineWidth: lineWidth)
                Circle()
                    .trim(from: 0, to: f)
                    .stroke(
                        provider?.ringFill(fraction: f) ?? AnyShapeStyle(Color.secondary),
                        style: StrokeStyle(lineWidth: lineWidth, lineCap: .round))
                    .rotationEffect(.degrees(-90))
            }
            .animation(.smooth(duration: 0.5), value: f)
        }
    }
}

extension ProviderSnapshot {
    private var generalWindows: [LimitWindow] {
        windows.filter { !$0.isModelSpecific }
    }

    /// What the rings show: the account-wide windows, longest (outermost) first.
    var ringWindows: [LimitWindow] {
        Array(generalWindows.sorted { ($0.durationSeconds ?? .max) > ($1.durationSeconds ?? .max) }.prefix(2))
    }

    /// The account-wide window closest to running out; ties go to the one that resets first.
    var bindingWindow: LimitWindow? {
        generalWindows.min {
            ($0.remainingPercent, $0.resetsAt ?? .distantFuture) < ($1.remainingPercent, $1.resetsAt ?? .distantFuture)
        }
    }
}

// MARK: Numbers

/// A percentage set the way the rings are read: rounded numerals, a smaller percent sign.
/// `percent` is the share left; it shows as used with "Show percentages as used".
struct PercentText: View {
    let percent: Double
    var size: CGFloat = 22
    @Environment(\.showsUsed) private var showsUsed

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 1) {
            Text("\(Int(shownPercent(left: percent, used: showsUsed).rounded()))")
                .font(.system(size: size, weight: .semibold, design: .rounded))
                .tracking(size > 18 ? -0.4 : 0)
            Text("%")
                .font(.system(size: size * 0.55, weight: .semibold, design: .rounded))
                .foregroundStyle(.secondary)
        }
        .monospacedDigit()
        .foregroundStyle(Self.color(percent))
        .accessibilityElement()
        .accessibilityLabel(Self.phrase(left: percent, used: showsUsed))
    }

    /// "77% left", or "23% used".
    static func phrase(left: Double, used: Bool) -> String {
        "\(Int(shownPercent(left: left, used: used).rounded()))% \(used ? "used" : "left")"
    }

    /// Only a limit that is nearly gone gets a colour; everything else stays neutral. Goes by the
    /// share left whichever way it's shown.
    static func color(_ percent: Double) -> Color {
        switch percent {
        case ..<5: .red
        case ..<20: .orange
        default: .primary
        }
    }
}

/// Fills with what is left: full at the start of a window, empty when the limit is reached.
struct RemainingBar: View {
    /// The share left, 0...1. Filled to what's used instead with "Show percentages as used".
    let fraction: Double
    let provider: ProviderID
    /// The share an even pace would have left by now, 0...1, marked by a notch cut out of the bar.
    var evenPace: Double? = nil
    @Environment(\.showsUsed) private var showsUsed

    var body: some View {
        GeometryReader { geo in
            let f = shown(fraction)
            ZStack(alignment: .leading) {
                Capsule().fill(provider.color.opacity(0.14))
                Capsule()
                    .fill(provider.barFill)
                    .mask(alignment: .leading) {
                        Capsule().frame(width: f > 0 ? max(6, geo.size.width * f) : 0)
                    }
                if let evenPace {
                    Rectangle()
                        .frame(width: 2)
                        .offset(x: min(max(geo.size.width * shown(evenPace) - 1, 0), geo.size.width - 2))
                        .blendMode(.destinationOut)
                }
            }
            .compositingGroup()
        }
        .frame(height: 6)
        .animation(.smooth(duration: 0.5), value: fraction)
        .animation(.smooth(duration: 0.5), value: evenPace)
    }

    private func shown(_ left: Double) -> Double {
        shownPercent(left: min(max(left, 0), 1) * 100, used: showsUsed) / 100
    }
}

enum ResetText {
    /// "Resets in 4h 7m" for the compact overview.
    static func short(_ window: LimitWindow, now: Date = Date()) -> String {
        guard let resetsAt = window.resetsAt else { return window.title }
        // A Pool's next Reset only refills part of it, so say how much.
        if let refill = window.poolRefill {
            let back = Int(refill.rounded())
            if back > 0 { return "\(window.title) · \(back)% back in \(Format.countdown(to: resetsAt, now: now))" }
            return "\(window.title) · next reset in \(Format.countdown(to: resetsAt, now: now))"
        }
        return "\(window.title) resets in \(Format.countdown(to: resetsAt, now: now))"
    }

    /// "Resets at 18:39, in 4h 7m" or "Resets Fri 09:00, in 3d 18h".
    static func long(_ resetsAt: Date, now: Date = Date()) -> String {
        let sameDay = Calendar.current.isDate(resetsAt, inSameDayAs: now)
        let when = sameDay
            ? "at \(resetsAt.formatted(date: .omitted, time: .shortened))"
            : resetsAt.formatted(.dateTime.weekday(.abbreviated).hour().minute())
        return "Resets \(when), in \(Format.countdown(to: resetsAt, now: now))"
    }
}

// MARK: Charts

/// Daily tokens, stacked by Provider in the same colours as the rings.
struct UsageBars: View {
    let days: [UsageSummary.DayBar]
    let range: UsageRange
    var showAxis = true

    var body: some View {
        let today = Calendar.current.startOfDay(for: Date())
        let start = Calendar.current.date(byAdding: .day, value: -(range.days - 1), to: today) ?? today
        let end = Calendar.current.date(byAdding: .day, value: 1, to: today) ?? today
        Chart(days) { bar in
            BarMark(
                x: .value("Day", DayKeyDate.date(bar.day), unit: .day),
                y: .value("Tokens", bar.tokens),
                width: .ratio(range == .month ? 0.7 : 0.55))
                .foregroundStyle(by: .value("Provider", bar.provider.displayName))
                .cornerRadius(2)
        }
        .chartForegroundStyleScale(
            domain: ProviderID.allCases.map(\.displayName), range: ProviderID.allCases.map(\.color))
        .chartLegend(.hidden)
        .chartXScale(domain: start...end)
        .chartXAxis {
            if showAxis {
                AxisMarks(values: .stride(by: .day, count: range == .month ? 7 : 1)) { _ in
                    AxisValueLabel(format: range == .month ? .dateTime.day().month(.abbreviated) : .dateTime.weekday(.narrow), centered: true)
                }
            }
        }
        .chartYAxis {
            if showAxis {
                AxisMarks(position: .trailing, values: .automatic(desiredCount: 3)) { value in
                    AxisGridLine().foregroundStyle(.primary.opacity(0.08))
                    AxisValueLabel { Text(Format.tokens(value.as(Int64.self) ?? 0)) }
                }
            }
        }
        .accessibilityLabel("Tokens per day")
    }
}

/// Top models or projects. Each row is backed by a faint bar showing its share of all tokens,
/// split by subscription in their colours.
struct Breakdown: View {
    let title: String
    let lines: [UsageSummary.Line]
    let total: Int64

    var body: some View {
        if !lines.isEmpty {
            VStack(alignment: .leading, spacing: 4) {
                Text(title)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .padding(.leading, 8)
                ForEach(lines.prefix(5)) { line in
                    HStack(spacing: 8) {
                        Text(line.name).lineLimit(1).truncationMode(.middle)
                        Spacer(minLength: 8)
                        Text(Format.tokens(line.tokens)).foregroundStyle(.secondary)
                        Text(Format.cost(line.cost)).frame(width: 58, alignment: .trailing)
                    }
                    .font(.system(size: 12).monospacedDigit())
                    .padding(.vertical, 4)
                    .padding(.horizontal, 8)
                    .background(alignment: .leading) { ShareBar(line: line, total: total) }
                }
            }
        }
    }

    private struct ShareBar: View {
        let line: UsageSummary.Line
        let total: Int64

        var body: some View {
            GeometryReader { geo in
                HStack(spacing: 0) {
                    ForEach(line.byProvider.keys.sorted(), id: \.self) { id in
                        Rectangle()
                            .fill(id.color.opacity(0.16))
                            .frame(width: geo.size.width * share(line.byProvider[id] ?? 0))
                    }
                }
                .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
            }
            .animation(.smooth(duration: 0.4), value: line.tokens)
        }

        private func share(_ tokens: Int64) -> CGFloat {
            guard total > 0 else { return 0 }
            return CGFloat(min(max(Double(tokens) / Double(total), 0), 1))
        }
    }
}

/// A subscription's colour as a small dot; Gemini's is its four-colour spark.
struct ProviderDot: View {
    let id: ProviderID
    var size: CGFloat = 6

    var body: some View {
        Circle()
            .fill(id == .gemini
                ? AnyShapeStyle(AngularGradient(colors: ProviderID.Gemini.clockwise, center: .center))
                : AnyShapeStyle(id.color))
            .frame(width: size, height: size)
    }
}

// MARK: Buttons

/// A full-width row: highlights on hover and the instant it is pressed.
struct RowButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        Row(configuration: configuration)
    }

    private struct Row: View {
        let configuration: Configuration
        @State private var hovering = false

        var body: some View {
            configuration.label
                .background {
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(.primary.opacity(configuration.isPressed ? 0.1 : hovering ? 0.05 : 0))
                        .padding(3)
                }
                .onHover { hovering = $0 }
                .animation(.easeOut(duration: 0.12), value: hovering)
        }
    }
}

// MARK: Provider presentation

extension ProviderID {
    var webDomain: String {
        switch self {
        case .claude: "claude.ai"
        case .codex: "chatgpt.com"
        case .gemini: "antigravity.google"
        case .cursor: "cursor.com"
        case .opencode: "opencode.ai"
        case .copilot: "github.com"
        case .grok: "grok.com"
        }
    }

    /// One colour per subscription for dots, charts and tracks, taken from its logo. Codex follows
    /// OpenAI's monochrome mark, so it is black in light mode and white in dark mode.
    var color: Color {
        switch self {
        case .claude: Color(red: 0.85, green: 0.47, blue: 0.34)
        case .codex: .primary
        // Gemini's blue is Grok's on a chart, so the spark's green, which nothing else shows.
        case .gemini: Gemini.green
        case .cursor: .gray
        // Its mark is monochrome like Codex's and Cursor's, which charts couldn't tell apart.
        case .opencode: Color(red: 0.13, green: 0.65, blue: 0.62)
        // GitHub's Copilot purple, as its mark is monochrome too.
        case .copilot: Color(red: 0.51, green: 0.31, blue: 0.87)
        // Its mark is monochrome too, so grok.com's accent blue.
        case .grok: Color(red: 0.06, green: 0.52, blue: 1.0)  // #1084FE
        }
    }

    /// The Gemini spark's colours, clockwise from its top point, as gemini.google draws it.
    enum Gemini {
        static let red = Color(red: 0.99, green: 0.25, blue: 0.24)     // #FC413D
        static let blue = Color(red: 0.19, green: 0.53, blue: 1.0)     // #3186FF
        static let green = Color(red: 0.0, green: 0.73, blue: 0.36)    // #00B95C
        static let yellow = Color(red: 0.98, green: 0.74, blue: 0.02)  // #FBBC04
        static let clockwise = [red, blue, green, yellow, red]
    }

    /// Gemini's ring runs through its logo's colours, fixed in place like the spark: red at the
    /// top, blue right, green bottom, yellow left. The others deepen towards the end of the arc.
    func ringFill(fraction: Double) -> AnyShapeStyle {
        switch self {
        case .gemini:
            AnyShapeStyle(AngularGradient(colors: Gemini.clockwise, center: .center))
        default:
            AnyShapeStyle(AngularGradient(
                colors: [color.opacity(0.7), color], center: .center,
                startAngle: .zero, endAngle: .degrees(360 * max(fraction, 0.01))))
        }
    }

    var barFill: AnyShapeStyle {
        switch self {
        case .gemini: AnyShapeStyle(LinearGradient(colors: [Gemini.yellow, Gemini.green, Gemini.blue], startPoint: .leading, endPoint: .trailing))
        default: AnyShapeStyle(LinearGradient(colors: [color.opacity(0.7), color], startPoint: .leading, endPoint: .trailing))
        }
    }
}

extension ExtraUsageSpend {
    var formatted: String {
        let used = used.formatted(.currency(code: currency))
        guard let limit else { return used }
        return "\(used) of \(limit.formatted(.currency(code: currency)))"
    }
}

/// Developer snapshot switches (`--snapshot … --redact-projects` for public screenshots).
enum PopoverSnapshotOptions {
    static let redactProjects = CommandLine.arguments.contains("--redact-projects")

    static func projects(_ lines: [UsageSummary.Line]) -> [UsageSummary.Line] {
        guard redactProjects else { return lines }
        let names = ["acme-web", "billing-service", "No project", "docs-site", "ml-pipeline"]
        return lines.enumerated().map { i, l in
            UsageSummary.Line(name: names[i % names.count], tokens: l.tokens, cost: l.cost, byProvider: l.byProvider)
        }
    }
}

// MARK: Incidents

extension Incident.Severity {
    /// Orange while a service limps along, red when it's down. Planned work stays grey.
    var color: Color {
        switch self {
        case .maintenance: .secondary
        case .degraded: .orange
        case .partialOutage, .majorOutage: .red
        }
    }

    var nsColor: NSColor {
        switch self {
        case .maintenance: .secondaryLabelColor
        case .degraded: .systemOrange
        case .partialOutage, .majorOutage: .systemRed
        }
    }
}

/// A status page's light: the mark for an Incident wherever it shows, the same dot the menu bar
/// ring wears.
struct StatusLight: View {
    let severity: Incident.Severity
    var size: CGFloat = 6

    var body: some View {
        Circle()
            .fill(severity.color)
            .frame(width: size, height: size)
            .background(Circle().fill(severity.color.opacity(0.22)).frame(width: size * 2, height: size * 2))
            .frame(width: size * 2, height: size * 2)
            .accessibilityLabel(severity.label)
    }
}

extension Incident {
    /// "Partial outage in Claude Code and claude.ai".
    var summary: String {
        let names = components.map { $0.replacingOccurrences(of: #" \(.*\)$"#, with: "", options: .regularExpression) }
        guard !names.isEmpty else { return severity.label }
        let list = names.count <= 2
            ? names.joined(separator: " and ")
            : names.dropLast().joined(separator: ", ") + " and " + names.last!
        return "\(severity.label) in \(list)"
    }
}
