import Foundation
import Observation
import OSLog

private let logger = Logger(subsystem: Bundle.main.bundleIdentifier ?? "StatusMonitor", category: "catalog")

/// Owns the live service catalog. It starts from the cached hosted copy, or
/// the bundled one when the cache is missing, bad or long out of date, and
/// `refresh()` replaces it with the hosted copy at `remoteURL`. Every copy
/// goes through `Catalog.decode`, so a bad file never replaces a good catalog.
@MainActor
@Observable
final class CatalogStore {
    nonisolated static let remoteURL = URL(string: "https://usenazar.com/catalog/v1.json")!

    private static let refreshInterval: Duration = .seconds(6 * 3600)
    private static let retryInterval: Duration = .seconds(3600)

    private static let maxBytes = 5_000_000

    /// How long before the bundled file was written the host can last have
    /// confirmed the cache. A release is built from a tag, days after which a
    /// hosted fix can already be cached, so dates this close don't show that
    /// the bundled copy is newer.
    private static let cacheLead: TimeInterval = 30 * 24 * 3600

    enum RefreshError: Error {
        case badStatus(Int)
        case tooLarge(Int)
        case tooFewEntries(Int)
    }

    private(set) var catalog: Catalog

    /// Fires after a refresh changed the catalog. StatusManager uses it to
    /// move catalog services to their new feed.
    @ObservationIgnored var onChange: (() -> Void)?

    @ObservationIgnored private let cacheURL: URL?
    @ObservationIgnored private let session: URLSession
    @ObservationIgnored private let remoteURL: URL
    @ObservationIgnored private var refreshTask: Task<Void, Never>?
    @ObservationIgnored private var isChecking = false
    /// The hosted file's ETag, kept beside the cache and loaded only with it,
    /// so a 304 always means the catalog in memory and the cache are current.
    @ObservationIgnored private var etag: String?

    /// In Application Support, not Caches: losing the file would put services
    /// back on the bundled catalog's older feeds until the next fetch.
    nonisolated static var defaultCacheURL: URL? {
        guard let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else { return nil }
        return support
            .appendingPathComponent(Bundle.main.bundleIdentifier ?? "StatusMonitor", isDirectory: true)
            .appendingPathComponent("catalog.json")
    }

    /// The cache wins over the bundled copy unless the host last confirmed it
    /// more than `cacheLead` before `bundledDate`. So an app update doesn't
    /// undo a hosted fix, and still helps an app that cannot reach the host.
    init(
        bundled: Catalog,
        bundledDate: Date? = Catalog.bundledDate,
        cacheURL: URL? = CatalogStore.defaultCacheURL,
        session: URLSession = StatusManager.defaultSession,
        remoteURL: URL = CatalogStore.remoteURL
    ) {
        self.cacheURL = cacheURL
        self.session = session
        self.remoteURL = remoteURL
        if let cacheURL,
           let confirmed = Self.modificationDate(of: cacheURL),
           confirmed.addingTimeInterval(Self.cacheLead) > bundledDate ?? .distantPast,
           let data = try? Data(contentsOf: cacheURL),
           let cached = try? Catalog.decode(data) {
            catalog = cached
            etag = try? String(contentsOf: Self.etagURL(for: cacheURL), encoding: .utf8)
        } else {
            catalog = bundled
        }
    }

    /// The app's store. Debug builds have no cache, so a local catalog edit
    /// always shows up.
    convenience init() {
        #if DEBUG
        self.init(bundled: .bundled, cacheURL: nil)
        #else
        self.init(bundled: .bundled)
        #endif
    }

    // Same back-deployed MainActor deinit workaround as StatusManager.
    #if compiler(>=6.2)
    nonisolated deinit {}
    #endif

    /// Fetches the hosted catalog, sending the last ETag so an unchanged
    /// file costs a bodiless 304. Throws on a network error, any other
    /// non-200 status, an oversized body or a file with no usable entry or
    /// less than half of the current catalog's, and leaves the current
    /// catalog in place.
    func refresh() async throws {
        var request = URLRequest(url: remoteURL)
        if let etag { request.setValue(etag, forHTTPHeaderField: "If-None-Match") }
        let (data, response) = try await session.data(for: request)
        let http = response as? HTTPURLResponse
        let status = http?.statusCode ?? 0
        if status == 304 {
            if let cacheURL {
                try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: cacheURL.path)
            }
            logger.notice("Catalog is current: not modified")
            return
        }
        guard status == 200 else { throw RefreshError.badStatus(status) }
        guard data.count <= Self.maxBytes else { throw RefreshError.tooLarge(data.count) }
        let fetched = try Catalog.decode(data)
        guard fetched.entries.count * 2 >= catalog.entries.count else {
            throw RefreshError.tooFewEntries(fetched.entries.count)
        }
        etag = http?.value(forHTTPHeaderField: "ETag")
        writeCache(data)
        guard fetched.entries != catalog.entries else {
            logger.notice("Catalog is current: \(fetched.entries.count) entries")
            return
        }
        catalog = fetched
        logger.notice("Catalog updated: \(fetched.entries.count) entries")
        onChange?()
    }

    /// Refreshes now and then every 6 hours, retrying hourly after a
    /// failure. Calling it again does nothing. A sleeping Mac refreshes soon
    /// after it wakes, because the sleep runs on a clock that keeps counting
    /// while asleep.
    func startRefreshing() {
        guard refreshTask == nil else { return }
        refreshTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let delay = await self?.refreshOnce() else { return }
                try? await Task.sleep(for: delay, clock: .continuous)
            }
        }
    }

    /// Checks now, for a refresh the user asked for, so a catalog fix that
    /// just shipped doesn't wait for the next scheduled check. Does nothing
    /// while a check is running, or unless `startRefreshing()` turned remote
    /// updates on.
    func checkNow() {
        guard refreshTask != nil else { return }
        Task {
            guard !isChecking else { return }
            _ = await refreshOnce()
        }
    }

    private func refreshOnce() async -> Duration {
        isChecking = true
        defer { isChecking = false }
        do {
            try await refresh()
            return Self.refreshInterval
        } catch {
            logger.error("Catalog refresh failed: \(error.localizedDescription)")
            return Self.retryInterval
        }
    }

    nonisolated static func modificationDate(of url: URL) -> Date? {
        try? FileManager.default.attributesOfItem(atPath: url.path)[.modificationDate] as? Date
    }

    private static func etagURL(for cacheURL: URL) -> URL {
        cacheURL.deletingPathExtension().appendingPathExtension("etag")
    }

    /// Writes the fetched file and its ETag. The old ETag goes first, so a
    /// crash in between never pairs it with the new file. A failed write drops
    /// the ETag, so the next check fetches the file again and retries the write.
    private func writeCache(_ data: Data) {
        guard let cacheURL else { return }
        let directory = cacheURL.deletingLastPathComponent()
        let etagURL = Self.etagURL(for: cacheURL)
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try? FileManager.default.removeItem(at: etagURL)
            try data.write(to: cacheURL, options: .atomic)
            if let etag { try Data(etag.utf8).write(to: etagURL, options: .atomic) }
        } catch {
            etag = nil
            logger.error("Failed to cache catalog: \(error.localizedDescription)")
        }
    }
}
