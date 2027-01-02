import Foundation
import Observation
import OSLog
import AppKit
import Accessibility

private let logger = Logger(subsystem: Bundle.main.bundleIdentifier ?? "StatusMonitor", category: "polling")

/// Maximum allowed response size in bytes. Guards against hostile or broken
/// servers that return multi-GB blobs (or gzip bombs) from a status endpoint.
private let maxResponseBytes = 5_000_000

@MainActor
@Observable
class StatusManager {
    var snapshots: [ProviderSnapshot] = []
    var providers: [Provider] = []
    var worstStatus: ComponentStatus = .operational
    var isPolling = false
    /// True while a manual pollAll() cycle is in flight. UI can bind to this
    /// to show/hide a spinner tied to actual completion rather than a timer.
    var isRefreshing = false

    var onWorstStatusChanged: ((ComponentStatus) -> Void)?
    var onPollCycleComplete: (() -> Void)?
    /// Runs on every recalculation, because the tooltip can change when the
    /// worst status doesn't.
    var onStatusRecalculated: (() -> Void)?
    /// Fires after a provider is added. AppDelegate uses it to ask for
    /// notification permission when alerts first matter, not at launch.
    var onProviderAdded: (() -> Void)?
    private var timers: [UUID: Timer] = [:]
    private var previousStatuses: [UUID: ComponentStatus] = [:]
    /// The incidents that counted toward each `previousStatuses` entry, on
    /// pages where a new one is news of its own.
    private var previousIncidents: [UUID: [IncidentSnapshot]] = [:]
    /// Each provider's last parsed snapshot before ignored incidents are
    /// removed, so ignoring or un-ignoring updates the panel without a poll.
    private var parsedSnapshots: [UUID: ProviderSnapshot] = [:]
    private var failureCounts: [UUID: Int] = [:]
    private var lastFailure: [UUID: Date] = [:]
    /// Timestamps of status transitions per provider. Used to surface a
    /// "Nth change in the last hour" note in notifications when a service
    /// is flapping, since we coalesce notifications to one per provider in
    /// Notification Center.
    private var transitionTimes: [UUID: [Date]] = [:]
    private(set) var recovery: RecoveryTracker
    let historyStore = HistoryStore()
    let awsServices = AWSServiceStore()
    private var awsAnnouncements = AWSAnnouncements()
    /// The areas that adding all of AWS replaced.
    private var replacedAWSAreas: [Provider] = []
    private var removals: [Removal] = []
    private var sleepObserver: NSObjectProtocol?
    private var wakeObserver: NSObjectProtocol?

    /// A removed service as it was at that moment.
    private struct Removal {
        var provider: Provider
        let snapshot: ProviderSnapshot?
        let parsedSnapshot: ProviderSnapshot?
        let status: ComponentStatus?
        let incidents: [IncidentSnapshot]?
        let transitionTimes: [Date]?
        let history: HistoryStore.Entry?
        let recoveredAt: Date?
        let recoverySeenAt: Date?
        let replacedAWSAreas: [Provider]
    }

    let session: URLSession
    let catalogStore: CatalogStore
    let notifier: NotificationServicing
    let defaults: UserDefaults
    /// Injectable clock so tests can drive backoff deterministically.
    let now: () -> Date

    nonisolated static let defaultSession: URLSession = {
        let config = URLSessionConfiguration.ephemeral   // no shared cookies / cache
        config.timeoutIntervalForRequest = 15            // per-chunk timeout
        config.timeoutIntervalForResource = 30           // total-request timeout (was 7 days default)
        config.waitsForConnectivity = true
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.httpCookieStorage = nil
        config.urlCache = nil
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "1.0"
        config.httpAdditionalHeaders = [
            "User-Agent": "Nazar/\(version) (+https://usenazar.com)"
        ]
        return URLSession(configuration: config)
    }()

    init(
        session: URLSession = StatusManager.defaultSession,
        catalogStore: CatalogStore? = nil,
        notifier: NotificationServicing = NotificationService.shared,
        defaults: UserDefaults = .standard,
        now: @escaping () -> Date = Date.init
    ) {
        self.session = session
        self.catalogStore = catalogStore ?? CatalogStore()
        self.notifier = notifier
        self.defaults = defaults
        self.now = now
        self.recovery = RecoveryTracker(defaults: defaults, now: now)
        loadProviders()
        recovery.load(knownProviders: Set(providers.map(\.id)))
        observeSleepWake()
        self.catalogStore.onChange = { [weak self] in self?.applyCatalog() }
    }

    // Avoid the back-deployed MainActor deinit path on newer Swift toolchains,
    // which aborts in the macOS XCTest host for this app-lifetime object.
    #if compiler(>=6.2)
    nonisolated deinit {}
    #endif

    /// On sleep: invalidate timers so they don't fire wildly on wake.
    /// On wake: reschedule and pollAll so any transitions we missed while
    /// asleep are observed and notified. Without this, an outage that starts
    /// and ends entirely during sleep goes undetected.
    private func observeSleepWake() {
        let nc = NSWorkspace.shared.notificationCenter
        sleepObserver = nc.addObserver(
            forName: NSWorkspace.willSleepNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self = self, self.isPolling else { return }
                logger.info("System sleeping — pausing polls")
                self.timers.values.forEach { $0.invalidate() }
                self.timers.removeAll()
            }
        }
        wakeObserver = nc.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self = self, self.isPolling else { return }
                logger.info("System woke — resuming polls")
                for provider in self.providers where provider.isEnabled {
                    self.schedulePolling(for: provider)
                }
                self.pollAll(force: true)
            }
        }
    }

    // MARK: - Provider Persistence

    func loadProviders() {
        guard let data = defaults.data(forKey: "providers") else {
            providers = []
            return
        }
        do {
            let saved = try JSONDecoder().decode([Provider].self, from: data)
            if !saved.isEmpty {
                providers = saved.map { withCatalogFeed($0) }
                if providers != saved { saveProviders() }
                if !defaults.bool(forKey: "hasCompletedOnboarding") {
                    defaults.set(true, forKey: "hasCompletedOnboarding")
                }
            } else {
                providers = []
            }
        } catch {
            // Schema mismatch or corruption — back up the bad blob so it can be
            // recovered manually, then start fresh rather than silently empty.
            let backupKey = "providers_corrupt_\(Int(Date().timeIntervalSince1970))"
            defaults.set(data, forKey: backupKey)
            logger.error("Failed to decode persisted providers (\(error.localizedDescription)). Backed up raw data at \(backupKey).")
            providers = []
        }
    }

    /// A catalog service polls what its catalog entry says now: URL, type
    /// and component scope are read from the catalog on load and when the
    /// catalog changes, so a catalog fix (a moved page, a new scope) reaches
    /// services added before it. A service the catalog does not list keeps
    /// its saved feed.
    private func withCatalogFeed(_ provider: Provider) -> Provider {
        guard let id = provider.catalogEntryId,
              let entry = catalogStore.catalog.entries.first(where: { $0.id == id }) else { return provider }
        let current = Provider(from: entry)
        var provider = provider
        provider.baseURL = current.baseURL
        provider.type = current.type
        provider.componentIds = current.componentIds
        provider.pageId = current.pageId
        return provider
    }

    /// Moves catalog services to their entry's current feed after the
    /// catalog changed, and polls each moved service now. The new feed starts
    /// with no earlier status, so a difference between the two feeds is not
    /// reported as an outage or a recovery.
    private func applyCatalog() {
        var changed = false
        for index in providers.indices {
            let old = providers[index]
            let updated = withCatalogFeed(old)
            guard updated != old else { continue }
            providers[index] = updated
            changed = true
            guard !updated.pollsSameFeed(as: old) else { continue }
            forgetPolls(of: updated.id)
            if isPolling && updated.isEnabled {
                Task { await poll(provider: updated, force: true) }
            }
        }
        guard changed else { return }
        saveProviders()
        recalcWorstStatus()
    }

    /// Drops everything learned from polling a service's current feed.
    private func forgetPolls(of id: UUID) {
        snapshots.removeAll { $0.id == id }
        previousStatuses.removeValue(forKey: id)
        previousIncidents.removeValue(forKey: id)
        parsedSnapshots.removeValue(forKey: id)
        failureCounts.removeValue(forKey: id)
        lastFailure.removeValue(forKey: id)
        transitionTimes.removeValue(forKey: id)
        historyStore.remove(id)
        clearRecovery(for: id)
    }

    func saveProviders() {
        do {
            let data = try JSONEncoder().encode(providers)
            defaults.set(data, forKey: "providers")
        } catch {
            logger.error("Failed to encode providers for persistence: \(error.localizedDescription)")
        }
    }

    func recentRecovery(for id: UUID) -> Date? { recovery.recentRecovery(for: id) }

    /// Called while the panel is on screen. Starts the 5-minute clock for
    /// every recovery that is showing and has not been seen yet.
    func markRecoveriesSeen() { recovery.markSeen() }

    func clearRecovery(for id: UUID) { recovery.clear(for: id) }

    /// Reads the catalog again because the caller may hold an entry from
    /// before the last refresh. All of AWS replaces the areas monitored so far.
    @discardableResult
    func addProvider(_ newProvider: Provider) -> Bool {
        var provider = withCatalogFeed(newProvider)
        guard provider.hasValidURL else {
            logger.error("Refused to add provider with invalid URL: \(provider.baseURL)")
            return false
        }
        guard !providers.contains(where: { $0.watchesSameFeed(as: provider) }) else {
            logger.warning("Refused to add duplicate provider: \(provider.baseURL)")
            return false
        }
        guard !providers.contains(where: { $0.covers(provider) }) else {
            logger.warning("Refused to add \(provider.name): all of AWS is monitored")
            return false
        }
        let areas = providers.filter(provider.covers)
        if !areas.isEmpty {
            provider.takeOver(areas)
            areas.forEach(removeProvider)
        }
        if provider.awsScope == .everywhere { replacedAWSAreas = areas }
        providers.append(provider)
        saveProviders()
        schedulePolling(for: provider)
        Task { await poll(provider: provider) }
        // Mark onboarding complete when first provider is added
        if !defaults.bool(forKey: "hasCompletedOnboarding") {
            defaults.set(true, forKey: "hasCompletedOnboarding")
        }
        onProviderAdded?()
        logger.info("Added provider: \(provider.name)")
        return true
    }

    func updatePollInterval(for provider: Provider, seconds: Int) {
        guard let idx = providers.firstIndex(where: { $0.id == provider.id }) else { return }
        providers[idx].pollIntervalSeconds = max(30, seconds)
        saveProviders()
        if isPolling {
            schedulePolling(for: providers[idx])
        }
    }

    func toggleMute(for provider: Provider) {
        guard let idx = providers.firstIndex(where: { $0.id == provider.id }) else { return }
        providers[idx].isMuted.toggle()
        saveProviders()
        recalcWorstStatus()
    }

    func ignoreIncident(_ incidentId: String, for providerId: UUID) {
        providersShowing(incidentId, with: providerId).forEach { ignore(incidentId, in: $0) }
    }

    func stopIgnoringIncident(_ incidentId: String, for providerId: UUID) {
        providersShowing(incidentId, with: providerId).forEach { stopIgnoring(incidentId, in: $0) }
        if providers.first(where: { $0.id == providerId })?.isAWSArea == true, !AWSServiceKey(incidentId).isInOneArea {
            stopIgnoringInRemovedAreas(incidentId)
        }
    }

    /// After this, Undo of an AWS area brings no ignore of this event back.
    private func stopIgnoringInRemovedAreas(_ incidentId: String) {
        for index in removals.indices where removals[index].provider.isAWSArea {
            removals[index].provider.incidentIgnores.removeAll { $0.id == incidentId }
        }
    }

    /// Records that the user has seen the latest update of each ignored incident
    /// in `incidentIds`.
    func markUpdatesSeen(_ incidentIds: Set<String>, for providerId: UUID) {
        for id in incidentIds {
            providersShowing(id, with: providerId).forEach { markUpdateSeen(id, in: $0) }
        }
    }

    /// The ignores to keep after a poll. One of an AWS event that every area
    /// lists holds in all of them, so an area that hasn't got it takes it over.
    private func ignoresToKeep(_ ignores: [IncidentIgnore], for provider: Provider, on page: ProviderSnapshot) -> [IncidentIgnore] {
        var kept = page.keeping(ignores)
        guard provider.isAWSArea else { return kept }
        let others = providers.filter { $0.isAWSArea && $0.id != provider.id }.flatMap(\.incidentIgnores)
        for ignore in page.keeping(others.filter { !AWSServiceKey($0.id).isInOneArea }) where !kept.contains(where: { $0.id == ignore.id }) {
            kept.append(ignore)
        }
        return kept
    }

    /// Once an ignored event got worse than what the user ignored, it counts in
    /// every area, also in one that is polled only after it eased.
    private func stopIgnoringInOtherAreas(_ dropped: [IncidentIgnore], as provider: Provider, on page: ProviderSnapshot) {
        for ignore in dropped where !AWSServiceKey(ignore.id).isInOneArea && page.activeIncidents.contains(where: ignore.matches) {
            stopIgnoringInRemovedAreas(ignore.id)
            for area in providers where area.isAWSArea && area.id != provider.id && area.incidentIgnores.contains(where: { $0.id == ignore.id }) {
                updateIgnores(for: area.id) { $0.incidentIgnores.removeAll { $0.id == ignore.id } }
            }
        }
    }

    private var alertingAWSAreas: [AWSAnnouncements.Area] {
        providers.filter { $0.isAWSArea && !$0.isMuted }.map { provider in
            let open = snapshots.first { $0.id == provider.id }?.activeIncidents ?? []
            return .init(provider: provider, hasRegionalIncident: open.contains { AWSServiceKey($0.id).isInOneArea })
        }
    }

    /// Every AWS area lists an event that isn't in one of them, so what the user
    /// does with it in one area holds for all of them.
    private func providersShowing(_ incidentId: String, with providerId: UUID) -> [UUID] {
        guard providers.first(where: { $0.id == providerId })?.isAWSArea == true,
              !AWSServiceKey(incidentId).isInOneArea else { return [providerId] }
        return providers.filter(\.isAWSArea).map(\.id)
    }

    private func ignore(_ incidentId: String, in providerId: UUID) {
        guard let page = parsedSnapshots[providerId],
              let incident = page.activeIncidents.first(where: { $0.id == incidentId }) else { return }
        updateIgnores(for: providerId) {
            $0.incidentIgnores = page.ignoring(incident, with: $0.incidentIgnores)
            $0.countedQuietIncidents.removeAll { $0.id == incidentId }
        }
    }

    private func stopIgnoring(_ incidentId: String, in providerId: UUID) {
        let quiet = parsedSnapshots[providerId]?.activeIncidents.first { $0.id == incidentId && $0.isQuiet }
        updateIgnores(for: providerId) {
            $0.incidentIgnores.removeAll { $0.id == incidentId }
            if let quiet { $0.countedQuietIncidents.append(CountedQuietIncident(quiet)) }
        }
    }

    private func markUpdateSeen(_ incidentId: String, in providerId: UUID) {
        guard let idx = providers.firstIndex(where: { $0.id == providerId }),
              let page = parsedSnapshots[providerId],
              let snapIdx = snapshots.firstIndex(where: { $0.id == providerId }) else { return }
        for incident in page.activeIncidents where incident.id == incidentId {
            for index in providers[idx].incidentIgnores.indices where providers[idx].incidentIgnores[index].matches(incident) {
                providers[idx].incidentIgnores[index].markSeen(incident)
            }
        }
        saveProviders()
        snapshots[snapIdx].markUpdatesSeen([incidentId])
    }

    private func updateIgnores(for providerId: UUID, _ change: (inout Provider) -> Void) {
        guard let idx = providers.firstIndex(where: { $0.id == providerId }) else { return }
        change(&providers[idx])
        saveProviders()
        guard let parsed = parsedSnapshots[providerId],
              let snapIdx = snapshots.firstIndex(where: { $0.id == providerId }) else { return }
        var shown = parsed.applying(providers[idx].incidentIgnores, countedQuiet: providers[idx].countedQuietIncidents)
        // A failed poll keeps showing the last good data with its error.
        shown.error = snapshots[snapIdx].error
        shown.lastUpdated = snapshots[snapIdx].lastUpdated
        snapshots[snapIdx] = shown
        // The user made this change, so it is not a status transition to
        // notify about on the next poll.
        previousStatuses[providerId] = shown.overallStatus
        previousIncidents[providerId] = shown.countedIncidents
        recalcWorstStatus()
    }

    /// Removes a service from the catalog row that added it. Where all of AWS
    /// had replaced some areas, they come back.
    func undoAdding(_ provider: Provider) {
        if provider.awsScope == .everywhere { removeAllOfAWS(provider) } else { removeProvider(provider) }
    }

    /// Undoes adding all of AWS in place of its areas.
    func removeAllOfAWS(_ provider: Provider) {
        let areas = replacedAWSAreas
        removeProvider(provider)
        // It took over their choices, and the user may have changed them since.
        let isMuteKept = provider.isMuted == areas.allSatisfy(\.isMuted)
        for var area in areas {
            area.incidentIgnores = provider.incidentIgnores
            area.countedQuietIncidents = provider.countedQuietIncidents
            if !isMuteKept { area.isMuted = provider.isMuted }
            addProvider(area)
        }
    }

    /// After this, removing all of AWS brings no areas back.
    func forgetReplacedAWSAreas() { replacedAWSAreas = [] }

    func removeProvider(_ provider: Provider) {
        if provider.awsScope == .everywhere { replacedAWSAreas = [] }
        timers[provider.id]?.invalidate()
        timers.removeValue(forKey: provider.id)
        providers.removeAll { $0.id == provider.id }
        forgetPolls(of: provider.id)
        saveProviders()
        recalcWorstStatus()
    }

    // MARK: - Undo a removal

    /// Removed services that Undo can bring back, the newest last. Leaves out
    /// one that is monitored again, for example because the user added it from
    /// the catalog. For all of AWS, one of its areas is enough.
    var undoableRemovals: [Provider] { removals.filter(canUndo).map(\.provider) }

    private func canUndo(_ removal: Removal) -> Bool {
        !providers.contains {
            $0.watchesSameFeed(as: removal.provider) || $0.covers(removal.provider) || removal.provider.covers($0)
        }
    }

    /// Removes a service at the user's request, and keeps what `undoRemoving` needs.
    func removeForUndo(_ provider: Provider) {
        let id = provider.id
        guard let current = providers.first(where: { $0.id == id }) else { return }
        // An earlier removal of this service would show it twice.
        removals.removeAll { !canUndo($0) }
        removals.append(Removal(
            provider: current,
            snapshot: snapshots.first { $0.id == id },
            parsedSnapshot: parsedSnapshots[id],
            status: previousStatuses[id],
            incidents: previousIncidents[id],
            transitionTimes: transitionTimes[id],
            history: historyStore.entry(for: id),
            recoveredAt: recovery.recoveredAt[id],
            recoverySeenAt: recovery.recoverySeenAt[id],
            replacedAWSAreas: replacedAWSAreas
        ))
        removeProvider(current)
        logger.info("Removed provider: \(current.name)")
        AccessibilityNotification.Announcement("Removed \(current.name)").post()
    }

    /// Brings a service back with its settings. It keeps its last status, so a
    /// change while it was away still notifies.
    func undoRemoving(_ id: UUID) {
        guard let index = removals.firstIndex(where: { $0.provider.id == id }), canUndo(removals[index]) else { return }
        let removal = removals.remove(at: index)
        // A check that was running at the removal can have failed since.
        forgetPolls(of: id)
        guard addProvider(removal.provider), let current = providers.first(where: { $0.id == id }) else { return }
        if current.awsScope == .everywhere { replacedAWSAreas = removal.replacedAWSAreas }
        // The catalog can move a service to another feed in the meantime.
        guard current.pollsSameFeed(as: removal.provider) else { return }
        if let snapshot = removal.snapshot { snapshots.append(snapshot) }
        parsedSnapshots[id] = removal.parsedSnapshot
        previousStatuses[id] = removal.status
        previousIncidents[id] = removal.incidents
        transitionTimes[id] = removal.transitionTimes
        if let history = removal.history { historyStore.restore(history, for: current) }
        recovery.restore(for: id, recovered: removal.recoveredAt, seen: removal.recoverySeenAt)
        if current.isAWSArea {
            // What the user chose for an AWS event in another area since holds here too.
            let others = providers.filter { $0.isAWSArea && $0.id != id }
            updateIgnores(for: id) { provider in
                for area in others {
                    let ignores = area.incidentIgnores.filter { !AWSServiceKey($0.id).isInOneArea }
                    provider.incidentIgnores.removeAll { old in ignores.contains { $0.id == old.id } }
                    provider.incidentIgnores += ignores
                    provider.countedQuietIncidents += area.countedQuietIncidents.filter { new in
                        !AWSServiceKey(new.id).isInOneArea && !provider.countedQuietIncidents.contains { $0.id == new.id }
                    }
                }
            }
        }
        recalcWorstStatus()
    }

    func forgetRemovals() { removals = [] }

    /// Called when the panel closes. A custom service can still be brought back
    /// in Settings, because its URL is saved nowhere else.
    func forgetCatalogRemovals() { removals.removeAll { isInCatalog($0.provider) } }

    func isInCatalog(_ provider: Provider) -> Bool {
        catalogStore.catalog.entries.contains { $0.id == provider.catalogEntryId }
    }

    // MARK: - Polling

    func startPolling() {
        isPolling = true
        let enabled = providers.filter(\.isEnabled)
        for provider in enabled {
            schedulePolling(for: provider)
        }
        // Initial poll with concurrency cap
        Task {
            await withTaskGroup(of: Void.self) { group in
                var running = 0
                for provider in enabled {
                    if running >= maxConcurrentPolls {
                        await group.next()
                        running -= 1
                    }
                    group.addTask { @MainActor [weak self] in
                        await self?.poll(provider: provider)
                    }
                    running += 1
                }
            }
        }
    }

    func stopPolling() {
        isPolling = false
        timers.values.forEach { $0.invalidate() }
        timers.removeAll()
    }

    private func schedulePolling(for provider: Provider) {
        let providerId = provider.id
        timers[providerId]?.invalidate()
        let timer = Timer.scheduledTimer(withTimeInterval: TimeInterval(provider.pollIntervalSeconds), repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                // Look up the current provider by ID so mute/name/URL edits take effect
                // without waiting for a re-schedule.
                guard let self = self,
                      let current = self.providers.first(where: { $0.id == providerId }) else { return }
                await self.poll(provider: current)
            }
        }
        timers[providerId] = timer
    }

    private let maxConcurrentPolls = 6

    /// The user's Refresh: polls every service and checks the catalog.
    func refreshNow() {
        pollAll()
        catalogStore.checkNow()
    }

    /// Manually refresh every enabled provider. Coalesces concurrent invocations
    /// via `isRefreshing` so rapid Cmd+R / button clicks don't spawn overlapping
    /// task groups. `force: true` bypasses the per-provider backoff window so
    /// a user-initiated refresh always tries, even for recently-failed
    /// providers.
    func pollAll(force: Bool = true) {
        guard !isRefreshing else {
            logger.debug("pollAll dropped: refresh already in flight")
            return
        }
        isRefreshing = true
        let enabled = providers.filter(\.isEnabled)
        Task {
            await withTaskGroup(of: Void.self) { group in
                var running = 0
                for provider in enabled {
                    if running >= maxConcurrentPolls {
                        await group.next()
                        running -= 1
                    }
                    group.addTask { @MainActor [weak self] in
                        await self?.poll(provider: provider, force: force)
                    }
                    running += 1
                }
            }
            isRefreshing = false
            onPollCycleComplete?()
        }
    }

    // Internal (not private) so tests can drive the full pipeline end-to-end
    // against an injected URLSession. Not public; still hidden outside the module.
    func poll(provider: Provider, force: Bool = false) async {
        guard !hasMoved(provider) else { return }

        // Exponential backoff: skip if we failed recently, unless the caller
        // is forcing (user-initiated refresh bypasses backoff).
        // `max(0, ...)` guards against wall-clock rollback (NTP/timezone) that
        // would otherwise leave the gate permanently closed.
        if !force,
           let failures = failureCounts[provider.id], failures > 0,
           let lastFail = lastFailure[provider.id] {
            let backoffSeconds = backoffWindow(for: provider, failures: failures)
            let elapsed = max(0, now().timeIntervalSince(lastFail))
            if elapsed < backoffSeconds {
                return
            }
        }

        historyStore.sync(provider)

        guard let url = provider.apiURL else {
            recordFailure(for: provider)
            updateSnapshot(for: provider, error: .invalidURL)
            return
        }

        do {
            let data = try await fetch(url, for: provider)
            guard !hasMoved(provider) else { return }

            switch provider.type {
            case .apple:
                do {
                    let snapshot = try AppleSystemStatus.snapshot(from: data, provider: provider, now: now())
                    applySnapshot(snapshot, for: provider)
                } catch AppleSystemStatus.FeedError.disasterRecovery {
                    updateSnapshot(for: provider, error: .temporarilyUnavailable)
                } catch {
                    logger.error("Apple schema mismatch for \(provider.name): \(String(describing: error))")
                    updateSnapshot(for: provider, error: .formatNotRecognized)
                }
            case .slack:
                do {
                    let snapshot = try SlackStatus.snapshot(from: data, provider: provider, now: now())
                    applySnapshot(snapshot, for: provider)
                } catch {
                    logger.error("Slack schema mismatch for \(provider.name): \(String(describing: error))")
                    updateSnapshot(for: provider, error: .formatNotRecognized)
                }
            case .statusio:
                do {
                    let snapshot = try StatusIO.snapshot(from: data, provider: provider, now: now())
                    applySnapshot(snapshot, for: provider)
                } catch {
                    logger.error("Status.io schema mismatch for \(provider.name): \(String(describing: error))")
                    updateSnapshot(for: provider, error: .formatNotRecognized)
                }
            case .statuspage:
                do {
                    try parseStatuspage(data: data, provider: provider)
                } catch let error as DecodingError {
                    logger.error("Statuspage schema mismatch for \(provider.name): \(String(describing: error))")
                    updateSnapshot(for: provider, error: .formatNotRecognized)
                }
            case .betterstack:
                do {
                    try parseBetterStack(data: data, provider: provider)
                } catch let error as DecodingError {
                    logger.error("Better Stack schema mismatch for \(provider.name): \(String(describing: error))")
                    updateSnapshot(for: provider, error: .formatNotRecognized)
                } catch {
                    logger.error("Better Stack parse failed for \(provider.name): \(error.localizedDescription)")
                    updateSnapshot(for: provider, error: .formatNotRecognized)
                }
            case .instatus:
                do {
                    try parseInstatus(data: data, provider: provider)
                } catch let error as DecodingError {
                    logger.error("Instatus schema mismatch for \(provider.name): \(String(describing: error))")
                    updateSnapshot(for: provider, error: .formatNotRecognized)
                } catch {
                    logger.error("Instatus parse failed for \(provider.name): \(error.localizedDescription)")
                    updateSnapshot(for: provider, error: .formatNotRecognized)
                }
            case .datadog:
                do {
                    try parseDatadog(data: data, provider: provider)
                } catch let error as DecodingError {
                    logger.error("Datadog schema mismatch for \(provider.name): \(String(describing: error))")
                    updateSnapshot(for: provider, error: .formatNotRecognized)
                } catch {
                    logger.error("Datadog parse failed for \(provider.name): \(error.localizedDescription)")
                    updateSnapshot(for: provider, error: .formatNotRecognized)
                }
            case .pagerduty:
                // The primary response is only the impacted services. The other
                // three requests run first so a failure in any of them counts
                // as a failed poll, before the backoff reset below.
                let extra = try await fetchPagerDutyExtras(provider: provider)
                guard !hasMoved(provider) else { return }
                do {
                    let page = try PagerDutyPage(
                        impacted: data, enums: extra.enums, services: extra.services, posts: extra.posts
                    )
                    parsePagerDuty(page, provider: provider)
                } catch let error as DecodingError {
                    logger.error("PagerDuty schema mismatch for \(provider.name): \(String(describing: error))")
                    updateSnapshot(for: provider, error: .formatNotRecognized)
                }
            case .checkly:
                let components = try await fetchChecklyComponents(provider: provider)
                guard !hasMoved(provider) else { return }
                do {
                    let snapshot = try ChecklyStatus.snapshot(
                        summary: data, components: components, provider: provider, now: now()
                    )
                    applySnapshot(snapshot, for: provider)
                } catch {
                    logger.error("Checkly schema mismatch for \(provider.name): \(String(describing: error))")
                    updateSnapshot(for: provider, error: .formatNotRecognized)
                }
            case .livck:
                do {
                    let snapshot = try LivckStatus.snapshot(from: data, provider: provider, now: now())
                    applySnapshot(snapshot, for: provider)
                } catch {
                    logger.error("LIVCK schema mismatch for \(provider.name): \(String(describing: error))")
                    updateSnapshot(for: provider, error: .formatNotRecognized)
                }
            case .rss, .aws:
                do {
                    try parseRSS(data: data, provider: provider)
                    if provider.awsScope != nil { refreshAWSServices(for: provider) }
                } catch {
                    logger.error("RSS parse failed for \(provider.name): \(error.localizedDescription)")
                    updateSnapshot(for: provider, error: .feedNotParsed)
                }
            }

            // Success — reset backoff
            failureCounts[provider.id] = 0
            historyStore.refreshIfNeeded(provider: provider, session: session, now: now()) { [weak self] p in
                self?.providers.first { $0.id == p.id }?.pollsSameFeed(as: p) == true
            }
        } catch where hasMoved(provider) {
            logger.debug("Dropped a failed poll of the old feed for \(provider.name)")
        } catch let error as PollError {
            recordFailure(for: provider)
            updateSnapshot(for: provider, error: error)
        } catch let urlError as URLError {
            logger.error("Network error [\(urlError.code.rawValue)] for \(provider.name): \(urlError.localizedDescription)")
            recordFailure(for: provider)
            updateSnapshot(for: provider, error: .network(urlError.code))
        } catch {
            logger.error("Poll failed for \(provider.name): \(error.localizedDescription)")
            recordFailure(for: provider)
            updateSnapshot(for: provider, error: .unreadable)
        }
    }

    /// True when a catalog change moved the service to another feed after
    /// `provider` was captured. A poll of the old feed must not report: its
    /// result could hide the new feed's or send a false alert.
    private func hasMoved(_ provider: Provider) -> Bool {
        guard let current = providers.first(where: { $0.id == provider.id }) else { return false }
        return !current.pollsSameFeed(as: provider)
    }

    // MARK: - AWS services

    /// Reads AWS's service list and the services that open events affect. Both
    /// run on their own, so the status never waits for them.
    private func refreshAWSServices(for provider: Provider) {
        let open = (parsedSnapshots[provider.id]?.activeIncidents ?? []).filter { !$0.hasEnded }.map { AWSServiceKey($0.id).id }
        awsServices.refreshEvents(for: Set(open), session: session, now: now())
        guard let list = awsServices.refreshList(session: session, now: now()) else { return }
        Task { [weak self] in
            // The first list has the services' proper names, for the titles.
            guard await list.value, let self, !self.hasMoved(provider) else { return }
            await self.poll(provider: provider, force: true)
        }
    }

    // MARK: - Incident history

    /// The last 28 days for `id`, or nil when its status page publishes no
    /// history Nazar can read (most RSS feeds, Instatus, Checkly, LIVCK, Status.io) or none has loaded yet.
    func history(for id: UUID) -> ServiceHistory? {
        let live = snapshots.first { $0.id == id && $0.error == nil }
        return historyStore.history(for: id, current: live.flatMap { HistorySeverity(componentStatus: $0.overallStatus) }, now: now())
    }

    /// GETs one status endpoint and returns its body only for a 2xx response
    /// within `maxResponseBytes`.
    private func fetch(_ url: URL, for provider: Provider) async throws -> Data {
        let (data, response) = try await session.data(from: url)
        guard let http = response as? HTTPURLResponse else {
            throw PollError.nonHTTP
        }
        guard (200...299).contains(http.statusCode) else {
            logger.error("Poll HTTP \(http.statusCode) for \(provider.name) at \(url.path)")
            throw PollError.http(http.statusCode)
        }
        guard data.count <= maxResponseBytes else {
            logger.error("Poll response too large for \(provider.name): \(data.count) bytes")
            throw PollError.tooLarge(data.count)
        }
        return data
    }

    /// Nil for a page made with Checkly's older editor, which has no component list.
    private func fetchChecklyComponents(provider: Provider) async throws -> Data? {
        guard let url = URL(string: "\(provider.baseURL)/api/v1/components.json") else { throw URLError(.badURL) }
        do {
            return try await fetch(url, for: provider)
        } catch PollError.http(404) {
            return nil
        }
    }

    private func backoffWindow(for provider: Provider, failures: Int) -> Double {
        let base = min(Double(provider.pollIntervalSeconds) * pow(2, Double(min(failures, 5))), 3600)
        // Jitter in ±50% so many providers failing together don't retry in lockstep.
        return base * Double.random(in: 0.5...1.5)
    }

    private func recordFailure(for provider: Provider) {
        let count = (failureCounts[provider.id] ?? 0) + 1
        failureCounts[provider.id] = count
        lastFailure[provider.id] = now()
        let backoff = min(Double(provider.pollIntervalSeconds) * pow(2, Double(min(count, 5))), 3600)
        logger.warning("Poll failure #\(count) for \(provider.name), backing off \(Int(backoff))s")
    }

    // MARK: - Statuspage JSON Parsing

    private func parseStatuspage(data: Data, provider: Provider) throws {
        let page = try JSONDecoder().decode(StatuspageSummary.self, from: data)
        let summary: StatuspageSummary
        if let ids = provider.componentIds {
            guard let scoped = page.scoped(to: ids) else {
                logger.error("No followed components on the status page for \(provider.name)")
                updateSnapshot(for: provider, error: .followedComponentsMissing)
                return
            }
            summary = scoped
        } else {
            summary = page
        }

        let indicatorStatus = ComponentStatus(fromIndicator: summary.status.indicator)

        // Build group name lookup for child components (e.g., Asana has US, EU, Japan groups)
        var groupNames: [String: String] = [:]
        for comp in summary.components {
            if comp.group == true {
                groupNames[comp.id] = comp.name
            }
        }

        let components = summary.components
            .filter { $0.group != true }
            .map { comp -> ComponentSnapshot in
                var displayName = comp.name
                if let groupId = comp.groupId, let groupName = groupNames[groupId] {
                    displayName = "\(comp.name) (\(groupName))"
                }
                return ComponentSnapshot(id: comp.id, name: displayName, status: ComponentStatus(fromStatuspage: comp.status))
            }

        // Overall status is the worst of the Atlassian indicator and any
        // component-level status — indicators sometimes lag behind components
        // during rapid incidents.
        let componentMax = components.map(\.status).max() ?? .operational
        let overall = max(indicatorStatus, componentMax)

        // Merge in-progress scheduled maintenances into active incidents so
        // the UI reflects ongoing maintenance windows. Atlassian reports
        // these in `scheduled_maintenances` with `status: "in_progress"`, then
        // `"verifying"` until they are done, not in `incidents`.
        let openMaintenances = (summary.scheduledMaintenances ?? []).filter { ["in_progress", "verifying"].contains($0.status) }
        let combined = (summary.incidents ?? []).map { ($0, ComponentStatus(fromIndicator: $0.impact)) }
            + openMaintenances.map { ($0, .underMaintenance) }

        let incidents = combined.map { incident, impact -> IncidentSnapshot in
            let incidentUpdates = incident.incidentUpdates ?? []
            let updates = incidentUpdates.enumerated().map { index, update in
                IncidentUpdateSnapshot(
                    // Counted from the oldest, so it stays put when one is added.
                    id: update.id ?? "\(incident.id)-\(incidentUpdates.count - index)",
                    status: update.status,
                    body: update.body ?? "",
                    createdAt: update.createdAt.flatMap(StatusDate.parse)
                )
            }
            return IncidentSnapshot(
                id: incident.id,
                name: incident.name,
                impact: impact,
                status: incident.status,
                latestUpdate: incident.incidentUpdates?.first?.body,
                updatedAt: StatusDate.parse(incident.updatedAt),
                updates: updates,
                componentIds: incident.components?.map(\.id) ?? [],
                url: incident.hasPage ? provider.page("incidents/\(incident.id)") : nil
            )
        }

        let snapshot = ProviderSnapshot(
            id: provider.id,
            name: provider.name,
            overallStatus: overall,
            components: components,
            activeIncidents: incidents,
            lastUpdated: Date(),
            error: nil,
            // The indicator is normally the worst component. When it is worse,
            // the page is counting incidents too. A scoped page's always is
            // one: it is worked out from the incidents.
            rollup: indicatorStatus > componentMax || provider.componentIds != nil
                ? .componentsAndIncidents : .components(countsNewIncidents: true),
            unlistedComponents: indicatorStatus > max(componentMax, incidents.map(\.impact).max() ?? .operational)
                ? [.page(indicatorStatus)] : []
        )
        applySnapshot(snapshot, for: provider)
    }

    // MARK: - Better Stack JSON:API Parsing

    private func parseInstatus(data: Data, provider: Provider) throws {
        let decoder = JSONDecoder()
        let summary = try decoder.decode(InstatusSummary.self, from: data)

        let pageStatus = ComponentStatus(fromInstatus: summary.page.status)

        let incidents = (summary.activeIncidents ?? []).map { incident -> IncidentSnapshot in
            IncidentSnapshot(
                id: incident.id,
                name: incident.name,
                // An incident without an impact field says nothing about
                // severity, so it inherits the page status rather than
                // falling through to `.unknown` and outranking a healthy page.
                impact: incident.impact.map(ComponentStatus.init(fromInstatus:)) ?? pageStatus,
                status: (incident.status ?? "").capitalized,
                latestUpdate: incident.lastUpdate?.message,
                updatedAt: (incident.lastUpdate?.createdAt ?? incident.updatedAt).flatMap(StatusDate.parse),
                impactIsItsOwn: incident.impact != nil,
                url: provider.page(incident.id)
            )
        }

        // Instatus lists maintenance here weeks before it starts.
        let started = (summary.activeMaintenances ?? []).filter { $0.status?.uppercased() != "NOTSTARTEDYET" }
        let maintenances = started.map { maint -> IncidentSnapshot in
            IncidentSnapshot(
                id: maint.id,
                name: maint.name,
                impact: .underMaintenance,
                status: (maint.status ?? "").capitalized,
                latestUpdate: maint.lastUpdate?.message,
                updatedAt: (maint.lastUpdate?.createdAt ?? maint.updatedAt).flatMap(StatusDate.parse),
                url: provider.page(maint.id)
            )
        }

        // `page.status` trails its own incidents on some pages — a page can
        // report UP while carrying an open DEGRADEDPERFORMANCE incident — so
        // the worst signal wins, matching how the Statuspage parser treats
        // indicators that lag their components.
        let combined = incidents + maintenances
        let incidentMax = combined.map(\.impact).max() ?? .operational
        let overall = max(pageStatus, incidentMax)

        let snapshot = ProviderSnapshot(
            id: provider.id,
            name: provider.name,
            overallStatus: overall,
            components: [],
            activeIncidents: combined,
            lastUpdated: Date(),
            error: nil,
            unlistedComponents: [.page(pageStatus)]
        )
        applySnapshot(snapshot, for: provider)
    }

    // MARK: - Datadog Status Page Parsing

    /// An incident keeps listing a component after it recovers.
    private static func stillAffected(_ components: [DatadogComponent]?) -> [String] {
        (components ?? []).filter { $0.status.map(ComponentStatus.init(fromDatadog:)) != .operational }.map(\.id)
    }

    private func parseDatadog(data: Data, provider: Provider) throws {
        let decoder = JSONDecoder()
        let config = try decoder.decode(DatadogConfig.self, from: data)
        historyStore.record(config.historyIntervals, for: provider, now: now())

        // Named "API (EU)" like the Statuspage parser's grouped components.
        let components = config.flattenedComponents.map { comp, group in
            ComponentSnapshot(
                id: comp.id,
                name: group.map { "\(comp.name) (\($0))" } ?? comp.name,
                status: ComponentStatus(fromDatadog: comp.status ?? "")
            )
        }

        // Datadog publishes no page-level rollup, so the components are the
        // only status signal on the page.
        let componentMax = components.map(\.status).max() ?? .operational

        // `incidents` is the page's full history. Only unresolved entries are
        // active — without this filter every past outage would show as open.
        let incidents = config.incidents?
            .filter { $0.resolved != true }
            .map { incident -> IncidentSnapshot in
                let updates = Self.datadogUpdates(incident.timeline)
                return IncidentSnapshot(
                    id: incident.id,
                    name: incident.title ?? incident.description ?? "Incident",
                    // Affected components carry their own status; an incident
                    // that names none inherits the page's worst component so it
                    // never reads healthier than the page it belongs to.
                    impact: (incident.componentsAffected ?? [])
                        .map { ComponentStatus(fromDatadog: $0.status ?? "") }
                        .max() ?? componentMax,
                    status: (incident.currentStatus ?? "").capitalized,
                    latestUpdate: incident.timeline?.first?.description ?? incident.description,
                    updatedAt: (incident.lastModifiedAt ?? incident.publishedDate).flatMap(StatusDate.parse),
                    updates: updates,
                    componentIds: Self.stillAffected(incident.componentsAffected),
                    listsComponents: incident.componentsAffected?.isEmpty == false,
                    impactIsItsOwn: incident.componentsAffected?.isEmpty == false
                )
            } ?? []

        let maintenances = config.maintenances?
            .filter(\.isInProgress)
            .map { maint -> IncidentSnapshot in
                IncidentSnapshot(
                    id: maint.id,
                    name: maint.title ?? maint.scheduledDescription ?? "Scheduled maintenance",
                    impact: .underMaintenance,
                    status: (maint.currentStatus ?? "").capitalized,
                    latestUpdate: maint.timeline?.first?.description ?? maint.scheduledDescription,
                    updatedAt: (maint.lastModifiedAt ?? maint.publishedDate)
                        .flatMap(StatusDate.parse),
                    updates: Self.datadogUpdates(maint.timeline),
                    componentIds: Self.stillAffected(maint.componentsAffected),
                    listsComponents: maint.componentsAffected?.isEmpty == false
                )
            } ?? []

        let combined = incidents + maintenances
        let incidentMax = combined.map(\.impact).max() ?? .operational
        let overall = max(componentMax, incidentMax)

        let snapshot = ProviderSnapshot(
            id: provider.id,
            name: provider.name,
            overallStatus: overall,
            components: components,
            activeIncidents: combined,
            lastUpdated: Date(),
            error: nil
        )
        applySnapshot(snapshot, for: provider)
    }

    private static func datadogUpdates(_ timeline: [DatadogTimelineEntry]?) -> [IncidentUpdateSnapshot] {
        (timeline ?? []).map { entry in
            IncidentUpdateSnapshot(
                id: entry.id,
                status: entry.status ?? "update",
                body: entry.description ?? "",
                createdAt: (entry.createdAt ?? entry.startedAt).flatMap(StatusDate.parse)
            )
        }
    }

    // MARK: - PagerDuty Status Page Parsing

    /// Fetches the three PagerDuty endpoints that go with `/api/impacted_services`.
    private func fetchPagerDutyExtras(provider: Provider) async throws -> (enums: Data, services: Data, posts: Data) {
        let api = "\(provider.baseURL)/api"
        guard let enumsURL = URL(string: "\(api)/post_enums"),
              let servicesURL = URL(string: "\(api)/services"),
              let postsURL = URL(string: "\(api)/posts?is_featured=true&limit=500") else {
            throw URLError(.badURL)
        }
        async let enums = fetch(enumsURL, for: provider)
        async let services = fetch(servicesURL, for: provider)
        async let posts = fetch(postsURL, for: provider)
        return try await (enums, services, posts)
    }

    private func parsePagerDuty(_ page: PagerDutyPage, provider: Provider) {
        let enumsById = Dictionary(page.enums.postEnums.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        func severity(_ id: String) -> ComponentStatus {
            enumsById[id]?.layoutSettings?.key.map(ComponentStatus.init(fromPagerDuty:)) ?? .unknown
        }

        var impactByService: [String: ComponentStatus] = [:]
        for impact in page.impacted.impactedServices {
            impactByService[impact.serviceId] = max(
                impactByService[impact.serviceId] ?? .operational,
                severity(impact.impactSeverityId)
            )
        }

        let components = page.services.services
            .filter { $0.isActive != false }
            .map { service in
                ComponentSnapshot(
                    id: service.id,
                    name: service.displayName ?? service.name,
                    status: impactByService[service.id] ?? .operational
                )
            }
        // An impacted service missing from the service list still counts.
        let listed = Set(components.map(\.id))
        let unlisted = impactByService
            .filter { !listed.contains($0.key) }
            .map { ComponentSnapshot(id: $0.key, name: $0.key, status: $0.value) }
        let componentMax = (components + unlisted).map(\.status).max() ?? .operational

        // Featured posts include maintenance that has not started yet, so the
        // post's current status decides whether it is open.
        let closedStates: Set<String> = ["scheduled", "resolved", "completed"]
        // Incidents before maintenance, then the most recently updated first.
        let posts = page.posts.posts.sorted { a, b in
            if a.isMaintenance != b.isMaintenance { return !a.isMaintenance }
            return (a.lastUpdateAt ?? 0) > (b.lastUpdateAt ?? 0)
        }
        let incidents = posts.compactMap { post -> IncidentSnapshot? in
            let state = post.latestUpdate?.statusId.flatMap { enumsById[$0] }
            if let current = state?.state, closedStates.contains(current) {
                return nil
            }
            let isMaintenance = post.isMaintenance
            let impacts = (post.latestUpdate?.impacts ?? []).map { (id: $0.serviceId, status: severity($0.severityId)) }
            let updates = (post.updates ?? []).reversed().map { update in
                IncidentUpdateSnapshot(
                    id: update.id,
                    status: update.statusId.flatMap { enumsById[$0]?.name } ?? "update",
                    body: Self.plainText(fromHTML: update.message ?? ""),
                    createdAt: update.reportedAt.map(Self.date(fromMilliseconds:))
                )
            }
            return IncidentSnapshot(
                id: post.id,
                name: post.title ?? (isMaintenance ? "Scheduled maintenance" : "Incident"),
                impact: impacts.map(\.status).max()
                    ?? (isMaintenance ? .underMaintenance : componentMax),
                status: (state?.name ?? "").capitalized,
                latestUpdate: updates.first?.body,
                updatedAt: post.lastUpdateAt.map(Self.date(fromMilliseconds:)),
                updates: updates,
                componentIds: impacts.filter { $0.status != .operational }.map(\.id),
                listsComponents: !impacts.isEmpty,
                impactIsItsOwn: isMaintenance || !impacts.isEmpty
            )
        }

        let incidentMax = incidents.map(\.impact).max() ?? .operational

        let snapshot = ProviderSnapshot(
            id: provider.id,
            name: provider.name,
            overallStatus: max(componentMax, incidentMax),
            components: components,
            activeIncidents: incidents,
            lastUpdated: Date(),
            error: nil,
            unlistedComponents: unlisted
        )
        applySnapshot(snapshot, for: provider)
    }

    private static func date(fromMilliseconds ms: Int64) -> Date {
        Date(timeIntervalSince1970: TimeInterval(ms) / 1000)
    }

    /// PagerDuty and Slack update messages are HTML fragments: mostly text,
    /// `<br />`, paragraphs and lists.
    nonisolated static func plainText(fromHTML html: String) -> String {
        var text = html.replacingOccurrences(of: "<br\\s*/?>|</p>|</li>", with: "\n", options: [.regularExpression, .caseInsensitive])
        text = text.replacingOccurrences(of: "<li(\\s[^>]*)?>", with: "• ", options: [.regularExpression, .caseInsensitive])
        text = text.replacingOccurrences(of: "<[^>]+>", with: "", options: .regularExpression)
        for (entity, char) in [("&lt;", "<"), ("&gt;", ">"), ("&quot;", "\""), ("&#39;", "'"), ("&nbsp;", " "), ("&amp;", "&")] {
            text = text.replacingOccurrences(of: entity, with: char)
        }
        text = text.replacingOccurrences(of: "[ \t]+\n", with: "\n", options: .regularExpression)
        text = text.replacingOccurrences(of: "\n{3,}", with: "\n\n", options: .regularExpression)
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func parseBetterStack(data: Data, provider: Provider) throws {
        let decoder = JSONDecoder()
        let index = try decoder.decode(BetterStackIndex.self, from: data)
        let included = index.included ?? []
        historyStore.record(index.historyIntervals(now: now()), for: provider, now: now())

        // Section id → display name lookup, so grouped resources render like
        // Statuspage children (e.g. "API (Core services)").
        var sectionNames: [String: String] = [:]
        for item in included where item.type == "status_page_section" {
            // A page can leave its section untitled.
            if let name = item.attributes?.name?.trimmingCharacters(in: .whitespaces), !name.isEmpty {
                sectionNames[item.id] = name
            }
        }

        // Resources are the "components". `not_monitored` resources are
        // informational-only on Better Stack pages — filtered out.
        let components = included
            .filter { $0.type == "status_page_resource" }
            .filter { $0.attributes?.status != "not_monitored" }
            .compactMap { resource -> ComponentSnapshot? in
                guard let publicName = resource.attributes?.publicName else { return nil }
                var displayName = publicName
                if let sectionId = resource.attributes?.statusPageSectionId?.value,
                   let sectionName = sectionNames[sectionId] {
                    displayName = "\(publicName) (\(sectionName))"
                }
                let status = ComponentStatus(fromBetterStack: resource.attributes?.status ?? "")
                return ComponentSnapshot(id: resource.id, name: displayName, status: status)
            }

        // Status updates are shared resources referenced by report relationships.
        var updatesById: [String: BetterStackIncluded] = [:]
        for item in included where item.type == "status_update" {
            updatesById[item.id] = item
        }

        // Non-resolved status reports are the active incidents. Reports whose
        // aggregate state is "resolved" are historical and dropped.
        let reports = included
            .filter { $0.type == "status_report" && $0.attributes?.reportAggregateState != "resolved" }

        let incidents = reports.map { report -> IncidentSnapshot in
            let updateItems = (report.relationships?.statusUpdates?.data ?? [])
                .compactMap { ref -> IncidentUpdateSnapshot? in
                    guard let update = updatesById[ref.id] else { return nil }
                    return IncidentUpdateSnapshot(
                        id: update.id,
                        status: "update",
                        body: update.attributes?.message ?? "",
                        createdAt: update.attributes?.publishedAt.flatMap(StatusDate.parse)
                    )
                }
                // Better Stack lists a report's updates in no date order.
                .sorted { ($0.createdAt ?? .distantPast) > ($1.createdAt ?? .distantPast) }
            let impact: ComponentStatus
            if report.attributes?.reportType == "maintenance" {
                impact = .underMaintenance
            } else {
                impact = ComponentStatus(fromBetterStack: report.attributes?.reportAggregateState ?? "")
            }
            let affected = report.attributes?.affectedResources ?? []
            return IncidentSnapshot(
                id: report.id,
                name: report.attributes?.title ?? "Incident",
                impact: impact,
                status: report.attributes?.reportType == "maintenance" ? "maintenance" : (report.attributes?.reportAggregateState ?? "ongoing"),
                latestUpdate: updateItems.first?.body,
                updatedAt: updateItems.first?.createdAt,
                updates: updateItems,
                componentIds: affected.filter { $0.status != "resolved" }.compactMap(\.resourceId?.value),
                listsComponents: !affected.isEmpty,
                // Better Stack redirects this to /maintenance/ when it is one.
                // Pages that only copy its JSON have ids that aren't numbers.
                url: Int(report.id) == nil ? nil : provider.page("incident/\(report.id)")
            )
        }

        // Overall status is the worst of the page-level aggregate state and any
        // resource-level status — mirrors the Statuspage parser's defence against
        // indicators lagging behind components during rapid incidents.
        let aggregateStatus = ComponentStatus(fromBetterStack: index.data.attributes.aggregateState)
        let componentMax = components.map(\.status).max() ?? .operational
        let overall = max(aggregateStatus, componentMax)

        let snapshot = ProviderSnapshot(
            id: provider.id,
            name: provider.name,
            overallStatus: overall,
            components: components,
            activeIncidents: incidents,
            lastUpdated: Date(),
            error: nil,
            rollup: .components(countsNewIncidents: false),
            // The page can count a resource it doesn't name or monitor.
            unlistedComponents: aggregateStatus > componentMax ? [.page(aggregateStatus)] : []
        )
        applySnapshot(snapshot, for: provider)
    }

    // MARK: - RSS Parsing (basic)

    nonisolated static func rssStatusHeuristic(title: String, description: String) -> ComponentStatus {
        // Negated impact ("There will be no service impact") describes a
        // harmless notice, so drop it before the keyword rules read it.
        let text = (title + " " + description).lowercased()
            .replacingOccurrences(of: "no service impact", with: "")
            .replacingOccurrences(of: "no impact", with: "")

        // 1. Resolved family beats everything else. "Resolved: Major outage"
        //    describes a healed incident, not an active one.
        //    AWS closes one with "Service is operating normally: <what broke>".
        //    A "Status:" line is believed over the rest of the text, which can
        //    say "until this is resolved".
        let soundsOver = text.contains("resolved") || text.contains("completed") || text.contains("closed")
            || title.lowercased().contains("operating normally")
        let statesOpen = rssStatesOpen(description)
        guard statesOpen ?? !soundsOver else { return .operational }

        // 2. Explicit severity words from generic status-page phrasing. A
        //    "partial outage" is left for rule 4.
        if text.contains("major") || text.contains("critical")
            || text.replacingOccurrences(of: "partial outage", with: "").contains("outage") {
            return .majorOutage
        }

        // 3. AWS-style phrasing: titles prefixed with "Service impact:" or
        //    "Service disruption:" are how AWS signals a real regional event.
        //    Treat them as partial outages so the menu bar icon reflects the
        //    severity rather than collapsing to .unknown.
        if text.contains("service impact") ||
           text.contains("service disruption") ||
           text.contains("service issue") {
            return .partialOutage
        }

        // 4. Explicit partial signal.
        if text.contains("partial") { return .partialOutage }

        // 5. Degraded-performance signals — includes the Atlassian lifecycle
        //    verbs (investigating, identified, monitoring) that indicate an
        //    incident is still open, plus GCP/AWS phrasing about error rates.
        if text.contains("degraded") ||
           text.contains("elevated") ||
           text.contains("increased error") ||
           text.contains("investigating") ||
           text.contains("identified") ||
           text.contains("experiencing") {
            return .degradedPerformance
        }

        // 6. Explicit operational signal (rare in feeds but seen in digest-style
        //    "All systems operational" entries).
        if text.contains("operational") { return .operational }

        // 7. Stated open, with nothing said about how bad it is. Some feeds
        //    leave finished maintenance open, so that stays unrated.
        if statesOpen == true, !text.contains("maintenance") { return .degradedPerformance }

        return .unknown
    }

    /// Whether an incident is open, from the "Status: Investigating" line that
    /// many feeds put in each item. Nil without one.
    nonisolated static func rssStatesOpen(_ description: String) -> Bool? {
        let ended = "resolved|completed?|closed|postmortem"
        let line = #"\bstatus:(\s|<[^>]*>)*(\#(ended)|investigating|identified|monitoring|in progress|verifying)\b"#
        guard let match = description.range(of: line, options: [.regularExpression, .caseInsensitive]) else { return nil }
        return description[match].range(of: "(\(ended))$", options: [.regularExpression, .caseInsensitive]) == nil
    }

    /// Some feeds list items oldest first, and `rssIncidents` trusts the newest
    /// item most. Items without a date keep their feed order, after the dated
    /// ones.
    nonisolated static func newestFirst(_ items: [RSSItem]) -> [RSSItem] {
        items.enumerated().sorted { a, b in
            switch (a.element.pubDate, b.element.pubDate) {
            case let (x?, y?) where x != y: return x > y
            case (.some, nil): return true
            case (nil, .some): return false
            default: return a.offset < b.offset
            }
        }.map(\.element)
    }

    /// One incident per event, newest first. Some feeds post one item per
    /// update, so `items` (newest first) that share an event key become one
    /// incident with those items as its update timeline. AWS reuses its keys, so
    /// there an item that says the incident ended closes it: older items belong
    /// to an earlier incident.
    ///
    /// Many feeds keep old items that never say they ended. The newest item is
    /// always believed. An older one counts as open only when the feed says so
    /// and its text rates it.
    nonisolated static func rssIncidents(from items: [RSSItem], feed: String = "", awsNames: [String: String] = [:], now: Date = Date()) -> [IncidentSnapshot] {
        struct Event {
            let id: String
            let key: RSSEventKey
            var items: [RSSItem]
            /// True once `items` reaches back before the incident's end.
            var isOpenInPast: Bool
        }
        var events: [Event] = []
        var current: [String: Int] = [:]
        var counts: [String: Int] = [:]
        for item in items {
            let key = RSSEventKey(item, feed: feed)
            let ended = key.saysEnded(item)
            if let index = current[key.id], !(key.isReused && ended && events[index].isOpenInPast) {
                events[index].items.append(item)
                if !ended { events[index].isOpenInPast = true }
                continue
            }
            let count = counts[key.id, default: 0]
            counts[key.id] = count + 1
            current[key.id] = events.count
            events.append(Event(id: count == 0 ? key.id : "\(key.id)#\(count)", key: key, items: [item], isOpenInPast: !ended))
        }
        return events.enumerated().map { position, event in
            let latest = event.items[0]
            let status = event.key.status(of: latest)
            let saysEnded = event.key.saysEnded(latest)
            let isLeftOver = position > 0 && (status == .unknown || !event.key.saysOpen(latest))
            let updates: [IncidentUpdateSnapshot] = event.items.count < 2 ? [] : event.items.enumerated().map { index, item in
                IncidentUpdateSnapshot(
                    id: "\(event.id)-\(event.items.count - index)",
                    status: event.key.status(of: item).label,
                    body: item.description,
                    createdAt: item.pubDate
                )
            }
            return IncidentSnapshot(
                id: event.id,
                name: event.key.aws.map { AWSStatus.incidentName($0, title: latest.title, serviceName: awsNames[$0.id]) } ?? latest.title,
                impact: status,
                status: status.label,
                latestUpdate: latest.description,
                updatedAt: latest.pubDate,
                updates: updates,
                hasEnded: saysEnded || isLeftOver,
                isQuiet: event.key.isAWS && !saysEnded
                    && latest.pubDate.map { now.timeIntervalSince($0) > AWSStatus.quietPeriod } == true,
                idIsReused: event.key.isReused,
                impactIsItsOwn: event.key.statesSeverity
            )
        }
    }

    private func parseRSS(data: Data, provider: Provider) throws {
        let parser = RSSStatusParser(data: data)
        let items = Self.newestFirst(try parser.parse())

        let scope = provider.awsScope
        let incidents = Self.rssIncidents(from: items, feed: provider.baseURL, awsNames: awsServices.shortNames, now: now())
            .filter { scope?.includes(incidentId: $0.id) ?? true }

        let snapshot = ProviderSnapshot(
            id: provider.id,
            name: provider.name,
            // No open incident, or an empty feed, means no trouble.
            overallStatus: incidents.filter { !$0.hasEnded }.map(\.impact).max() ?? .operational,
            components: [],
            activeIncidents: incidents,
            lastUpdated: Date(),
            error: nil,
            rollup: .incidents,
            // AWS events are told apart by region.
            alertsOnNewIncidents: incidents.contains(where: \.idIsReused)
        )
        applySnapshot(snapshot, for: provider)
    }

    // MARK: - Snapshot Management

    private func applySnapshot(_ parsed: ProviderSnapshot, for provider: Provider, isSimulated: Bool = false) {
        // Guard against races: the provider may have been removed while this
        // poll was in flight, and its mute state may have been toggled.
        guard let currentIdx = providers.firstIndex(where: { $0.id == provider.id }) else { return }

        // `parsed` holds every open incident, so an ignore that matches none of
        // them is for one that ended.
        let ignores = providers[currentIdx].incidentIgnores
        let kept = isSimulated ? ignores : ignoresToKeep(ignores, for: providers[currentIdx], on: parsed)
        let countedQuiet = providers[currentIdx].countedQuietIncidents
        let keptQuiet = isSimulated ? countedQuiet : countedQuiet.compactMap { choice in
            parsed.activeIncidents.first { choice.matches($0) && !$0.hasEnded }.map(CountedQuietIncident.init)
        }
        if kept != ignores || keptQuiet != countedQuiet {
            providers[currentIdx].incidentIgnores = kept
            providers[currentIdx].countedQuietIncidents = keptQuiet
            saveProviders()
        }
        let current = providers[currentIdx]
        if current.isAWSArea {
            stopIgnoringInOtherAreas(ignores.filter { old in !kept.contains { $0.id == old.id } }, as: current, on: parsed)
        }
        parsedSnapshots[provider.id] = parsed
        let snapshot = parsed.applying(kept, countedQuiet: keptQuiet)

        let previousStatus = previousStatuses[provider.id]
        let shownBefore = Set(snapshots.first { $0.id == provider.id }?.activeIncidents.map(\.id) ?? [])

        if let idx = snapshots.firstIndex(where: { $0.id == provider.id }) {
            snapshots[idx] = snapshot
        } else {
            snapshots.append(snapshot)
        }

        let earlier = previousIncidents[provider.id] ?? []
        let counted = snapshot.countedIncidents
        let newIncidents = counted.filter { incident in !earlier.contains(where: incident.continues) }
        // An incident that only went quiet has not recovered. When every one
        // that set the earlier status did, the better status is not announced.
        let worst = earlier.filter { $0.impact == previousStatus }
        let wentQuiet = previousStatus.map { snapshot.overallStatus < $0 } == true && !worst.isEmpty
            && worst.allSatisfy { old in parsed.activeIncidents.contains { $0.isQuiet && $0.continues(old) } }

        let awsChanges = current.isAWSArea && !isSimulated ? AWSAnnouncements.changes(from: earlier, to: counted, in: parsed) : []
        let told = awsAnnouncements.hear(awsChanges, in: current.id)
        let untold = awsChanges.filter { !told.contains($0.id) }
        let news = current.isAWSArea && !isSimulated ? AWSAnnouncements.news(in: untold) : newIncidents
        // With nothing open, the feed item that ended names the recovery.
        let ended = parsed.activeIncidents.filter { $0.hasEnded && $0.impact == .operational }
        let named = news.first ?? untold.first?.incident ?? snapshot.activeIncidents.first
            ?? ended.first { shownBefore.contains($0.id) } ?? ended.first
        // Notify on status change (not on first poll, skip if muted).
        // Read mute from the current provider, not the captured one.
        if !current.isMuted, let prev = previousStatus,
           newIncidents.contains(where: { !told.contains($0.id) }) || (prev != snapshot.overallStatus && !wentQuiet),
           let sender = awsAnnouncements.sender(for: awsChanges, told: told, naming: named?.id, in: current,
                                                isBetter: snapshot.overallStatus < prev, among: alertingAWSAreas) {
            let more = news.count > 1 ? " (+\(news.count - 1) more)" : ""
            let changeCount = prev == snapshot.overallStatus ? 1 : recordTransition(for: provider.id)
            notifier.notify(
                providerId: sender.id,
                provider: sender.name,
                from: prev,
                to: snapshot.overallStatus,
                incident: named.map { $0.name + more },
                recentChangeCount: changeCount
            )
        }

        if !wentQuiet {
            recordRecovery(for: provider.id, from: previousStatus, to: snapshot.overallStatus)
        }
        previousStatuses[provider.id] = snapshot.overallStatus
        if !isSimulated { previousIncidents[provider.id] = counted }
        recalcWorstStatus()
        onPollCycleComplete?()
    }

    #if DEBUG
    /// Shows a made-up status, with an incident to go with a bad one, until
    /// the next poll.
    func simulate(_ status: ComponentStatus, for id: UUID) {
        guard let provider = providers.first(where: { $0.id == id }) else { return }
        let incident = IncidentSnapshot(
            id: "simulated", name: "Simulated \(status.label)", impact: status, status: "investigating",
            latestUpdate: "This incident is simulated.", updatedAt: now())
        applySnapshot(ProviderSnapshot(
            id: id, name: provider.name, overallStatus: status,
            components: snapshots.first { $0.id == id }?.components ?? [],
            activeIncidents: status == .operational ? [] : [incident],
            lastUpdated: now(), error: nil), for: provider, isSimulated: true)
    }
    #endif

    func recordRecovery(for id: UUID, from previous: ComponentStatus?, to current: ComponentStatus) {
        recovery.record(for: id, from: previous, to: current)
    }

    /// Appends a transition timestamp for `id`, drops entries older than 1
    /// hour, and returns the count within that window. Caller uses this to
    /// annotate the notification body so flap frequency is visible to the
    /// user even though Notification Center coalesces on identifier.
    private func recordTransition(for id: UUID) -> Int {
        let cutoff = now().addingTimeInterval(-3600)
        var times = (transitionTimes[id] ?? []).filter { $0 >= cutoff }
        times.append(now())
        transitionTimes[id] = times
        return times.count
    }

    /// Marks a provider's snapshot as errored while preserving the last-good
    /// status/components/incidents. This way a transient parse or network
    /// failure mid-incident doesn't wipe user-visible state back to green.
    private func updateSnapshot(for provider: Provider, error: PollError) {
        guard providers.contains(where: { $0.id == provider.id }) else { return }

        let snapshot: ProviderSnapshot
        if let idx = snapshots.firstIndex(where: { $0.id == provider.id }) {
            let prior = snapshots[idx]
            snapshot = ProviderSnapshot(
                id: prior.id,
                name: provider.name,
                overallStatus: prior.error == nil ? prior.overallStatus : .unknown,
                components: prior.error == nil ? prior.components : [],
                activeIncidents: prior.error == nil ? prior.activeIncidents : [],
                lastUpdated: prior.lastUpdated, // keep last-known-good time
                error: error,
                ignoredIncidents: prior.error == nil ? prior.ignoredIncidents : [],
                autoIgnoredIds: prior.error == nil ? prior.autoIgnoredIds : [],
                newUpdateIds: prior.error == nil ? prior.newUpdateIds : []
            )
            snapshots[idx] = snapshot
        } else {
            snapshot = ProviderSnapshot(
                id: provider.id,
                name: provider.name,
                overallStatus: .unknown,
                components: [],
                activeIncidents: [],
                lastUpdated: nil,
                error: error
            )
            snapshots.append(snapshot)
        }
        recalcWorstStatus()
        onPollCycleComplete?()
    }

    func recalcWorstStatus() {
        let muted = mutedIds
        // Include errored snapshots: they carry the last-good overallStatus,
        // and `.unknown` (no prior data) surfaces above "operational" but is
        // overridden by any real degraded/outage state.
        let newStatus = snapshots
            .filter { !muted.contains($0.id) }
            .max { Self.iconRank($0) < Self.iconRank($1) }?
            .overallStatus ?? .operational
        if newStatus != worstStatus {
            worstStatus = newStatus
            onWorstStatusChanged?(newStatus)
        }
        onStatusRecalculated?()
    }

    /// Which status the menu bar icon shows. `severity` ranks maintenance with
    /// degraded and above unknown, but here any issue outranks planned work.
    private static func iconRank(_ snapshot: ProviderSnapshot) -> Int {
        switch snapshot.overallStatus {
        case .operational: return 0
        case .unknown: return snapshot.error == nil ? 3 : 1
        case .underMaintenance: return 2
        case .degradedPerformance: return 4
        case .partialOutage: return 5
        case .majorOutage: return 6
        }
    }

    /// Nil before the first check.
    var statusSummary: StatusSummary? {
        StatusSummary(snapshots: snapshots, mutedIds: mutedIds, worst: worstStatus)
    }

    /// The latest recovery the user hasn't seen, once everything works. Muted
    /// services don't count, and removing, muting, or ignoring a problem is not
    /// a recovery.
    var allClear: Date? {
        guard statusSummary?.mark == .dot(.operational) else { return nil }
        let watched = providers.filter { !$0.isMuted }.map(\.id)
        // After a launch, the first services checked say nothing about the rest.
        guard Set(snapshots.map(\.id)).isSuperset(of: watched) else { return nil }
        return watched.compactMap { recovery.unseenRecovery(for: $0) }.max()
    }

    var menuBarTooltip: String {
        statusSummary.map { "Nazar — \($0.text)" } ?? "Nazar"
    }

    private var mutedIds: Set<UUID> {
        Set(providers.filter(\.isMuted).map(\.id))
    }

    /// Count of providers whose most recent poll failed.
    var unreachableCount: Int {
        snapshots.filter { $0.error != nil }.count
    }
}
