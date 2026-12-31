import SwiftUI
import OSLog

private let logger = Logger(subsystem: Bundle.main.bundleIdentifier ?? "StatusMonitor", category: "ui")

extension Notification.Name {
    static let deepLinkToProvider = Notification.Name("DeepLinkToProvider")
    #if DEBUG
    static let simulateStatus = Notification.Name("SimulateStatus")
    #endif
}

enum DashboardSort: String {
    case severity, alphabetical
}

struct DashboardView: View {
    @AppStorage(HistorySettings.stripKey) private var showHistoryStrip = HistorySettings.stripDefault
    @AppStorage(HistorySettings.incidentFreeKey) private var showIncidentFree = HistorySettings.incidentFreeDefault
    @Environment(StatusManager.self) var manager
    @Environment(CatalogStore.self) var catalogStore
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    var onOpenSettings: ((SettingsTab) -> Void)?
    var onSearchCatalog: ((String) -> Void)?
    /// Hides each service's history bars until the panel first shows them, then
    /// draws them in. Leave it off outside the panel, where nothing would draw them.
    var drawsHistoryIn = false
    @State private var selectedProviderId: UUID?
    @State private var searchText = ""
    @State private var showIssuesOnly = false
    /// The catalog rows as they were before the first add. They stay in place
    /// until the text changes or the panel closes, so that the next click can't
    /// land on another service.
    @State private var heldMatches: [CatalogEntry]?
    @State private var motion = PanelMotion()
    /// The services removed since the panel opened.
    @State private var removedIds: Set<UUID> = []
    @AppStorage("dashboardSort") private var sortOrder: DashboardSort = .severity

    /// Most catalog matches to list while filtering; enough to find a service
    /// without pushing the monitored matches out of view.
    private static let catalogMatchLimit = 8

    /// Building every row of a longer list takes too long on each status update.
    private static let shortList = 20

    private var query: String {
        searchText.trimmingCharacters(in: .whitespaces)
    }

    private func needsAttention(_ snapshot: ProviderSnapshot) -> Bool {
        snapshot.overallStatus != .operational || snapshot.error != nil
    }

    private var filteredSnapshots: [ProviderSnapshot] {
        var result = manager.snapshots
        if !query.isEmpty {
            let lookup = providersById
            result = result.filter {
                $0.name.localizedCaseInsensitiveContains(query) || lookup[$0.id]?.awsScope?.matches(query) == true
            }
        }
        if showIssuesOnly {
            result = result.filter(needsAttention)
        }
        if let heldMatches {
            let held = Set(heldMatches.map(\.id)), lookup = providersById
            result = result.filter { snapshot in
                lookup[snapshot.id]?.catalogEntryId.map { !held.contains($0) } ?? true
            }
        }
        return result
    }

    /// Catalog services matching the filter text that were not monitored when it
    /// was typed, and the monitored entry that covers some of the matches.
    private var catalogMatches: (entries: [CatalogEntry], covering: Provider?) {
        guard !query.isEmpty else { return ([], nil) }
        let found = catalogStore.catalog.search(query).map { (entry: $0, provider: Provider(from: $0)) }
        let covering = manager.providers.first { monitored in found.contains { monitored.covers($0.provider) } }
        if let heldMatches { return (heldMatches, covering) }
        let monitored = Set(manager.providers.compactMap(\.catalogEntryId))
        let entries = found.lazy
            .filter { entry, candidate in
                !monitored.contains(entry.id)
                    && !manager.providers.contains { $0.watchesSameFeed(as: candidate) || $0.covers(candidate) }
            }
            .prefix(Self.catalogMatchLimit).map(\.entry)
        return (Array(entries), covering)
    }

    private var isListShown: Bool { motion.isPanelOpen && selectedSnapshot == nil }

    /// With only issues listed, a new one has no earlier place to move from.
    private var rowsWait: Bool { isListShown && !showIssuesOnly && sortOrder == .severity }

    private var isLongList: Bool { manager.snapshots.count > Self.shortList }

    private var rowsSlide: Bool {
        guard !reduceMotion else { return false }
        // Before macOS 27 a lazy stack ignores `zIndex`, so a row that slides up
        // would pass under the others and be out of sight.
        if #available(macOS 27, *) { return true }
        return !isLongList
    }

    private var statuses: [UUID: ComponentStatus] {
        Dictionary(uniqueKeysWithValues: manager.snapshots.map { ($0.id, $0.overallStatus) })
    }

    private var stripsToDraw: Set<UUID> {
        guard drawsHistoryIn, isListShown, showHistoryStrip else { return [] }
        return Set(manager.snapshots.map(\.id).filter { !motion.drawnStrips.contains($0) && manager.history(for: $0) != nil })
    }

    private var selectedSnapshot: ProviderSnapshot? {
        guard let id = selectedProviderId else { return nil }
        return manager.snapshots.first(where: { $0.id == id })
    }

    var body: some View {
        Group {
            if let snapshot = selectedSnapshot {
                let provider = manager.providers.first(where: { $0.id == snapshot.id })
                ServiceDetailView(
                    snapshot: snapshot,
                    catalogId: provider?.catalogEntryId,
                    statusPageURL: provider?.externalURL,
                    canReport: snapshot.error?.suggestsWrongEntry(
                        othersWorking: manager.snapshots.contains { $0.id != snapshot.id && $0.error == nil }
                    ) ?? false,
                    awsBoard: provider?.awsScope.map {
                        AWSServiceBoard(scope: $0, snapshot: snapshot, list: manager.awsServices.list, affected: manager.awsServices.affected)
                    },
                    onIgnoreIncident: { manager.ignoreIncident($0, for: snapshot.id) },
                    onStopIgnoringIncident: { manager.stopIgnoringIncident($0, for: snapshot.id) },
                    onSeeUpdates: { manager.markUpdatesSeen($0, for: snapshot.id) },
                    onBack: {
                        withAnimation(.easeInOut(duration: 0.2)) {
                            selectedProviderId = nil
                        }
                    }
                )
                .transition(reduceMotion ? .opacity : .move(edge: .trailing))
            } else {
                dashboardContent
                    // Without this, the footer's `ViewThatFits` text shows at its final place at once.
                    .geometryGroup()
                    .transition(reduceMotion ? .opacity : .move(edge: .leading))
            }
        }
        .frame(width: 420, height: 520)
        .background(Color(nsColor: .windowBackgroundColor))
        .onChange(of: query) { heldMatches = nil }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.willCloseNotification)) { note in
            if note.object is FloatingPanel {
                removedIds = []
                heldMatches = nil
                motion.isPanelOpen = false
                // An open Settings window still offers Undo.
                if !NSApp.windows.contains(where: { $0.identifier == .settings && ($0.isVisible || $0.isMiniaturized) }) {
                    manager.forgetCatalogRemovals()
                }
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)) { note in
            if note.object is FloatingPanel { motion.isPanelOpen = true }
        }
        .onChange(of: statuses, initial: true) { _, new in motion.follow(new, waits: rowsWait, slides: rowsSlide) }
        .onChange(of: rowsWait) { _, waits in motion.follow(statuses, waits: waits, slides: rowsSlide) }
        .onChange(of: isListShown ? manager.allClear : nil) { _, recovery in
            if let recovery { motion.playAllClear(for: recovery, animated: !reduceMotion) }
        }
        .onChange(of: stripsToDraw) { _, ids in motion.drawStrips(ids) }
        .onReceive(NotificationCenter.default.publisher(for: .deepLinkToProvider)) { notification in
            if let id = notification.userInfo?["providerId"] as? UUID {
                withAnimation(.easeInOut(duration: 0.2)) {
                    selectedProviderId = id
                }
            }
        }
    }

    // MARK: - Dashboard Content

    @ViewBuilder
    private var dashboardContent: some View {
        VStack(spacing: 0) {
            header

            searchField
                .padding(.horizontal, 16)
                .padding(.bottom, 8)

            Divider()

            // Content
            if manager.providers.isEmpty && query.isEmpty {
                OnboardingPicker(
                    onBrowse: { onOpenSettings?(.catalog) },
                    onSuggest: { NSWorkspace.shared.open(ServiceRequest.url()) }
                )
            } else if !manager.providers.isEmpty && manager.snapshots.isEmpty && query.isEmpty {
                VStack(spacing: 8) {
                    ProgressView()
                    Text("Loading status pages...")
                        .font(.caption)
                        .foregroundStyle(.secondaryText)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                serviceList
            }

            // Onboarding has its own bottom bar.
            if !(manager.providers.isEmpty && query.isEmpty) {
                Divider()
                footer
            } else if let provider = lastRemoved {
                Divider()
                HStack(spacing: 6) {
                    Spacer()
                    undoRemoval(of: provider)
                }
                .modifier(FooterBar())
            }
        }
    }

    // MARK: - Header

    private var header: some View {
        HStack(spacing: 8) {
            Text("Nazar")
                .font(.headline)

            Spacer()

            HoverButton(
                icon: showIssuesOnly ? "exclamationmark.triangle.fill" : "exclamationmark.triangle",
                fontSize: 13,
                isActive: showIssuesOnly,
                activeColor: Color(nsColor: ComponentStatus.partialOutage.color),
                help: showIssuesOnly ? "Show all services" : "Show issues only"
            ) {
                showIssuesOnly.toggle()
            }

            sortMenu

            moreMenu
        }
        .padding(.horizontal, 16)
        .padding(.top, 12)
        .padding(.bottom, 10)
    }

    private var sortMenu: some View {
        Menu {
            Picker("Sort", selection: $sortOrder) {
                Label("Status (Issues First)", systemImage: "square.stack").tag(DashboardSort.severity)
                Label("Name (A–Z)", systemImage: "textformat").tag(DashboardSort.alphabetical)
            }
            .pickerStyle(.inline)
            .labelsHidden()
        } label: {
            Image(systemName: "arrow.up.arrow.down")
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(.secondaryText)
                .frame(width: 24, height: 24)
                .contentShape(Rectangle())
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .fixedSize()
        .help(sortOrder == .severity ? "Sorted by status, issues first" : "Sorted by name (A–Z)")
        .accessibilityLabel("Sort")
    }

    private var moreMenu: some View {
        Menu {
            Button("Refresh Now") {
                logger.info("Manual refresh triggered")
                manager.refreshNow()
            }
            .keyboardShortcut("r")
            .disabled(manager.isRefreshing)

            Divider()

            Button("Add Custom Status Page…") { onOpenSettings?(.services) }
            Button("Browse Catalog") { onOpenSettings?(.catalog) }
            Button("Suggest a Service…") { NSWorkspace.shared.open(ServiceRequest.url()) }
            Button("Report Wrong Service Info…") { NSWorkspace.shared.open(ServiceProblem.url()) }

            Divider()

            Button("Settings…") {
                logger.info("Opening Settings window")
                onOpenSettings?(.services)
            }
            #if !MAS
            CheckForUpdatesButton()
            #endif
            Button("Send Feedback…") { onOpenSettings?(.feedback) }

            Divider()

            Button("Quit Nazar") { NSApp.terminate(nil) }
        } label: {
            Image(systemName: "gearshape")
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(.secondaryText)
                .frame(width: 24, height: 24)
                .contentShape(Rectangle())
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .fixedSize()
        .help("Settings and more")
        .accessibilityLabel("Settings and more")
    }

    // MARK: - Search

    private var searchField: some View {
        SearchField(prompt: "Filter or add a service…", text: $searchText, identifier: "dashboard-filter")
    }

    // MARK: - Footer

    private var footer: some View {
        HStack(spacing: 6) {
            if let summary = manager.statusSummary {
                summaryLine(summary)
                    .layoutPriority(1)
            }
            Spacer()
            if let provider = lastRemoved {
                undoRemoval(of: provider)
            } else if let lastUpdate = manager.snapshots.compactMap(\.lastUpdated).max() {
                // Minute-resolution label (no seconds counter — the ticking
                // display was distracting). TimelineView re-renders every
                // 30s so the label stays fresh even if no poll lands.
                TimelineView(.periodic(from: .now, by: 30)) { context in
                    Text("Updated \(coarseTimeAgo(lastUpdate, now: context.date))")
                        .font(.caption2)
                        .foregroundStyle(.secondaryText)
                }
            }
        }
        .modifier(FooterBar())
    }

    private var lastRemoved: Provider? { manager.undoableRemovals.last { removedIds.contains($0.id) } }

    @ViewBuilder
    private func undoRemoval(of provider: Provider) -> some View {
        Text("Removed \(provider.name)")
            .font(.caption)
            .lineLimit(1)
            .help(provider.name)
        Button("Undo") {
            // The one removed before it takes this button's place.
            if !NSEvent.isRepeatedClick { manager.undoRemoving(provider.id) }
        }
        .controlSize(.small)
        .layoutPriority(1)
        .accessibilityLabel("Undo removing \(provider.name)")
    }

    @ViewBuilder
    private func summaryLine(_ summary: StatusSummary) -> some View {
        let textColor = Self.summaryTextColor(summary.mark)
        switch summary.mark {
        // The symbols take the dot's width, so the text doesn't move.
        case .offline:
            Image(systemName: "wifi.slash")
                .font(.caption)
                .foregroundStyle(Color(nsColor: textColor))
                .frame(width: 8)
                .accessibilityHidden(true)
        case .muted:
            Image(systemName: "speaker.slash.fill")
                .font(.caption2)
                .foregroundStyle(Color(nsColor: textColor))
                .frame(width: 8)
                .accessibilityHidden(true)
        case .dot(let status):
            FooterMark(color: Color(nsColor: status.color), showsCheck: motion.isCheckShowing && status == .operational)
        }
        ViewThatFits(in: .horizontal) {
            Text(summary.text)
            Text(summary.shortText)
                .accessibilityLabel(summary.text)
        }
        .font(.caption)
        .lineLimit(1)
        .foregroundStyle(Color(nsColor: textColor))
    }

    private static func summaryTextColor(_ mark: StatusSummary.Mark) -> NSColor {
        switch mark {
        case .offline: return ComponentStatus.majorOutage.textColor
        case .muted, .dot(.operational): return .secondaryText
        case .dot(let status): return status.textColor
        }
    }

    // MARK: - Service List

    /// Built once per body invocation; cuts the per-row provider lookup from
    /// O(providers) to O(1). At 50+ providers the quadratic cost is visible.
    private var providersById: [UUID: Provider] {
        Dictionary(uniqueKeysWithValues: manager.providers.map { ($0.id, $0) })
    }

    private var sortedSnapshots: [ProviderSnapshot] {
        switch sortOrder {
        case .severity:
            return filteredSnapshots.sorted {
                let ranks = (motion.ranks[$0.id] ?? $0.overallStatus, motion.ranks[$1.id] ?? $1.overallStatus)
                if ranks.0 != ranks.1 { return ranks.0 > ranks.1 }
                return $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending
            }
        case .alphabetical:
            return filteredSnapshots.sorted {
                $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending
            }
        }
    }

    private var serviceList: some View {
        let lookup = providersById
        let snapshots = sortedSnapshots
        let (matches, covering) = catalogMatches

        return ScrollView {
            VStack(spacing: 0) {
                RowStack(isLazy: isLongList) {
                    ForEach(snapshots) { snapshot in
                        let provider = lookup[snapshot.id]
                        ProviderRowView(
                            snapshot: snapshot,
                            catalogId: provider?.catalogEntryId,
                            places: provider?.awsScope?.places(of: snapshot.activeIncidents) ?? [],
                            isMuted: provider?.isMuted ?? false,
                            statusPageURL: provider?.externalURL,
                            recoveredAt: manager.recentRecovery(for: snapshot.id),
                            historyDisplay: HistoryDisplay(history: manager.history(for: snapshot.id),
                                                           isLoading: snapshot.error == nil
                                                               && (provider.map { manager.historyStore.isLoading($0) } ?? false),
                                                           showStrip: showHistoryStrip, showPercent: showIncidentFree),
                            isStripDrawn: !drawsHistoryIn || reduceMotion || motion.drawnStrips.contains(snapshot.id),
                            onTap: {
                                withAnimation(.easeInOut(duration: 0.2)) {
                                    selectedProviderId = snapshot.id
                                }
                            },
                            onToggleMute: {
                                if let p = provider { manager.toggleMute(for: p) }
                            },
                            onRemove: {
                                guard let provider else { return }
                                manager.removeForUndo(provider)
                                removedIds.insert(provider.id)
                            },
                            onClearRecovery: {
                                manager.clearRecovery(for: snapshot.id)
                            }
                        )
                        // Moves the row as one piece. Without it, the new symbol and
                        // badge show at the row's final place while its name slides.
                        .geometryGroup()
                        .background(motion.lifted.isEmpty ? .clear : Color(nsColor: .windowBackgroundColor))
                        .onGeometryChange(for: Bool.self) { row in
                            row.bounds(of: .scrollView)?.intersects(CGRect(origin: .zero, size: row.size)) ?? true
                        } action: { isVisible in
                            if isVisible { motion.visibleRows.insert(snapshot.id) } else { motion.visibleRows.remove(snapshot.id) }
                        }
                        // The worst of the moving rows stays on top. Last, because the
                        // stack doesn't see `zIndex` through another modifier.
                        .zIndex(motion.lifted.contains(snapshot.id) ? 1 + Double(snapshot.overallStatus.severity) : 0)
                    }
                }

                if !query.isEmpty {
                    if snapshots.isEmpty {
                        // The rows below can hold a match that was added a moment ago.
                        let other = matches.contains { provider(for: $0) != nil } ? "other " : ""
                        Text(showIssuesOnly
                             ? "No \(other)services with issues match “\(query)”"
                             : "No \(other)monitored service matches “\(query)”")
                            .font(.caption)
                            .foregroundStyle(.secondaryText)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.horizontal, 16)
                            .padding(.vertical, 8)
                    }
                    if !matches.isEmpty {
                        SectionHeader(title: "Add from Catalog")
                        ForEach(matches) { entry in
                            catalogRow(for: entry, in: matches)
                        }
                    }
                    if let covering {
                        VStack(alignment: .leading, spacing: 4) {
                            Text("\(covering.name) includes every AWS area.")
                                .foregroundStyle(.secondaryText)
                            Button("Choose areas in Settings…") { onSearchCatalog?("aws") }
                                .buttonStyle(.plain)
                                .foregroundStyle(Color(nsColor: .accessibleLink))
                        }
                        .font(.caption)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 16)
                        .padding(.top, 8)
                    }
                    if matches.isEmpty && covering == nil {
                        Button {
                            NSWorkspace.shared.open(ServiceRequest.url(name: query))
                        } label: {
                            Label("Suggest “\(query)” for the catalog", systemImage: "plus.bubble")
                                .font(.caption)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .foregroundStyle(Color(nsColor: .accessibleLink))
                        .modifier(PointingHand())
                        .padding(.horizontal, 16)
                        .padding(.top, 8)
                    }
                    Button {
                        onOpenSettings?(.services)
                    } label: {
                        Label("Add a custom status page in Settings…", systemImage: "link.badge.plus")
                            .font(.caption)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(Color(nsColor: .accessibleLink))
                    .padding(.horizontal, 16)
                    .padding(.vertical, 8)
                } else if showIssuesOnly && snapshots.isEmpty {
                    Text("No issues right now.")
                        .font(.caption)
                        .foregroundStyle(.secondaryText)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 24)
                }
            }
            // Matches the 4pt inset of the row hover fill, so a hovered first
            // or last row doesn't touch the dividers above and below the list.
            .padding(.vertical, 4)
        }
    }
}

// MARK: - Catalog Rows

private extension DashboardView {
    func provider(for entry: CatalogEntry) -> Provider? {
        manager.providers.first { $0.catalogEntryId == entry.id }
    }

    func catalogRow(for entry: CatalogEntry, in matches: [CatalogEntry]) -> some View {
        let added = provider(for: entry)
        let phase: CatalogAddRow.Phase = if let added {
            .added(manager.snapshots.first { $0.id == added.id })
        } else if manager.providers.contains(where: { $0.covers(Provider(from: entry)) }) {
            .included
        } else {
            .available
        }
        return CatalogAddRow(
            name: entry.name,
            detail: entry.awsSummary(monitored: manager.providers, matching: query) ?? entry.category,
            phase: phase,
            onAdd: {
                guard manager.addProvider(Provider(from: entry)) else { return }
                heldMatches = matches
                logger.info("Added from dashboard: \(entry.name)")
            },
            onUndo: {
                guard let added else { return }
                manager.undoAdding(added)
                logger.info("Undid adding from dashboard: \(entry.name)")
            }
        )
    }
}

/// The services. A plain stack is too slow with a long list, and a lazy one
/// can't keep a moving row on top everywhere (see `rowsSlide`). Changing from one
/// to the other rebuilds the rows, so the catalog rows stay outside: adding a
/// service there can make the list long.
private struct RowStack<Content: View>: View {
    let isLazy: Bool
    @ViewBuilder let content: Content

    var body: some View {
        if isLazy {
            LazyVStack(spacing: 0) { content }
        } else {
            VStack(spacing: 0) { content }
        }
    }
}

// MARK: - Check for Updates

#if !MAS
/// The update check for the gear menu and Settings. The title changes once a
/// background check has found an update.
struct CheckForUpdatesButton: View {
    @Environment(Updater.self) private var updater

    var body: some View {
        Button(updater.menuItemTitle) {
            // The panel floats above Sparkle's window.
            NSApp.windows.first { $0 is FloatingPanel }?.close()
            updater.checkForUpdates()
        }
        .disabled(!updater.canCheckForUpdates)
    }
}
#endif

// MARK: - Service Request

/// The catalog request issue form, with the name and URL filled in when known.
enum ServiceRequest {
    static func url(name: String? = nil, statusURL: String? = nil) -> URL {
        var components = URLComponents(string: "https://github.com/moollaza/nazar/issues/new")!
        var items = [URLQueryItem(name: "template", value: "service_request.yml")]
        if let name, !name.isEmpty {
            items.append(URLQueryItem(name: "title", value: "[Service]: \(name)"))
            items.append(URLQueryItem(name: "service-name", value: name))
        }
        if let statusURL, !statusURL.isEmpty {
            items.append(URLQueryItem(name: "status-url", value: statusURL))
        }
        components.queryItems = items
        return components.url!
    }
}

/// The wrong-info issue form, with the service and app version filled in when known.
enum ServiceProblem {
    static func url(name: String? = nil, statusURL: URL? = nil) -> URL {
        var components = URLComponents(string: "https://github.com/moollaza/nazar/issues/new")!
        var items = [URLQueryItem(name: "template", value: "service_problem.yml")]
        if let name {
            items.append(URLQueryItem(name: "title", value: "[Catalog]: \(name)"))
            items.append(URLQueryItem(name: "service-name", value: name))
        }
        if let statusURL {
            items.append(URLQueryItem(name: "status-url", value: statusURL.absoluteString))
        }
        if let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String {
            items.append(URLQueryItem(name: "app-version", value: version))
        }
        components.queryItems = items
        return components.url!
    }
}

// MARK: - Onboarding

/// Shown while nothing is monitored: services matched from installed apps
/// (pre-checked) plus a few popular ones, added in one step.
struct OnboardingPicker: View {
    @Environment(StatusManager.self) var manager
    @Environment(CatalogStore.self) var catalogStore
    var onBrowse: () -> Void
    var onSuggest: () -> Void
    @State private var appMatches: [CatalogEntry] = []
    @State private var selected: Set<String> = []
    @State private var scanned = false

    private static let popularIds = ["openai", "anthropic", "aws", "cloudflare", "github", "vercel", "stripe"]

    private var popular: [CatalogEntry] {
        let matched = Set(appMatches.map(\.id))
        let byId = Dictionary(catalogStore.catalog.entries.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let entries = Self.popularIds.filter { !matched.contains($0) }.compactMap { byId[$0] }
        return Array(entries.prefix(appMatches.isEmpty ? 6 : 2))
    }

    /// Catalog size rounded down to the hundred, e.g. "1,800+".
    private var catalogSize: String {
        "\((catalogStore.catalog.entries.count / 100 * 100).formatted())+"
    }

    var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    welcome
                    if !appMatches.isEmpty {
                        sectionHeader("Found \(appMatches.count) on your Mac", note: "stays on this Mac") {
                            selectAllButton
                        }
                        ForEach(appMatches) { row(for: $0) }
                    }
                    if scanned {
                        sectionHeader("Popular", note: appMatches.isEmpty ? "no matches in your apps" : nil) {
                            EmptyView()
                        }
                        ForEach(popular) { row(for: $0) }
                    }
                    Button(action: onBrowse) {
                        Text("Browse all \(catalogSize) services")
                            .frame(maxWidth: .infinity)
                    }
                    .controlSize(.large)
                    .accessibilityIdentifier("onboarding-browse")
                    .padding(.horizontal, 16)
                    .padding(.top, 10)
                    .padding(.bottom, 8)
                }
            }

            Divider()

            HStack {
                Button("Missing one? Suggest it", action: onSuggest)
                    .buttonStyle(.plain)
                    .font(.caption)
                    .foregroundStyle(Color(nsColor: .accessibleLink))
                    .modifier(PointingHand())
                Spacer()
                Button(watchTitle, action: watch)
                    .buttonStyle(.borderedProminent)
                    .disabled(selected.isEmpty)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 8)
        }
        .task {
            guard !scanned else { return }
            appMatches = catalogStore.catalog.suggestFromInstalledApps()
            selected = Set(appMatches.map(\.id))
            scanned = true
        }
    }

    private var watchTitle: String {
        switch selected.count {
        case 0: return "Watch"
        case 1: return "Watch 1 Service"
        default: return "Watch \(selected.count) Services"
        }
    }

    private var selectAllButton: some View {
        let ids = Set(appMatches.map(\.id))
        let allOn = ids.isSubset(of: selected)
        return Button(allOn ? "Select None" : "Select All") {
            if allOn { selected.subtract(ids) } else { selected.formUnion(ids) }
        }
        .buttonStyle(.plain)
        .font(.caption)
        .foregroundStyle(Color(nsColor: .accessibleLink))
    }

    private var welcome: some View {
        HStack(spacing: 12) {
            Image(nsImage: NSApp.applicationIconImage)
                .resizable()
                .frame(width: 36, height: 36)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text("Welcome to Nazar")
                    .font(.headline)
                Text("Pick what you rely on. Nazar flags outages in your menu bar.")
                    .font(.caption)
                    .foregroundStyle(.secondaryText)
            }
        }
        .padding(.horizontal, 16)
        .padding(.top, 10)
        .padding(.bottom, 4)
    }

    private func sectionHeader<Trailing: View>(
        _ title: String, note: String?, @ViewBuilder trailing: () -> Trailing
    ) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 4) {
            Text(title)
                .font(.caption)
                .foregroundStyle(.secondaryText)
                .accessibilityAddTraits(.isHeader)
            if let note {
                Text("· \(note)")
                    .font(.caption)
                    .foregroundStyle(.secondaryText)
            }
            Spacer()
            trailing()
        }
        .padding(.horizontal, 16)
        .padding(.top, 10)
        .padding(.bottom, 4)
    }

    private func row(for entry: CatalogEntry) -> some View {
        let isOn = Binding(
            get: { selected.contains(entry.id) },
            set: { if $0 { selected.insert(entry.id) } else { selected.remove(entry.id) } }
        )
        return Toggle(isOn: isOn) {
            HStack(spacing: 10) {
                Text(entry.name)
                    .lineLimit(1)
                Spacer()
                Text(entry.category)
                    .font(.caption)
                    .foregroundStyle(.secondaryText)
                    .lineLimit(1)
            }
            .frame(height: 20)
            .contentShape(Rectangle())
        }
        .toggleStyle(.checkbox)
        .accessibilityLabel(entry.name)
        .padding(.horizontal, 16)
        .padding(.vertical, 4)
        .modifier(CheckboxRow(isOn: isOn, inset: 4))
    }

    private func watch() {
        let chosen = (appMatches + popular).filter { selected.contains($0.id) }
        for entry in chosen {
            _ = manager.addProvider(Provider(from: entry))
        }
        logger.info("Onboarding added \(chosen.count) services")
    }
}

// MARK: - Footer Bar

/// A fixed height, so the list doesn't move when Undo appears.
private struct FooterBar: ViewModifier {
    func body(content: Content) -> some View {
        content
            .padding(.horizontal, 16)
            .frame(height: 29)
    }
}

extension NSEvent {
    /// True for the second click of a double-click, which would reverse the first
    /// where one button replaces another.
    /// The last event can be an old one, because VoiceOver presses without any.
    static var isRepeatedClick: Bool {
        guard let event = NSApp.currentEvent, event.type == .leftMouseUp, event.clickCount > 1 else { return false }
        return ProcessInfo.processInfo.systemUptime - event.timestamp < doubleClickInterval
    }
}

// MARK: - Section Header

struct SectionHeader: View {
    let title: String

    var body: some View {
        HStack {
            Text(title)
                .font(.caption)
            Spacer()
        }
        .foregroundStyle(.secondaryText)
        .padding(.horizontal, 16)
        .padding(.top, 10)
        .padding(.bottom, 4)
        .accessibilityAddTraits(.isHeader)
    }
}

// MARK: - Row Highlight

/// Marks the row under the pointer where a click adds a service. Rows that
/// open something turn grey instead.
struct RowHighlight: View {
    var base = Color.clear
    let inset: CGFloat

    var body: some View {
        RoundedRectangle(cornerRadius: 6)
            // At 20%, small text with a yellow accent in dark mode is under 4.5:1.
            .fill(Color.accentColor.opacity(0.15))
            .background(base, in: RoundedRectangle(cornerRadius: 6))
            .padding(.horizontal, inset)
    }
}

// MARK: - Checkbox Row

/// Makes a whole row act as the checkbox in it. The clicks that the checkbox
/// and its label don't take toggle it too, and the row under the pointer is
/// highlighted.
struct CheckboxRow: ViewModifier {
    @Binding var isOn: Bool
    /// Drawn under the highlight, to cover a list's stripe.
    var base = Color.clear
    /// Space between the row's sides and the highlight. Negative reaches past them.
    let inset: CGFloat
    @Environment(\.isEnabled) private var isEnabled
    @State private var isHovered = false

    func body(content: Content) -> some View {
        content
            // Behind the checkbox, so one click can't toggle twice.
            .background {
                Color.clear
                    .contentShape(Rectangle())
                    .onTapGesture { isOn.toggle() }
                    .accessibilityHidden(true)
            }
            .background {
                if isHovered && isEnabled {
                    RowHighlight(base: base, inset: inset)
                }
            }
            .onHover { isHovered = $0 }
            .modifier(PointingHand(isOn: isEnabled))
    }
}

// MARK: - Catalog Add Row

struct CatalogAddRow: View {
    enum Phase {
        case available
        /// Nil until the service's first check ends.
        case added(ProviderSnapshot?)
        /// Another monitored entry covers this one.
        case included
    }

    let name: String
    let detail: String
    let phase: Phase
    let onAdd: () -> Void
    let onUndo: () -> Void
    @State private var isHovered = false

    private var isAvailable: Bool {
        if case .available = phase { return true }
        return false
    }

    var body: some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 0) {
                Text(name)
                    .font(.system(.body, weight: .medium))
                    .foregroundStyle(nameColor)
                    .lineLimit(1)
                secondLine
                    .font(.caption)
                    .foregroundStyle(.secondaryText)
                    .lineLimit(1)
            }
            // Clicks on the text go to the tap area behind it.
            .allowsHitTesting(false)
            Spacer()
            button
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 6)
        // Behind the button, so one click can't add twice.
        .background {
            if isAvailable {
                Color.clear
                    .contentShape(Rectangle())
                    .onTapGesture { if !NSEvent.isRepeatedClick { onAdd() } }
                    .accessibilityHidden(true)
            }
        }
        .background {
            if isAvailable && isHovered { RowHighlight(inset: 4) }
        }
        .onHover { isHovered = $0 }
        .modifier(PointingHand(isOn: isAvailable))
        .accessibilityElement(children: .combine)
        .accessibilityLabel(accessibilityLabel)
        // After the combining, or VoiceOver gets the name once per part of the row.
        .help(name)
        // After the tooltip, which sets the hint too.
        .accessibilityHint(accessibilityHint)
    }

    private var nameColor: Color {
        if case .included = phase { return .secondaryText }
        return .primary
    }

    @ViewBuilder
    private var secondLine: some View {
        if case .added(let snapshot) = phase {
            HStack(spacing: 4) {
                Text("Added")
                if let snapshot {
                    let status = snapshot.shownStatus
                    Text("·")
                    Image(systemName: status.symbolName)
                        .font(.system(size: 9))
                        .foregroundStyle(Color(nsColor: status.color))
                    Text(snapshot.shownStatusLabel)
                        .foregroundStyle(status == .operational ? .secondaryText : Color(nsColor: status.badgeColors.text))
                }
            }
        } else {
            Text(detail)
        }
    }

    /// One button for both actions, so it keeps the keyboard focus.
    @ViewBuilder
    private var button: some View {
        if case .included = phase {
            EmptyView()
        } else {
            Button {
                guard !NSEvent.isRepeatedClick else { return }
                if isAvailable { onAdd() } else { onUndo() }
            } label: {
                Group {
                    if isAvailable { Label("Add", systemImage: "plus") } else { Text("Undo") }
                }
                .font(.caption.weight(.semibold))
            }
            .controlSize(.small)
            .buttonStyle(.bordered)
        }
    }

    private var accessibilityHint: String {
        if case .added = phase { return "Undoes adding \(name)" }
        return ""
    }

    private var accessibilityLabel: String {
        switch phase {
        case .available: return "Add \(name), \(detail)"
        case .added(let snapshot): return [name, "Added", snapshot?.shownStatusLabel].compactMap(\.self).joined(separator: ", ")
        case .included: return "\(name), \(detail)"
        }
    }
}

// MARK: - Provider Row

struct ProviderRowView: View {
    let snapshot: ProviderSnapshot
    var catalogId: String? = nil
    /// Where the open incidents are, longest wording first. Empty when the
    /// service has no regions.
    var places: [String] = []
    var isMuted: Bool = false
    var statusPageURL: URL? = nil
    /// Set while the Recovered badge should show (see StatusManager.recentRecovery).
    var recoveredAt: Date? = nil
    var historyDisplay: HistoryDisplay = .hidden
    var isStripDrawn = true
    let onTap: () -> Void
    var onToggleMute: (() -> Void)?
    var onRemove: (() -> Void)?
    var onClearRecovery: (() -> Void)?
    @State private var isHovered = false
    @State private var isPressed = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var openableURL: URL? {
        guard let url = statusPageURL, url.scheme?.lowercased() == "https" else { return nil }
        return url
    }

    enum RowStatus {
        case unavailable
        case recovered(Date)
        case operational
        case issue(ComponentStatus)
    }

    private var rowStatus: RowStatus {
        if snapshot.error != nil { return .unavailable }
        if snapshot.overallStatus == .operational {
            if let recoveredAt { return .recovered(recoveredAt) }
            return .operational
        }
        return .issue(snapshot.overallStatus)
    }

    private var statusLabel: String {
        switch rowStatus {
        case .unavailable: return snapshot.shownStatusLabel
        case .recovered(let date): return "Recovered \(coarseTimeAgo(date))"
        case .operational: return ComponentStatus.operational.label
        case .issue(let status): return status.label
        }
    }

    private var ignoredText: String {
        let count = snapshot.userIgnoredCount
        return count == 1 ? "1 incident ignored" : "\(count) incidents ignored"
    }

    private var isRecovered: Bool {
        if case .recovered = rowStatus { return true }
        return false
    }

    /// The regions with an issue, while the row shows one.
    private var shownPlaces: [String] {
        if case .issue = rowStatus { return places }
        return []
    }

    private var nameLine: some View {
        HStack(spacing: 6) {
            Text(snapshot.name)
                .font(.system(.body, weight: .medium))
                .lineLimit(1)
                .truncationMode(.tail)

            if let shortest = shownPlaces.last {
                ViewThatFits(in: .horizontal) {
                    ForEach(shownPlaces.dropLast(), id: \.self) { Text($0).fixedSize() }
                    Text(shortest).lineLimit(1)
                }
                .font(.caption2)
                .foregroundStyle(.secondaryText)
                .layoutPriority(-1)
            }

            if isMuted {
                Image(systemName: "speaker.slash.fill")
                    .font(.caption2)
                    .foregroundStyle(.secondaryText)
                    .help("Notifications muted")
            }

            if snapshot.userIgnoredCount > 0 {
                Text("\(snapshot.userIgnoredCount) ignored")
                    .font(.caption2)
                    .foregroundStyle(.secondaryText)
                    .fixedSize()
                    .help(ignoredText)
            }
        }
    }

    @ViewBuilder
    private var statusText: some View {
        switch rowStatus {
        case .unavailable:
            StatusBadge(label: snapshot.shownStatusLabel, status: .unknown)
        case .recovered(let date):
            // A tap gesture, not a Button: a Button inside the row stops
            // `.accessibilityElement(children: .combine)` from merging the
            // row into one element, so VoiceOver and UI tests lose its label.
            StatusBadge(label: "Recovered", status: .operational, isClearable: true)
                .onTapGesture { onClearRecovery?() }
                .help("Recovered \(coarseTimeAgo(date)). Click to clear.")
        case .operational:
            Text("Operational")
                .font(.system(size: 11))
                .foregroundStyle(.secondaryText)
                .fixedSize()
        case .issue(let status):
            StatusBadge(label: status.label, status: status)
        }
    }

    var body: some View {
        HStack(spacing: RowLayout.spacing) {
            StatusSymbol(status: snapshot.shownStatus)
                .frame(width: RowLayout.symbolWidth)

            HistoryNameColumn(display: historyDisplay, isStripDrawn: isStripDrawn) { nameLine }
                // Otherwise the spacer takes half the room and the text is cut.
                .layoutPriority(1)

            Spacer(minLength: 0)

            statusText
                // The old text goes at once, so the two never overlap.
                .id(isRecovered ? "Recovered" : statusLabel)
                .transition(.asymmetric(insertion: .opacity, removal: .identity))

            Image(systemName: "chevron.right")
                .font(.system(size: 9, weight: .medium))
                .foregroundStyle(.secondaryText)
        }
        .frame(height: RowLayout.height(for: historyDisplay))
        .padding(.horizontal, 16)
        .padding(.vertical, RowLayout.verticalPadding(for: historyDisplay))
        .background(
            RoundedRectangle(cornerRadius: 6)
                .fill(isPressed ? Color(nsColor: .selectedContentBackgroundColor).opacity(0.15)
                      : isHovered ? Color(nsColor: .quaternarySystemFill)
                      : Color.clear)
                .padding(.horizontal, 4)
        )
        .animation(reduceMotion ? nil : .easeInOut(duration: PanelMotion.slide), value: snapshot.shownStatus)
        .contentShape(Rectangle())
        .onTapGesture(perform: onTap)
        .simultaneousGesture(
            DragGesture(minimumDistance: 0)
                .onChanged { _ in isPressed = true }
                .onEnded { _ in isPressed = false }
        )
        .onHover { hovering in isHovered = hovering }
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(snapshot.name), \(statusLabel)\(shownPlaces.first.map { ", \($0)" } ?? "")\(isMuted ? ", muted" : "")\(snapshot.userIgnoredCount == 0 ? "" : ", \(ignoredText)")\(historyDisplay.accessibilityText)")
        .accessibilityHint("Double-click to view details")
        .accessibilityIdentifier("service-row-\(catalogId ?? snapshot.name)")
        .accessibilityAction(named: isMuted ? "Unmute" : "Mute") { onToggleMute?() }
        .accessibilityActions {
            if isRecovered {
                Button("Clear Recovered") { onClearRecovery?() }
            }
        }
        .contextMenu {
            Button {
                onTap()
            } label: {
                Label("View Details", systemImage: "info.circle")
            }
            if let url = openableURL {
                Button {
                    NSWorkspace.shared.open(url)
                } label: {
                    Label("Open Status Page", systemImage: "arrow.up.right.square")
                }
            }
            if let url = statusPageURL {
                Button {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(url.absoluteString, forType: .string)
                } label: {
                    Label("Copy Status Page URL", systemImage: "doc.on.doc")
                }
            }
            if catalogId != nil {
                Button {
                    NSWorkspace.shared.open(ServiceProblem.url(name: snapshot.name, statusURL: statusPageURL))
                } label: {
                    Label("Report Wrong Service Info…", systemImage: "exclamationmark.bubble")
                }
            }
            if isRecovered {
                Button {
                    onClearRecovery?()
                } label: {
                    Label("Clear Recovered", systemImage: "checkmark.circle")
                }
            }
            Divider()
            Button {
                onToggleMute?()
            } label: {
                Label(
                    isMuted ? "Unmute Notifications" : "Mute Notifications",
                    systemImage: isMuted ? "speaker.wave.2.fill" : "speaker.slash.fill"
                )
            }
            Divider()
            Button(role: .destructive) {
                onRemove?()
            } label: {
                Label("Remove \(snapshot.name)", systemImage: "trash")
            }
            #if DEBUG
            Divider()
            Button("Simulate Degraded") {
                // Dev mode: mutate snapshot status in memory
                NotificationCenter.default.post(name: .simulateStatus, object: nil,
                    userInfo: ["id": snapshot.id, "status": ComponentStatus.degradedPerformance])
            }
            Button("Simulate Major Outage") {
                NotificationCenter.default.post(name: .simulateStatus, object: nil,
                    userInfo: ["id": snapshot.id, "status": ComponentStatus.majorOutage])
            }
            Button("Reset to Operational") {
                NotificationCenter.default.post(name: .simulateStatus, object: nil,
                    userInfo: ["id": snapshot.id, "status": ComponentStatus.operational])
            }
            #endif
        }
    }
}

// MARK: - Status Symbol

/// The menu bar icon's symbol for a status, in the status color.
struct StatusSymbol: View {
    let status: ComponentStatus
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    /// Symbols that share a circle keep it and change only their mark. The
    /// others swap without a moment where the place is empty.
    private static var morph: ContentTransition {
        if #available(macOS 15, *) {
            return .symbolEffect(.replace.magic(fallback: .offUp))
        }
        return .symbolEffect(.replace.offUp)
    }

    var body: some View {
        Image(systemName: status.symbolName)
            .contentTransition(reduceMotion ? .identity : Self.morph)
            // The wrench is wider than the other symbols.
            .font(.system(size: status == .underMaintenance ? 12 : 13))
            .foregroundStyle(Color(nsColor: status.color))
            // The name's line height, so no symbol makes the detail header taller.
            .frame(height: 16)
            .animation(reduceMotion ? nil : .easeInOut(duration: PanelMotion.slide), value: status)
            .accessibilityHidden(true)
    }
}

// MARK: - Status Badge

struct StatusBadge: View {
    let label: String
    let status: ComponentStatus
    /// Adds an x, for a badge that a click clears.
    var isClearable = false

    var body: some View {
        let palette = status.badgeColors
        HStack(spacing: 4) {
            Text(label)
            if isClearable {
                Image(systemName: "xmark").font(.system(size: 8, weight: .bold))
            }
        }
        .font(.system(size: 11, weight: .semibold))
        .fixedSize()
        .foregroundColor(Color(nsColor: palette.text))
        .padding(.horizontal, 10)
        .padding(.vertical, 4)
        .background(Color(nsColor: palette.background))
        .clipShape(Capsule())
    }
}

// MARK: - Hover Button

struct HoverButton: View {
    let icon: String
    let fontSize: CGFloat
    let isActive: Bool
    let activeColor: Color
    let help: String
    let action: () -> Void
    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.system(size: fontSize, weight: .medium))
                .foregroundStyle(isActive ? activeColor : .secondaryText)
                .frame(width: 24, height: 24)
                .background(
                    RoundedRectangle(cornerRadius: 4)
                        .fill(isActive ? activeColor.opacity(0.18)
                              : isHovered ? Color(nsColor: .quaternarySystemFill)
                              : .clear)
                )
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
        .help(help)
        .accessibilityLabel(help)
        .accessibilityAddTraits(isActive ? .isSelected : [])
    }
}

// MARK: - Time helpers

/// Minute-resolution "time ago" label. Avoids showing a ticking seconds
/// counter for fresh data — "< 1 min ago" covers the first minute, then
/// rolls over to "N min ago", "Nh ago", "Nd ago".
func coarseTimeAgo(_ date: Date, now: Date = Date()) -> String {
    let elapsed = now.timeIntervalSince(date)
    if elapsed < 0 { return "just now" }
    if elapsed < 60 { return "< 1 min ago" }
    let minutes = Int(elapsed / 60)
    if minutes < 60 {
        return "\(minutes) min ago"
    }
    let hours = Int(elapsed / 3600)
    if hours < 24 { return "\(hours)h ago" }
    let days = Int(elapsed / 86400)
    return "\(days)d ago"
}
