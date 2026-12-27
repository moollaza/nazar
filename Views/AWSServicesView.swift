import SwiftUI

/// AWS's services by region, with a search that stays in view while the list
/// scrolls.
struct AWSServicesSection: View {
    let board: AWSServiceBoard
    @Binding var search: AWSServiceSearch
    let pinnedRegion: AWSPinnedRegion?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var issuesOnly: Bool { search.showsIssuesOnly(in: board) }

    var body: some View {
        switch board.list {
        case .loading:
            message("Loading services...")
        case .failed:
            message("Couldn't load the list of services.")
        case .loaded:
            let results = search.results(in: board)
            Section {
                if results.isEmpty {
                    message(emptyText)
                } else {
                    ListEdgeSpace()
                    rows(results)
                    ListEdgeSpace()
                }
            } header: {
                header(results)
            }
        }
    }

    private var emptyText: String {
        if !search.text.isEmpty { return issuesOnly ? "No issues match “\(search.text)”" : "No matching services or regions" }
        if board.hasOpenIncident { return "The affected services aren't known yet." }
        return board.ignoredIncidentCount == 0 ? "All services operational"
            : "No issues (\(board.ignoredIncidentCount) ignored)"
    }

    private func message(_ text: String) -> some View {
        Text(text)
            .font(.caption)
            .foregroundStyle(.secondaryText)
            .frame(maxWidth: .infinity, minHeight: 60)
            .padding(.vertical, 16)
    }

    private func header(_ results: AWSServiceSearch.Results) -> some View {
        VStack(spacing: 0) {
            DetailFilterBar(
                prompt: "Filter services or regions…",
                text: Binding(get: { search.text }, set: { search.search(for: $0) }),
                filter: Binding(get: { issuesOnly ? .issuesOnly : .all }, set: { search.show(issuesOnly: $0 == .issuesOnly) })
            )
            Divider()
        }
        .background(Color(nsColor: .windowBackgroundColor))
        .reportsPosition(inRegion: nil)
        // Under the search, so the next region pushes it up behind that.
        .background(alignment: .bottom) {
            if let pinnedRegion, let result = results.regions.first(where: { $0.id == pinnedRegion.id }), result.isOpen {
                row(for: result)
                    .overlay(alignment: .bottom) { Divider() }
                    .offset(y: AWSRegionRow.height + pinnedRegion.push)
                    .focusable(false)
                    .accessibilityHidden(true)
            }
        }
    }

    @ViewBuilder
    private func rows(_ results: AWSServiceSearch.Results) -> some View {
        ForEach(results.regions) { result in
            row(for: result)
                .reportsPosition(inRegion: result.id, isRegionRow: true)
            if result.isOpen {
                ForEach(result.rows) { service in
                    AWSServiceRow(row: service, saysIgnored: !result.region.isIgnored)
                        .padding(.leading, 14)
                        .reportsPosition(inRegion: result.id)
                }
                if result.rows.isEmpty {
                    Text("The affected services aren't known yet.")
                        .font(.caption)
                        .foregroundStyle(.secondaryText)
                        .padding(.leading, 30)
                        .padding(.vertical, 5)
                        .reportsPosition(inRegion: result.id)
                }
            }
        }
        ForEach(results.services) { AWSServiceRow(row: $0.row, saysIgnored: true, regionName: $0.regionName) }
    }

    private func row(for result: AWSServiceSearch.Results.Region) -> some View {
        AWSRegionRow(region: result.region, isOpen: result.isOpen) {
            withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.15)) {
                search.setOpen(!result.isOpen, region: result.id, in: board)
            }
        }
    }
}

private struct AWSRegionRow: View {
    static let height: CGFloat = 23

    let region: AWSServiceBoard.Region
    let isOpen: Bool
    let toggle: () -> Void
    @State private var isHovered = false

    private var hint: String { region.region?.code ?? "IAM, CloudFront, Route 53…" }

    var body: some View {
        Button(action: toggle) {
            HStack(spacing: 8) {
                Circle()
                    .fill(Color(nsColor: region.isIgnored ? .secondaryText : region.status.color))
                    .frame(width: 6, height: 6)
                Text(region.name)
                    .font(.caption)
                    .lineLimit(1)
                Text(hint)
                    .font(.caption2)
                    .foregroundStyle(.secondaryText)
                    .lineLimit(1)
                Spacer()
                Text(region.label)
                    .font(.caption2)
                    .foregroundStyle(.secondaryText)
                    .fixedSize()
                Image(systemName: "chevron.down")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(.secondaryText)
                    .rotationEffect(.degrees(isOpen ? 0 : -90))
            }
            .padding(.horizontal, 12)
            .frame(height: Self.height)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        // Outside the button, so its focus ring clears the panel's edges.
        .padding(.horizontal, 4)
        .background(isHovered ? Color(nsColor: .quaternarySystemFill) : .clear)
        .background(Color(nsColor: .windowBackgroundColor))
        .onHover { isHovered = $0 }
        .accessibilityLabel("\(region.name), \(hint), \(region.label)")
        .accessibilityValue(isOpen ? "Expanded" : "Collapsed")
        .accessibilityIdentifier("aws-region-\(region.id)")
    }
}

private struct AWSServiceRow: View {
    let row: AWSServiceBoard.Row
    /// False under a region that says it is ignored: then say what is wrong.
    let saysIgnored: Bool
    /// Set for a search match, which isn't listed under its region.
    var regionName: String?

    private var label: String { row.isIgnored && saysIgnored ? "Ignored" : row.status.label }

    var body: some View {
        HStack(spacing: 8) {
            Circle()
                .fill(Color(nsColor: row.isIgnored ? .secondaryText : row.status.color))
                .frame(width: 6, height: 6)
            Text(row.service.title)
                .font(.caption)
                .lineLimit(1)
                .truncationMode(.middle)
                .help(row.service.title)
            if let regionName {
                Text(regionName)
                    .font(.caption2)
                    .foregroundStyle(.secondaryText)
                    .lineLimit(1)
                    .layoutPriority(1)
            }
            Spacer()
            Text(label)
                .font(.caption2)
                .foregroundStyle(.secondaryText)
                .fixedSize()
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 5)
        .accessibilityElement(children: .combine)
    }
}

// MARK: - The region that stays in view

/// Where a row is on screen, so the region of the services at the top can stay
/// in view under the search.
struct AWSVisibleRow: Equatable {
    static let space = "detail-scroll"

    /// Nil for the search bar.
    let regionId: String?
    /// True for the region's own row, false for what is under it.
    var isRegionRow = false
    let minY: CGFloat
    let maxY: CGFloat

    struct Key: PreferenceKey {
        static let defaultValue: [AWSVisibleRow] = []
        static func reduce(value: inout [AWSVisibleRow], nextValue: () -> [AWSVisibleRow]) { value += nextValue() }
    }
}

struct AWSPinnedRegion: Equatable {
    let id: String
    /// Zero, or how far the end of the region's list pushes its row up.
    let push: CGFloat

    /// Nil until the region's own row starts to go under the search.
    init?(_ rows: [AWSVisibleRow]) {
        guard let bar = rows.first(where: { $0.regionId == nil })?.maxY,
              let first = rows.first(where: { $0.regionId != nil && $0.minY <= bar && $0.maxY > bar }),
              let id = first.regionId, !(first.isRegionRow && first.minY == bar),
              let end = rows.filter({ $0.regionId == id }).map(\.maxY).max() else { return nil }
        self.id = id
        push = min(0, end - bar - AWSRegionRow.height)
    }
}

private extension View {
    func reportsPosition(inRegion id: String?, isRegionRow: Bool = false) -> some View {
        background(GeometryReader { geometry in
            let frame = geometry.frame(in: .named(AWSVisibleRow.space))
            Color.clear.preference(key: AWSVisibleRow.Key.self, value: [AWSVisibleRow(regionId: id, isRegionRow: isRegionRow, minY: frame.minY, maxY: frame.maxY)])
        })
    }
}
