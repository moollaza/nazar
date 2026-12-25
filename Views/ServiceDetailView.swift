import SwiftUI

enum StatusFilter: String, CaseIterable {
    case all = "All"
    case issuesOnly = "Issues Only"
}

struct ServiceDetailView: View {
    let snapshot: ProviderSnapshot
    var catalogId: String?
    var statusPageURL: URL?
    /// True when the last check failed in a way that points at the catalog entry.
    var canReport = false
    /// Set for an AWS entry, which has a list of services by region.
    var awsBoard: AWSServiceBoard?
    var onIgnoreIncident: (String) -> Void = { _ in }
    var onStopIgnoringIncident: (String) -> Void = { _ in }
    var onSeeUpdates: (Set<String>) -> Void = { _ in }
    let onBack: () -> Void

    @State private var searchText = ""
    @State private var statusFilter: StatusFilter = .all
    @State private var hasSetDefaultFilter = false
    @State private var showsIgnored = false
    /// The ignored incidents marked "New update" while their list is open.
    /// Showing one marks it as seen, so the snapshot no longer has it.
    @State private var markedIds: Set<String> = []
    @State private var awsSearch = AWSServiceSearch()
    @State private var pinnedRegion: AWSPinnedRegion?

    private var defaultFilter: StatusFilter {
        snapshot.components.contains(where: { $0.status != .operational }) ? .issuesOnly : .all
    }

    private var filteredComponents: [ComponentSnapshot] {
        var result = snapshot.components

        // Apply status filter
        if statusFilter == .issuesOnly {
            result = result.filter { $0.status != .operational }
        }

        // Apply search filter
        if !searchText.isEmpty {
            result = result.filter { $0.name.localizedCaseInsensitiveContains(searchText) }
        }

        return result
    }

    /// Such as " · 1 ignored, 2 auto-ignored".
    private var ignoredSummary: String {
        let user = snapshot.userIgnoredCount, auto = snapshot.autoIgnoredIds.count
        let parts = [user > 0 ? "\(user) ignored" : nil, auto > 0 ? "\(auto) auto-ignored" : nil].compactMap { $0 }
        return parts.isEmpty ? "" : " · " + parts.joined(separator: ", ")
    }

    private var ignoredSection: some View {
        VStack(alignment: .leading, spacing: 0) {
            IgnoredHeader(count: snapshot.ignoredIncidents.count, newCount: snapshot.newUpdateIds.count, isOpen: $showsIgnored)
            if showsIgnored {
                VStack(alignment: .leading, spacing: 0) {
                    incidentRows(snapshot.ignoredIncidents, ignored: true)
                }
                .padding(.bottom, 4)
                .transition(.opacity)
            }

            Divider()
        }
    }

    private func incidentRows(_ incidents: [IncidentSnapshot], ignored: Bool) -> some View {
        ForEach(Array(incidents.enumerated()), id: \.element.id) { index, incident in
            IncidentRow(
                incident: incident,
                defaultExpanded: !ignored && index == 0,
                isIgnored: ignored,
                isAutoIgnored: snapshot.autoIgnoredIds.contains(incident.id),
                hasNewUpdate: ignored && snapshot.newUpdateIds.union(markedIds).contains(incident.id),
                onToggle: { markedIds.remove(incident.id) },
                onToggleIgnore: {
                    markedIds.remove(incident.id)
                    if ignored {
                        onStopIgnoringIncident(incident.id)
                    } else {
                        onIgnoreIncident(incident.id)
                    }
                }
            )
            if index < incidents.count - 1 {
                Divider().padding(.leading, 16)
            }
        }
    }

    private var activeSection: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 0) {
                Text("Active Incidents")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .textCase(.uppercase)
                    .padding(.horizontal, 16)
                    .padding(.top, 8)
                    .padding(.bottom, 4)

                if snapshot.activeIncidents.isEmpty {
                    Text("No active incidents")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 6)
                }
                incidentRows(snapshot.activeIncidents, ignored: false)
            }
            .padding(.bottom, 4)

            Divider()
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            // Header
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Button(action: {
                        withAnimation(.easeInOut(duration: 0.2)) {
                            onBack()
                        }
                    }) {
                        HStack(spacing: 2) {
                            Image(systemName: "chevron.left")
                                .font(.system(size: 11, weight: .medium))
                            Text("Services")
                                .font(.system(size: 12))
                        }
                        .foregroundStyle(Color(nsColor: .accessibleLink))
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("detail-back")
                    .onHover { hovering in
                        if hovering {
                            NSCursor.pointingHand.push()
                        } else {
                            NSCursor.pop()
                        }
                    }

                    Spacer()

                    if let url = statusPageURL, url.scheme?.lowercased() == "https" {
                        Button {
                            NSWorkspace.shared.open(url)
                        } label: {
                            HStack(spacing: 2) {
                                Text("View Status Page")
                                    .font(.caption)
                                Image(systemName: "arrow.up.right")
                                    .font(.caption2)
                            }
                            .foregroundStyle(Color(nsColor: .accessibleLink))
                        }
                        .buttonStyle(.plain)
                        .accessibilityIdentifier("detail-view-status-page")
                        .onHover { hovering in
                            if hovering {
                                NSCursor.pointingHand.push()
                            } else {
                                NSCursor.pop()
                            }
                        }
                    }
                }

                HStack(spacing: 8) {
                    Text(snapshot.name)
                        .font(.system(.headline))

                    Spacer()

                    HStack(spacing: 4) {
                        StatusSymbol(status: snapshot.shownStatus)
                        Text(snapshot.shownStatusLabel)
                            .font(.caption)
                            .foregroundStyle(Color(nsColor: .rowSecondary))
                    }
                }

                TimelineView(.periodic(from: .now, by: 30)) { context in
                    Text((snapshot.lastUpdated.map { "Updated \(coarseTimeAgo($0, now: context.date))" } ?? "Never updated")
                         + ignoredSummary)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)

            Divider()

            // One outer ScrollView wraps incidents + component list so the
            // header (back button, title, timestamp) stays pinned and nothing
            // can grow offscreen. Previously the incidents section had no
            // scroll container, so services with many in-progress maintenance
            // items (e.g. Zoom) pushed the back button off the panel and
            // trapped the user until they force-quit the app.
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0, pinnedViews: [.sectionHeaders]) {
                    // Active incidents, then the ignored ones, closed until asked for
                    if snapshot.hasActiveIncidents || !snapshot.ignoredIncidents.isEmpty {
                        activeSection
                    }
                    if !snapshot.ignoredIncidents.isEmpty {
                        ignoredSection
                    }

                    // Search + filter bar
                    if let awsBoard, snapshot.unreadableError == nil {
                        AWSServicesSection(board: awsBoard, search: $awsSearch, pinnedRegion: pinnedRegion)
                    } else if !snapshot.components.isEmpty {
                        DetailFilterBar(prompt: "Filter components...", text: $searchText, filter: $statusFilter)

                        Divider()

                        // Component list
                        let components = filteredComponents
                        if components.isEmpty {
                            VStack(spacing: 8) {
                                if statusFilter == .issuesOnly && searchText.isEmpty {
                                    Text("All \(snapshot.components.count) components operational")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                } else {
                                    Text("No matching components")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                            }
                            .frame(maxWidth: .infinity, minHeight: 60)
                            .padding(.vertical, 16)
                        } else {
                            ForEach(components) { comp in
                                HStack(spacing: 8) {
                                    Circle()
                                        .fill(Color(nsColor: comp.status.color))
                                        .frame(width: 6, height: 6)
                                    Text(comp.name)
                                        .font(.caption)
                                    Spacer()
                                    Text(comp.status.label)
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                }
                                .padding(.horizontal, 16)
                                .padding(.vertical, 5)
                            }
                        }
                    } else if let error = snapshot.unreadableError {
                        VStack(spacing: 4) {
                            Text("Can't read this status page")
                                .font(.system(size: 13, weight: .medium))
                            Text(error.message)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .multilineTextAlignment(.center)
                            if canReport, catalogId != nil {
                                Button("Report Broken Page…") {
                                    NSWorkspace.shared.open(ServiceProblem.url(name: snapshot.name, statusURL: statusPageURL))
                                }
                                .controlSize(.small)
                                .padding(.top, 8)
                            }
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 32)
                    } else if snapshot.activeIncidents.isEmpty && snapshot.ignoredIncidents.isEmpty {
                        VStack(spacing: 8) {
                            Text("No active incidents")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        .frame(maxWidth: .infinity, minHeight: 60)
                        .padding(.vertical, 16)
                    }
                }
            }
            .coordinateSpace(.named(AWSVisibleRow.space))
            .onPreferenceChange(AWSVisibleRow.Key.self) { pinnedRegion = AWSPinnedRegion($0) }
        }
        .onAppear {
            if !hasSetDefaultFilter {
                statusFilter = defaultFilter
                hasSetDefaultFilter = true
            }
        }
        .onChange(of: snapshot.id) {
            // Start over when navigating to a different service
            showsIgnored = false
            statusFilter = defaultFilter
            searchText = ""
            awsSearch = AWSServiceSearch()
            hasSetDefaultFilter = true
        }
        .onChange(of: awsBoard?.regionsThatOpen ?? []) { old, _ in
            if let awsBoard { awsSearch.keepOpen(old, in: awsBoard) }
        }
        .onChange(of: IgnoredList(serviceId: snapshot.id, isOpen: showsIgnored, newIds: snapshot.newUpdateIds)) { old, list in
            guard list.isOpen else { return markedIds = [] }
            guard list.serviceId == old.serviceId, !list.newIds.isEmpty else { return }
            markedIds.formUnion(list.newIds)
            onSeeUpdates(list.newIds)
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.willCloseNotification)) { note in
            // An update that arrives while the panel is closed hasn't been seen.
            if note.object is FloatingPanel { showsIgnored = false }
        }
    }

    private struct IgnoredList: Equatable {
        let serviceId: UUID
        let isOpen: Bool
        let newIds: Set<String>
    }
}

// MARK: - Filter Bar

struct DetailFilterBar: View {
    let prompt: String
    @Binding var text: String
    @Binding var filter: StatusFilter

    var body: some View {
        HStack(spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
                TextField(prompt, text: $text)
                    .textFieldStyle(.plain)
                    .font(.system(size: 12))
                    .accessibilityIdentifier("detail-filter")
                if !text.isEmpty {
                    Button(action: { text = "" }) {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 10))
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            .background(Color(nsColor: .controlBackgroundColor))
            .cornerRadius(6)

            Picker("Filter", selection: $filter) {
                ForEach(StatusFilter.allCases, id: \.self) { filter in
                    Text(filter.rawValue).tag(filter)
                }
            }
            .pickerStyle(.segmented)
            .controlSize(.small)
            .fixedSize()
            .labelsHidden()
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
    }
}

// MARK: - Collapsible Incident Row

/// Status-page-style collapsible row. Collapsed: icon + title + status +
/// chevron, with the latest update time and the Ignore button underneath so
/// the title keeps its full width. Expanded: the full update timeline (or
/// latestUpdate fallback). First incident in the list is expanded by default
/// so the most relevant problem is visible without a click.
struct IncidentRow: View {
    let incident: IncidentSnapshot
    let defaultExpanded: Bool
    var isIgnored = false
    var isAutoIgnored = false
    var hasNewUpdate = false
    var onToggle: () -> Void = {}
    var onToggleIgnore: (() -> Void)?
    @State private var isExpanded: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isHovered = false

    init(incident: IncidentSnapshot, defaultExpanded: Bool, isIgnored: Bool = false, isAutoIgnored: Bool = false, hasNewUpdate: Bool = false, onToggle: @escaping () -> Void = {}, onToggleIgnore: (() -> Void)? = nil) {
        self.incident = incident
        self.defaultExpanded = defaultExpanded
        self.isIgnored = isIgnored
        self.isAutoIgnored = isAutoIgnored
        self.hasNewUpdate = hasNewUpdate
        self.onToggle = onToggle
        self.onToggleIgnore = onToggleIgnore
        self._isExpanded = State(initialValue: defaultExpanded)
    }

    private static let metaRowHeight: CGFloat = 20

    private var showsNewUpdate: Bool { hasNewUpdate && !isExpanded }
    private var quietColor: Color { showsNewUpdate ? Color(nsColor: .rowSecondary) : .secondary }

    private var ignoreTitle: String { isIgnored ? "Stop Ignoring" : "Ignore" }
    private var ignoreIcon: String { isIgnored ? "eye" : "eye.slash" }
    private var ignoreHelp: String { isIgnored ? "Count this incident again" : "Ignore until it's resolved or its status gets worse" }

    private func toggleExpanded() {
        withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.15)) { isExpanded.toggle() }
        onToggle()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 0) {
                // Tappable header row
                Button(action: toggleExpanded) {
                    HStack(alignment: .top, spacing: 6) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(.caption2)
                            .foregroundStyle(isIgnored ? quietColor : Color(nsColor: incident.impact.color))
                            .padding(.top, 2)
                        // Non-breaking hyphens keep "me-central-1" on one line.
                        Text(incident.name.replacingOccurrences(of: "-", with: "\u{2011}"))
                            .font(.caption)
                            .fontWeight(.medium)
                            .foregroundStyle(isIgnored ? quietColor : .primary)
                            .lineLimit(isExpanded ? nil : 2)
                            .multilineTextAlignment(.leading)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        HStack(spacing: 6) {
                            Text(incident.status.capitalized)
                                .font(.caption2)
                                .foregroundStyle(quietColor)
                            Image(systemName: "chevron.down")
                                .font(.system(size: 9, weight: .semibold))
                                .foregroundStyle(quietColor)
                                .rotationEffect(.degrees(isExpanded ? 0 : -90))
                        }
                        .padding(.top, 1)
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 4)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityValue(showsNewUpdate ? "New update" : "")
                // Outside the button, so its focus ring clears the panel's edges.
                .padding(.horizontal, 4)
                .padding(.top, 4)

                // Meta row: latest update time, and the Ignore control
                HStack(alignment: .center, spacing: 6) {
                    // Keeps the time aligned under the title text.
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.caption2)
                        .hidden()
                    if showsNewUpdate { NewUpdateLabel(count: 1) }
                    if let date = incident.latestUpdateDate {
                        // Expanded, the timeline's first entry shows this
                        // same time, so the meta row counts updates instead.
                        if isExpanded && !incident.updates.isEmpty {
                            Text((isAutoIgnored ? "Auto-ignored · " : "")
                                 + (incident.updates.count == 1 ? "1 update" : "\(incident.updates.count) updates"))
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        } else if isAutoIgnored {
                            Text("Auto-ignored, no AWS update since \(incidentDay(date))")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        } else {
                            // Takes what the rest of the row leaves, and drops
                            // the elapsed time before it would wrap.
                            ViewThatFits(in: .horizontal) {
                                IncidentTimestampText(date: date, color: quietColor)
                                IncidentTimestampText(date: date, color: quietColor, showsElapsed: false)
                            }
                            .layoutPriority(1)
                        }
                    }
                    Spacer(minLength: 8)
                    if let onToggleIgnore {
                        Button(action: onToggleIgnore) {
                            HStack(spacing: 6) {
                                Image(systemName: ignoreIcon)
                                Text(ignoreTitle)
                            }
                            .font(.caption2)
                            .foregroundStyle(quietColor)
                            .fixedSize()
                            .frame(minHeight: Self.metaRowHeight)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("\(ignoreTitle), \(incident.name)")
                        .help(ignoreHelp)
                        .accessibilityIdentifier(isIgnored ? "incident-stop-ignoring" : "incident-ignore")
                    }
                }
                .frame(minHeight: Self.metaRowHeight)
                .padding(.horizontal, 16)
                .padding(.bottom, 4)
            }
            .contentShape(Rectangle())
            .onTapGesture(perform: toggleExpanded)
            .background(isHovered ? Color(nsColor: .quaternarySystemFill) : .clear)
            .onHover { isHovered = $0 }

            // Expanded body: timeline if present, else latestUpdate
            if isExpanded {
                VStack(alignment: .leading, spacing: 8) {
                    if !incident.updates.isEmpty {
                        ForEach(incident.updates) { update in
                            HStack(alignment: .top, spacing: 6) {
                                Circle()
                                    .fill(Color.secondary.opacity(0.4))
                                    .frame(width: 4, height: 4)
                                    .padding(.top, 5)
                                VStack(alignment: .leading, spacing: 2) {
                                    HStack(spacing: 4) {
                                        Text(update.status.capitalized)
                                            .font(.caption2)
                                            .fontWeight(.medium)
                                            .foregroundStyle(isIgnored ? .secondary : .primary)
                                        if let date = update.createdAt {
                                            IncidentTimestampText(date: date)
                                        }
                                    }
                                    Text(update.body)
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                        .fixedSize(horizontal: false, vertical: true)
                                }
                            }
                        }
                    } else if let update = incident.latestUpdate {
                        Text(update)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                // Aligns text with the title; a timeline's bullets hang to the left.
                .padding(.leading, incident.updates.isEmpty ? 34 : 28)
                .padding(.trailing, 16)
                .padding(.bottom, 10)
                .transition(.opacity)
            }
        }
        .contextMenu {
            if let onToggleIgnore {
                Button(action: onToggleIgnore) { Label(ignoreTitle, systemImage: ignoreIcon) }
            }
        }
        .accessibilityActions {
            if let onToggleIgnore { Button(ignoreTitle, action: onToggleIgnore) }
        }
    }
}

/// Marks an ignored incident that changed. VoiceOver reads it from the control
/// it sits beside.
private struct NewUpdateLabel: View {
    let count: Int

    var body: some View {
        HStack(spacing: 6) {
            Circle()
                .fill(Color(nsColor: .systemBlue))
                .frame(width: 6, height: 6)
            Text(count == 1 ? "New update" : "New updates")
                .font(.caption2)
                .fontWeight(.medium)
                .foregroundStyle(Color.primary)
        }
        .fixedSize()
        .accessibilityHidden(true)
    }
}

/// Opens and closes the list of ignored incidents.
private struct IgnoredHeader: View {
    let count: Int
    let newCount: Int
    @Binding var isOpen: Bool
    @State private var isHovered = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var showsNewUpdate: Bool { newCount > 0 && !isOpen }

    var body: some View {
        Button {
            withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.15)) { isOpen.toggle() }
        } label: {
            HStack(spacing: 6) {
                Text("Ignored Incidents (\(count))")
                    .font(.caption2)
                    .textCase(.uppercase)
                if showsNewUpdate { NewUpdateLabel(count: newCount) }
                Spacer()
                Image(systemName: "chevron.down")
                    .font(.system(size: 9, weight: .semibold))
                    .rotationEffect(.degrees(isOpen ? 0 : -90))
            }
            .foregroundStyle(showsNewUpdate ? Color(nsColor: .rowSecondary) : .secondary)
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        // Outside the button, so its focus ring clears the panel's edges.
        .padding(.horizontal, 4)
        .background(isHovered ? Color(nsColor: .quaternarySystemFill) : .clear)
        .onHover { isHovered = $0 }
        .accessibilityLabel("Ignored Incidents, \(count)")
        .accessibilityValue(isOpen ? "Expanded" : !showsNewUpdate ? "Collapsed" : newCount == 1 ? "Collapsed, new update" : "Collapsed, new updates")
        .accessibilityIdentifier("ignored-incidents")
    }
}

private struct IncidentTimestampText: View {
    let date: Date
    var color = Color.secondary
    var showsElapsed = true

    var body: some View {
        TimelineView(.periodic(from: .now, by: 30)) { context in
            Text(incidentTimestamp(date, now: context.date, showsElapsed: showsElapsed))
                .font(.caption2)
                .foregroundStyle(color)
        }
    }
}

/// "Sep 15", with the year when it isn't this one.
func incidentDay(_ date: Date, now: Date = Date(), calendar: Calendar = .current, locale: Locale = .current) -> String {
    let isThisYear = calendar.isDate(date, equalTo: now, toGranularity: .year)
    return formatted(date, isThisYear ? "MMMd" : "yMMMd", calendar: calendar, locale: locale)
}

private func formatted(_ date: Date, _ template: String, calendar: Calendar, locale: Locale) -> String {
    let formatter = DateFormatter()
    formatter.calendar = calendar
    formatter.timeZone = calendar.timeZone
    formatter.locale = locale
    formatter.setLocalizedDateFormatFromTemplate(template)
    return formatter.string(from: date)
}

/// Clock time plus elapsed time, so a long-running incident shows when each
/// update was posted: "9:20 AM (10 min ago)" today, "Dec 17 at 9:20 AM (2d ago)"
/// earlier this year, and with the year before that. A planned start is still
/// ahead, so it has no elapsed time.
func incidentTimestamp(_ date: Date, now: Date = Date(), showsElapsed: Bool = true, calendar: Calendar = .current, locale: Locale = .current) -> String {
    let template: String
    if calendar.isDate(date, inSameDayAs: now) {
        template = "jmm"
    } else if calendar.isDate(date, equalTo: now, toGranularity: .year) {
        template = "MMMdjmm"
    } else {
        template = "yMMMdjmm"
    }
    let clock = formatted(date, template, calendar: calendar, locale: locale)
    // Under a minute ahead is clock skew, not a plan.
    guard showsElapsed, date.timeIntervalSince(now) < 60 else { return clock }
    return "\(clock) (\(coarseTimeAgo(date, now: now)))"
}
