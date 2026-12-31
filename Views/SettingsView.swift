import SwiftUI
import ServiceManagement
import UserNotifications
import OSLog

private let logger = Logger(subsystem: Bundle.main.bundleIdentifier ?? "StatusMonitor", category: "ui")

private let pollIntervalOptions: [(label: String, seconds: Int)] = [
    ("30s", 30),
    ("1m", 60),
    ("2m", 120),
    ("5m", 300),
    ("15m", 900),
]

// MARK: - Main Settings View (Sidebar Navigation)

enum SettingsTab: String, CaseIterable {
    case services = "Your Services"
    case catalog = "Catalog"
    case preferences = "Preferences"
    case feedback = "Feedback"
    case help = "Help"

    var icon: String {
        switch self {
        case .services: return "list.bullet"
        case .catalog: return "square.grid.2x2"
        case .preferences: return "gearshape"
        case .feedback: return "bubble.left"
        case .help: return "questionmark.circle"
        }
    }
}

/// Shared store for the tab that should be selected when `SettingsView`
/// appears. Written by `AppDelegate.openSettings(tab:)` before opening or
/// fronting the window. The view reads it on appear and on `tabRequested`
/// notification so that right-click menu actions can target a specific tab
/// even when the settings window was already open.
enum SettingsInitialTab {
    static var value: SettingsTab = .services
    static var catalogSearch = ""
}

extension Notification.Name {
    static let settingsTabRequested = Notification.Name("SettingsTabRequested")
}

extension NSUserInterfaceItemIdentifier {
    static let settings = NSUserInterfaceItemIdentifier("settings")
}

struct SettingsView: View {
    @Environment(StatusManager.self) var manager
    @State private var selectedTab: SettingsTab = SettingsInitialTab.value
    @State private var catalogSearch = SettingsInitialTab.catalogSearch

    var body: some View {
        NavigationSplitView {
            List(SettingsTab.allCases, id: \.self, selection: $selectedTab) { tab in
                Label(tab.rawValue, systemImage: tab.icon)
            }
            .listStyle(.sidebar)
            .navigationSplitViewColumnWidth(min: 160, ideal: 180)
        } detail: {
            Group {
                switch selectedTab {
                case .services:
                    ServicesSettingsView(onAddServices: { selectedTab = .catalog })
                        .environment(manager)
                case .catalog:
                    CatalogSettingsView(searchText: $catalogSearch)
                        .environment(manager)
                        .onDisappear { catalogSearch = "" }
                case .preferences:
                    PreferencesSettingsView()
                case .feedback:
                    FeedbackView()
                case .help:
                    HelpSettingsView()
                }
            }
            .frame(minWidth: 450, minHeight: 400)
        }
        .frame(width: 680, height: 480)
        .onAppear {
            selectedTab = SettingsInitialTab.value
        }
        .onReceive(NotificationCenter.default.publisher(for: .settingsTabRequested)) { note in
            if let tab = note.userInfo?["tab"] as? SettingsTab {
                selectedTab = tab
            }
            if !SettingsInitialTab.catalogSearch.isEmpty { catalogSearch = SettingsInitialTab.catalogSearch }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.willCloseNotification)) { note in
            // An open panel can still offer Undo.
            let isPanelOpen = NSApp.windows.contains { $0 is FloatingPanel && $0.isVisible }
            guard !(note.object is FloatingPanel), !isPanelOpen else { return }
            manager.forgetReplacedAWSAreas()
            // Not for a sheet or another window. A custom service's URL goes with its
            // row, so keep it when another tab was open, which doesn't say so.
            guard (note.object as? NSWindow)?.identifier == .settings else { return }
            if selectedTab == .services { manager.forgetRemovals() } else { manager.forgetCatalogRemovals() }
        }
    }
}

// MARK: - Services Tab

struct ServicesSettingsView: View {
    @Environment(StatusManager.self) var manager
    var onAddServices: (() -> Void)?
    @State private var showAddCustom = false
    @State private var sortOrder = [KeyPathComparator(\Provider.name, comparator: .localizedStandard)]

    var body: some View {
        // A removed row stays where it was, so the next click can't land on another service.
        let removed = manager.undoableRemovals
        let removedIds = Set(removed.map(\.id))
        let rows = (manager.providers + removed).sorted(using: sortOrder + [KeyPathComparator(\Provider.id.uuidString)])
        VStack(spacing: 0) {
            // Header
            HStack {
                Text("Your Services")
                    .font(.headline)
                Text("(\(manager.providers.count))")
                    .font(.subheadline)
                    .foregroundStyle(.secondaryText)
                Spacer()
                Button("Browse Catalog") { onAddServices?() }
                    .controlSize(.small)
                Button("Add Custom...") { showAddCustom = true }
                    .controlSize(.small)
            }
            .padding()

            if rows.isEmpty {
                VStack(spacing: 12) {
                    Text("No services added")
                        .font(.subheadline)
                        .foregroundStyle(.secondaryText)
                    Text("Browse the catalog to find services to monitor.")
                        .font(.caption)
                        .foregroundStyle(.secondaryText)
                    Button("Add Services") {
                        onAddServices?()
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.regular)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                Table(rows, sortOrder: $sortOrder) {
                    TableColumn("Service", value: \.name) { provider in
                        let isRemoved = removedIds.contains(provider.id)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(provider.name)
                                .font(.system(.body, weight: .medium))
                                .foregroundStyle(isRemoved ? Color.secondaryText : .primary)
                                .help(provider.name)
                            Text(isRemoved ? removedNote(for: provider) : provider.baseURL)
                                .font(.caption2)
                                .foregroundStyle(.secondaryText)
                                .lineLimit(1)
                                .truncationMode(.middle)
                                .help(provider.baseURL)
                        }
                    }

                    TableColumn("Interval") { provider in
                        if !removedIds.contains(provider.id) {
                            Menu {
                                ForEach(pollIntervalOptions, id: \.seconds) { option in
                                    Button(option.label) {
                                        manager.updatePollInterval(for: provider, seconds: option.seconds)
                                    }
                                }
                            } label: {
                                HStack(spacing: 4) {
                                    Text(intervalLabel(for: provider.pollIntervalSeconds))
                                        .font(.caption)
                                        .foregroundStyle(.secondaryText)
                                    Image(systemName: "chevron.down")
                                        .font(.system(size: 8, weight: .bold))
                                        .accessibilityHidden(true)
                                }
                                .padding(.leading, 3)
                                .padding(.trailing, 5)
                                .frame(minHeight: 20)
                                .contentShape(Rectangle())
                            }
                            // The borderless menu style draws the arrow, but ignores its label's height.
                            .menuStyle(.button)
                            .buttonStyle(.plain)
                            .fixedSize()
                        }
                    }
                    .width(70)

                    TableColumn("Muted") { provider in
                        if !removedIds.contains(provider.id) {
                            Button {
                                manager.toggleMute(for: provider)
                            } label: {
                                Image(systemName: provider.isMuted ? "speaker.slash.fill" : "speaker.wave.2")
                                    .foregroundStyle(provider.isMuted ? Color(nsColor: ComponentStatus.partialOutage.textColor) : .secondaryText)
                                    .font(.system(size: 12))
                                    .frame(width: 28, height: 28, alignment: .leading)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .help(provider.isMuted ? "Unmute" : "Mute")
                            .accessibilityLabel(provider.isMuted ? "Unmute \(provider.name)" : "Mute \(provider.name)")
                        }
                    }
                    .width(50)

                    TableColumn("") { provider in
                        // One button replaces the other under the pointer, so the second
                        // click of a double-click would reverse the first.
                        if removedIds.contains(provider.id) {
                            Button("Undo") {
                                if !NSEvent.isRepeatedClick { manager.undoRemoving(provider.id) }
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                            .accessibilityLabel("Undo removing \(provider.name)")
                        } else {
                            Button {
                                if !NSEvent.isRepeatedClick { manager.removeForUndo(provider) }
                            } label: {
                                Image(systemName: "trash")
                                    .foregroundStyle(.secondaryText)
                                    .font(.system(size: 11))
                                    .frame(width: 28, height: 28, alignment: .leading)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .help("Remove service")
                            .accessibilityLabel("Remove \(provider.name)")
                        }
                    }
                    .width(50)
                }
                .alternatingRowBackgrounds()
            }
        }
        .sheet(isPresented: $showAddCustom) {
            AddCustomServiceView()
                .environment(manager)
        }
    }

    private func removedNote(for provider: Provider) -> String {
        manager.isInCatalog(provider) ? "Removed" : "Removed for good when you close Settings"
    }

    private func intervalLabel(for seconds: Int) -> String {
        pollIntervalOptions.first(where: { $0.seconds == seconds })?.label ?? "\(seconds)s"
    }
}

// MARK: - Add Custom Service (sheet within Settings)

struct AddCustomServiceView: View {
    @Environment(StatusManager.self) var manager
    @Environment(\.dismiss) var dismiss
    @State private var name = ""
    @State private var url = ""
    @State private var type: ProviderType = .statuspage
    @State private var suggestForCatalog = true

    private var trimmedName: String { name.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var trimmedURL: String { url.trimmingCharacters(in: .whitespacesAndNewlines) }

    private var candidate: Provider {
        Provider(name: trimmedName, baseURL: trimmedURL, type: type)
    }

    private var validationMessage: String? {
        if trimmedName.isEmpty || trimmedURL.isEmpty { return nil }
        if !candidate.hasValidURL {
            return "URL must be a valid https:// address with a host"
        }
        if manager.providers.contains(where: { $0.baseURL == candidate.baseURL }) {
            return "A service with this URL is already being monitored"
        }
        return nil
    }

    private var canSubmit: Bool {
        !trimmedName.isEmpty && !trimmedURL.isEmpty && validationMessage == nil
    }

    var body: some View {
        VStack(spacing: 16) {
            Text("Add Custom Service")
                .font(.headline)

            Form {
                LabeledContent("Name") {
                    TextField("Name", text: $name, prompt: Text("My Service"))
                        .labelsHidden()
                        .accessibilityIdentifier("custom-service-name")
                        .outlinedTextField()
                }

                LabeledContent("URL") {
                    // `verbatim`, because SwiftUI turns a URL in a literal into a blue link.
                    TextField("URL", text: $url, prompt: Text(verbatim: type == .rss ? "https://status.example.com/history.rss" : "https://status.example.com"))
                        .labelsHidden()
                        .accessibilityIdentifier("custom-service-url")
                        .outlinedTextField()
                }

                Picker("Type", selection: $type) {
                    ForEach(ProviderType.allCases.filter(\.acceptsCustomURL), id: \.self) { t in
                        Text(t.displayName).tag(t)
                    }
                }
                .pickerStyle(.menu)

                // The error replaces the hint, so the sheet keeps its height while the user types.
                Group {
                    if let message = validationMessage {
                        HStack(spacing: 4) {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .foregroundStyle(Color(nsColor: ComponentStatus.partialOutage.textColor))
                            Text(message)
                        }
                    } else {
                        Text(type == .rss ? "Enter the full address of the feed." : "Enter the main address of the status page.")
                            .foregroundStyle(.secondaryText)
                    }
                }
                .font(.caption)

                Toggle("Suggest this service for the built-in catalog", isOn: $suggestForCatalog)
                    .font(.caption)
            }
            .formStyle(.columns)

            HStack {
                Button("Cancel") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Spacer()
                Button("Add") {
                    manager.addProvider(candidate)
                    logger.info("Added custom provider: \(trimmedName)")
                    if suggestForCatalog {
                        NSWorkspace.shared.open(ServiceRequest.url(name: trimmedName, statusURL: trimmedURL))
                    }
                    dismiss()
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(!canSubmit)
            }
        }
        .padding(20)
        .frame(width: 400)
    }
}

// MARK: - Catalog Tab

struct CatalogSettingsView: View {
    @Environment(StatusManager.self) var manager
    @Environment(CatalogStore.self) var catalogStore
    @Binding var searchText: String
    @State private var selectedCategory: String? = nil
    @State private var visibleCount = 100
    @State private var suggestions: [CatalogEntry] = []
    @State private var suggestionsGenerated = false

    private static let pageSize = 100
    private static let suggestedTag = "__suggested__"

    private var catalog: Catalog { catalogStore.catalog }

    private var monitoredIds: Set<String> {
        Set(manager.providers.compactMap(\.catalogEntryId))
    }

    private var isSuggestedCategory: Bool {
        selectedCategory == Self.suggestedTag
    }

    private var allFilteredEntries: [CatalogEntry] {
        if !searchText.isEmpty {
            return catalog.search(searchText)
        } else if isSuggestedCategory {
            return suggestions
        } else if let category = selectedCategory {
            return catalog.entries(in: category)
        } else {
            return catalog.entries
        }
    }

    private var displayedEntries: [CatalogEntry] {
        Array(allFilteredEntries.prefix(visibleCount))
    }

    /// Leaves out what is monitored now. A service ticked later stays in the
    /// list, so the next row doesn't move under the pointer.
    private func generateSuggestions() {
        suggestions = catalog.suggestFromInstalledApps().filter { !monitoredIds.contains($0.id) }
        suggestionsGenerated = true
    }

    var body: some View {
        VStack(spacing: 0) {
            // Header
            HStack {
                Text("Service Catalog")
                    .font(.headline)
                Text("(\(catalog.entries.count) available)")
                    .font(.subheadline)
                    .foregroundStyle(.secondaryText)
                Spacer()
                Text("\(monitoredIds.count) monitoring")
                    .font(.caption)
                    .foregroundStyle(.secondaryText)
            }
            .padding()

            // Search
            SearchField(prompt: "Search services…", text: $searchText, identifier: "catalog-search")
                .padding(.leading, 8)
                .padding(.trailing, 3)
                .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 6))
                .modifier(FieldOutline())
                .padding(.horizontal, 16)
                .padding(.bottom, 8)

            // Category picker
            if searchText.isEmpty {
                HStack {
                    Picker("Category", selection: $selectedCategory) {
                        Text("All Categories (\(catalog.entries.count))")
                            .tag(nil as String?)
                        Divider()
                        Label("Suggested for You", systemImage: "laptopcomputer")
                            .tag(Self.suggestedTag as String?)
                        Divider()
                        ForEach(catalog.categoryCounts, id: \.0) { category, count in
                            Text("\(category) (\(count))")
                                .tag(category as String?)
                        }
                    }
                    .labelsHidden()
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .padding(.horizontal, 16)
                .padding(.bottom, 6)
            }

            Divider()

            // Service list with progressive loading
            if isSuggestedCategory && !suggestionsGenerated {
                // First time viewing Suggested — prompt to scan
                VStack(spacing: 12) {
                    Spacer()
                    Image(systemName: "laptopcomputer")
                        .font(.system(size: 32))
                        .foregroundStyle(.secondaryText)
                    Text("Find services from your installed apps")
                        .font(.headline)
                    Text("Scans app names in /Applications to match against the catalog.\nNo data leaves your device.")
                        .font(.caption)
                        .foregroundStyle(.secondaryText)
                        .multilineTextAlignment(.center)
                    Button("Scan Apps") {
                        generateSuggestions()
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.regular)
                    Spacer()
                }
                .frame(maxWidth: .infinity)
                .padding()
            } else {
                List {
                    if isSuggestedCategory {
                        // Privacy note + regenerate for Suggested
                        Section {
                            ForEach(displayedEntries) { entry in
                                catalogToggle(for: entry)
                            }
                        } footer: {
                            HStack {
                                Text("Based on apps in /Applications. Nothing leaves your device.")
                                    .font(.caption2)
                                    .foregroundStyle(.secondaryText)
                                Spacer()
                                Button("Rescan") { generateSuggestions() }
                                    .font(.caption2)
                                    .buttonStyle(.plain)
                                    .foregroundStyle(.secondaryText)
                            }
                        }

                        if suggestions.isEmpty {
                            Section {
                                Text("No more suggestions. Browse the catalog to add other services.")
                                    .font(.caption)
                                    .foregroundStyle(.secondaryText)
                                    .frame(maxWidth: .infinity)
                                    .padding(.vertical, 8)
                            }
                        }
                    } else {
                        Section {
                            ForEach(displayedEntries) { entry in
                                catalogToggle(for: entry)
                            }
                            if visibleCount < allFilteredEntries.count {
                                Button("Show More (\(allFilteredEntries.count - visibleCount) remaining)") {
                                    visibleCount += Self.pageSize
                                }
                                .frame(maxWidth: .infinity)
                                .foregroundStyle(.secondaryText)
                                .padding(.vertical, 4)
                            }
                        } header: {
                            if searchText.isEmpty && selectedCategory == nil {
                                Text("All Services")
                                    .foregroundStyle(.secondaryText)
                            }
                        }
                    }
                }
                .listStyle(.inset(alternatesRowBackgrounds: true))
                .onChange(of: selectedCategory) {
                    visibleCount = Self.pageSize
                    if isSuggestedCategory && suggestionsGenerated { generateSuggestions() }
                }
                .onChange(of: searchText) { visibleCount = Self.pageSize }
            }
        }
    }

    private func catalogToggle(for entry: CatalogEntry) -> some View {
        let isMonitored = monitoredIds.contains(entry.id)
        let isIncluded = manager.providers.contains { $0.covers(Provider(from: entry)) }
        let detail = entry.awsSummary(monitored: manager.providers, matching: searchText) ?? URL(string: entry.baseURL)?.host
        let isOn = Binding(
            get: { isMonitored || isIncluded },
            set: { newValue in
                if newValue {
                    manager.addProvider(Provider(from: entry))
                    logger.info("Added from catalog: \(entry.name)")
                } else if let provider = manager.providers.first(where: { $0.catalogEntryId == entry.id }) {
                    manager.undoAdding(provider)
                    logger.info("Removed from catalog: \(entry.name)")
                }
            }
        )
        return Toggle(isOn: isOn) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(entry.name)
                        .font(.body)
                        .foregroundStyle(isIncluded ? Color.secondaryText : .primary)
                    if let detail {
                        Text(detail)
                            .font(.caption)
                            .foregroundStyle(.secondaryText)
                    }
                }
                Spacer()
                if selectedCategory == nil {
                    Text(entry.category)
                        .font(.caption)
                        .foregroundStyle(.secondaryText)
                }
            }
            .padding(.vertical, 4)
            .contentShape(Rectangle())
        }
        .toggleStyle(.checkbox)
        .accessibilityLabel([entry.name, detail].compactMap(\.self).joined(separator: ", "))
        .accessibilityCustomContent("Category", entry.category)
        .accessibilityIdentifier("catalog-toggle-\(entry.id)")
        // The stripes reach 6 pt past the row, where clicks don't arrive.
        .modifier(CheckboxRow(isOn: isOn, base: Color(nsColor: .textBackgroundColor), inset: -6))
        .disabled(isIncluded)
        .modifier(IgnoresActivationClicks())
        .listRowInsets(EdgeInsets())
    }
}

/// A click that only brings the window to the front does nothing else. Without
/// this it would also toggle a row, and unticking loses a service's settings.
private struct IgnoresActivationClicks: ViewModifier {
    func body(content: Content) -> some View {
        if #available(macOS 15, *) {
            content.allowsWindowActivationEvents(false)
        } else {
            content
        }
    }
}

// MARK: - Preferences Tab

struct PreferencesSettingsView: View {
    @AppStorage("notificationsEnabled") private var notificationsEnabled = true
    @AppStorage(HistorySettings.stripKey) private var showHistoryStrip = HistorySettings.stripDefault
    @AppStorage(HistorySettings.incidentFreeKey) private var showIncidentFree = HistorySettings.incidentFreeDefault
    @State private var notificationsDenied = false

    var body: some View {
        Form {
            Section("General") {
                Toggle("Launch at Login", isOn: Binding(
                    get: { SMAppService.mainApp.status == .enabled },
                    set: { newValue in
                        do {
                            if newValue {
                                try SMAppService.mainApp.register()
                            } else {
                                try SMAppService.mainApp.unregister()
                            }
                        } catch {
                            logger.error("Launch at login failed: \(error.localizedDescription)")
                        }
                    }
                ))
            }

            Section("Service history") {
                Toggle("28-day strip", isOn: $showHistoryStrip)
                Toggle(isOn: $showIncidentFree) {
                    Text("Incident-free %")
                    Text("Share of the last 28 days with no open incident")
                        .foregroundStyle(.secondaryText)
                }
                Text("Shown for services whose status page publishes its incident history.")
                    .font(.caption)
                    .foregroundStyle(.secondaryText)
            }

            #if !MAS
            Section("Updates") {
                LabeledContent("Software update") {
                    CheckForUpdatesButton()
                }
            }
            #endif

            Section("Notifications") {
                if notificationsDenied {
                    HStack(spacing: 8) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundStyle(Color(nsColor: ComponentStatus.partialOutage.textColor))
                            .font(.body)
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Notifications are disabled in System Settings")
                                .font(.caption)
                            Button("Open Notification Settings") {
                                if let url = URL(string: "x-apple.systempreferences:com.apple.Notifications-Settings") {
                                    NSWorkspace.shared.open(url)
                                }
                            }
                            .font(.caption)
                        }
                    }
                } else {
                    Toggle("Send notifications on status changes", isOn: $notificationsEnabled)
                    Text("You'll be notified when a monitored service's status changes.")
                        .font(.caption)
                        .foregroundStyle(.secondaryText)
                }
            }
        }
        .formStyle(.grouped)
        .padding()
        .onAppear(perform: readPermission)
        // The user can change it in System Settings and come back to this tab.
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in readPermission() }
    }

    private func readPermission() {
        UNUserNotificationCenter.current().getNotificationSettings { settings in
            DispatchQueue.main.async {
                notificationsDenied = settings.authorizationStatus == .denied
            }
        }
    }
}

// MARK: - Help Tab

struct HelpSettingsView: View {
    private var appVersion: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "1.0"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            // App info
            HStack(spacing: 12) {
                Image(nsImage: NSApp.applicationIconImage)
                    .resizable()
                    .frame(width: 48, height: 48)
                    .accessibilityHidden(true)
                VStack(alignment: .leading) {
                    Text("Nazar")
                        .font(.title2)
                        .fontWeight(.semibold)
                    Text("Version \(appVersion)")
                        .font(.caption)
                        .foregroundStyle(.secondaryText)
                    Text("Made by MoollApps")
                        .font(.caption)
                        .foregroundStyle(.secondaryText)
                }
                Spacer()
                #if !MAS
                CheckForUpdatesButton()
                #endif
            }

            Divider()

            Text("How It Works")
                .font(.headline)
            Text("Nazar polls public status pages on a configurable interval and shows you the current status of the services you depend on. When a status changes, you get a notification.")
                .font(.body)
                .foregroundStyle(.secondaryText)

            Divider()

            VStack(alignment: .leading, spacing: 8) {
                Link("GitHub Repository", destination: URL(string: "https://github.com/moollaza/nazar")!)
                Link("Report a Bug", destination: URL(string: "https://github.com/moollaza/nazar/issues/new?template=bug_report.yml")!)
                Link("Request a Feature", destination: URL(string: "https://github.com/moollaza/nazar/issues/new?template=feature_request.yml")!)
            }
            .font(.body)
            .foregroundStyle(Color(nsColor: .accessibleLink))

            Spacer()
        }
        .padding(24)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}
