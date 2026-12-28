import SwiftUI

/// Settings keys and defaults, shared by the Settings toggles and the dashboard.
enum HistorySettings {
    static let stripKey = "showHistoryStrip"
    static let stripDefault = true
    static let incidentFreeKey = "showHistoryIncidentFree"
    static let incidentFreeDefault = false
}

/// What a service row shows of its history.
enum HistoryDisplay: Equatable {
    case hidden
    /// Incident-free percent beside the name, on one line.
    case percent(ServiceHistory)
    /// Strip under the name, with the percent after it when `showPercent`.
    case strip(ServiceHistory, showPercent: Bool)
    /// The strip's line, empty until the first fetch ends.
    case loading
    /// "No history" in place of the strip.
    case unavailable

    init(history: ServiceHistory?, isLoading: Bool, showStrip: Bool, showPercent: Bool) {
        switch (history, showStrip) {
        case let (history?, true): self = .strip(history, showPercent: showPercent)
        case (nil, true): self = isLoading ? .loading : .unavailable
        case let (history?, false) where showPercent: self = .percent(history)
        default: self = .hidden
        }
    }

    /// Appended to the row's VoiceOver label.
    var accessibilityText: String {
        switch self {
        case .hidden, .loading: return ""
        case .unavailable: return ", no history"
        case .percent(let history): return ", \(history.incidentFreeSummary)"
        case .strip(let history, let showPercent):
            return ", \(history.issueSummary)" + (showPercent ? ", \(history.incidentFreeSummary)" : "")
        }
    }
}

/// Every row's content sits in one box, so rows are the same height with or
/// without history. The name's cap top is the box's top edge and the strip's
/// bottom is its bottom edge. The symbol, badge and chevron center on it.
enum RowLayout {
    static let symbolWidth: CGFloat = 16
    static let spacing: CGFloat = 10
    private static let twoLineHeight: CGFloat = 26
    private static let oneLineHeight: CGFloat = 20
    private static let nameFont = NSFont.systemFont(ofSize: NSFont.systemFontSize, weight: .medium)
    /// Space above the capitals in the name's line box.
    static let capInset = nameFont.ascender - nameFont.capHeight

    static func height(for display: HistoryDisplay) -> CGFloat {
        switch display {
        case .hidden, .percent: return oneLineHeight
        case .strip, .loading, .unavailable: return twoLineHeight
        }
    }

    static func verticalPadding(for display: HistoryDisplay) -> CGFloat {
        switch display {
        case .hidden, .percent: return 8
        case .strip, .loading, .unavailable: return 10
        }
    }
}

/// The row's name, laid out for its history display: plain, with the percent
/// beside it, or above the strip's line.
struct HistoryNameColumn<Name: View>: View {
    let display: HistoryDisplay
    var isStripDrawn = true
    @ViewBuilder let name: () -> Name

    var body: some View {
        switch display {
        case .hidden:
            name()
        case .percent(let history):
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                name()
                IncidentFreeText(history: history)
            }
        case .strip(let history, let showPercent):
            twoLines {
                HistoryStrip(days: history.days, isDrawn: isStripDrawn)
                    .help(history.issueSummary)
                if showPercent {
                    IncidentFreeText(history: history)
                }
            }
        case .loading:
            twoLines {}
        case .unavailable:
            twoLines {
                Text("No history")
                    .font(.system(size: 10))
                    .foregroundStyle(.secondaryText)
                    .fixedSize()
                    .help("Past incidents aren't available for this service")
            }
        }
    }

    private func twoLines<Line: View>(@ViewBuilder _ line: () -> Line) -> some View {
        ZStack(alignment: .topLeading) {
            Color.clear
            name().offset(y: -RowLayout.capInset)
            // As tall as the strip, so taller text beside it stays centered on it.
            HStack(spacing: 6) { line() }
                .frame(height: HistoryStrip.height)
                .frame(maxHeight: .infinity, alignment: .bottom)
        }
    }
}

struct IncidentFreeText: View {
    let history: ServiceHistory

    var body: some View {
        Text(history.incidentFreeText)
            .font(.system(size: 10))
            .monospacedDigit()
            .foregroundStyle(.secondaryText)
            .fixedSize()
            .help(history.incidentFreeSummary)
    }
}

/// 28 day segments, oldest first. A clear day is a faint gray; a day with an
/// incident takes the color of its worst incident.
struct HistoryStrip: View {
    static let height: CGFloat = 8
    let days: [HistorySeverity]
    /// False until the strip is drawn in, oldest day first.
    var isDrawn = true

    var body: some View {
        HStack(spacing: 1) {
            ForEach(Array(days.enumerated()), id: \.offset) { _, day in
                RoundedRectangle(cornerRadius: 1)
                    .fill(color(for: day))
                    .frame(width: 3, height: Self.height)
            }
        }
        .mask(alignment: .leading) {
            Rectangle()
                .scaleEffect(x: isDrawn ? 1 : 0, anchor: .leading)
                .animation(.easeOut(duration: 0.4), value: isDrawn)
        }
        .accessibilityHidden(true)
    }

    private func color(for day: HistorySeverity) -> Color {
        switch day {
        case .clear: return Color(nsColor: .tertiaryLabelColor).opacity(0.4)
        case .minor: return Color(nsColor: ComponentStatus.partialOutage.color)
        case .major: return Color(nsColor: ComponentStatus.majorOutage.color)
        case .maintenance: return Color(nsColor: ComponentStatus.underMaintenance.color)
        }
    }
}
