import Foundation
import os

private let logger = Logger(subsystem: Bundle.main.bundleIdentifier ?? "StatusMonitor", category: "history")

/// Incident history per provider, kept in memory only. A `HistoryFeed` is
/// fetched at most once an hour; Datadog and Better Stack history arrives with
/// every status poll.
@Observable
@MainActor
final class HistoryStore {
    static let refreshInterval: TimeInterval = 3600
    static let maxResponseBytes = 5_000_000
    /// History older than this is not shown: days since would look clear.
    static let maxAge: TimeInterval = 2 * 86_400

    private(set) var intervals: [UUID: [IncidentInterval]] = [:]
    private var attemptedAt: [UUID: Date] = [:]
    /// When the file behind each entry was current.
    private var currentAt: [UUID: Date] = [:]
    /// Providers whose last fetch failed before any history arrived.
    private var failed: Set<UUID> = []
    /// The provider each entry was built for, so a move to another feed
    /// drops history that no longer applies.
    private var builtFor: [UUID: Provider] = [:]

    func history(for id: UUID, current: HistorySeverity? = nil, now: Date) -> ServiceHistory? {
        guard let intervals = intervals[id], let currentAt = currentAt[id],
              now.timeIntervalSince(currentAt) <= Self.maxAge else { return nil }
        return ServiceHistory(intervals: intervals, current: current, now: now)
    }

    /// True until the first fetch of a history feed ends.
    func isLoading(_ provider: Provider) -> Bool {
        provider.historyFeed != nil && intervals[provider.id] == nil && !failed.contains(provider.id)
    }

    /// Nil when the page's history can't be read.
    func record(_ newIntervals: [IncidentInterval]?, for provider: Provider, now: Date) {
        sync(provider)
        intervals[provider.id] = newIntervals
        currentAt[provider.id] = now
    }

    /// History that was read, so that Undo can put back what a removal drops.
    struct Entry {
        fileprivate let intervals: [IncidentInterval]
        fileprivate let currentAt: Date
    }

    func entry(for id: UUID) -> Entry? {
        guard let intervals = intervals[id], let currentAt = currentAt[id] else { return nil }
        return Entry(intervals: intervals, currentAt: currentAt)
    }

    func restore(_ entry: Entry, for provider: Provider) {
        record(entry.intervals, for: provider, now: entry.currentAt)
    }

    func remove(_ id: UUID) {
        intervals.removeValue(forKey: id)
        attemptedAt.removeValue(forKey: id)
        currentAt.removeValue(forKey: id)
        failed.remove(id)
        builtFor.removeValue(forKey: id)
    }

    /// Starts a fetch of the provider's history feed when an hour has passed
    /// since the last attempt. The fetch runs on its own so a status poll
    /// never waits for it. A failed fetch keeps the last good intervals.
    /// `isCurrent` re-checks after the fetch that the provider still exists
    /// on the same feed, so a late result can't land on a stale entry.
    @discardableResult
    func refreshIfNeeded(
        provider: Provider,
        session: URLSession,
        now: Date,
        isCurrent: @escaping @MainActor (Provider) -> Bool
    ) -> Task<Void, Never>? {
        sync(provider)
        guard let feed = provider.historyFeed else { return nil }
        if let last = attemptedAt[provider.id], now.timeIntervalSince(last) < Self.refreshInterval { return nil }
        attemptedAt[provider.id] = now
        return Task { [weak self] in
            let fetched = await Self.fetch(feed, session: session, name: provider.name, now: now)
            guard let self, isCurrent(provider) else { return }
            if let fetched {
                self.intervals[provider.id] = fetched.intervals
                self.currentAt[provider.id] = fetched.currentAt
            } else if self.intervals[provider.id] == nil {
                self.failed.insert(provider.id)
            }
        }
    }

    /// Drops a provider's history when its feed changed since it was built.
    func sync(_ provider: Provider) {
        if let previous = builtFor[provider.id], !previous.pollsSameFeed(as: provider) {
            remove(provider.id)
        }
        builtFor[provider.id] = provider
    }

    private nonisolated static func fetch(_ feed: HistoryFeed, session: URLSession, name: String, now: Date) async -> (intervals: [IncidentInterval], currentAt: Date)? {
        do {
            let (data, response) = try await session.data(from: feed.url)
            guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
                let code = (response as? HTTPURLResponse)?.statusCode ?? -1
                logger.warning("History fetch for \(name) returned HTTP \(code)")
                return nil
            }
            guard data.count <= maxResponseBytes else {
                logger.warning("History response too large for \(name): \(data.count) bytes")
                return nil
            }
            // AWS rewrites its file every few minutes, so an old one means it
            // moved. Other feeds can stay unchanged for as long as nothing breaks.
            let written = feed.url == AWSStatus.historyURL ? http.value(forHTTPHeaderField: "Last-Modified").flatMap(StatusDate.parseHTTP) : nil
            return (try feed.intervals(from: data, now: now), written ?? now)
        } catch {
            logger.warning("History fetch failed for \(name): \(error.localizedDescription)")
            return nil
        }
    }
}
