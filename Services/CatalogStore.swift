import Foundation
import Observation
import OSLog

private let logger = Logger(subsystem: Bundle.main.bundleIdentifier ?? "StatusMonitor", category: "catalog")

/// Owns the live service catalog. It starts from the cached hosted copy, or
/// the bundled one when there is no usable cache, and `refresh()` replaces it
/// with the hosted copy at `remoteURL`. Every copy goes through
/// `Catalog.decode`, so a bad file never replaces a good catalog.
@MainActor
@Observable
final class CatalogStore {
    nonisolated static let remoteURL = URL(string: "https://usenazar.com/catalog/v1.json")!

    private static let refreshInterval: Duration = .seconds(6 * 3600)
    private static let retryInterval: Duration = .seconds(3600)

    private static let maxBytes = 5_000_000

    enum RefreshError: Error {
        case badStatus(Int)
        case tooLarge(Int)
    }

    private(set) var catalog: Catalog

    /// Fires after a refresh changed the catalog. StatusManager uses it to
    /// move catalog services to their new feed.
    @ObservationIgnored var onChange: (() -> Void)?

    @ObservationIgnored private let cacheURL: URL?
    @ObservationIgnored private let session: URLSession
    @ObservationIgnored private let remoteURL: URL
    @ObservationIgnored private var refreshTask: Task<Void, Never>?
    /// The hosted file's ETag, kept beside the cache and loaded only with
    /// it, so a 304 always means "the catalog in memory is current".
    @ObservationIgnored private var etag: String?

    /// The build number is in the file name so a cache written by an older
    /// build never beats the catalog bundled with a newer one.
    nonisolated static var defaultCacheURL: URL? {
        guard let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first else { return nil }
        let bundleId = Bundle.main.bundleIdentifier ?? "StatusMonitor"
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "0"
        return caches
            .appendingPathComponent(bundleId, isDirectory: true)
            .appendingPathComponent("catalog-\(build).json")
    }

    init(
        bundled: Catalog,
        cacheURL: URL? = CatalogStore.defaultCacheURL,
        session: URLSession = StatusManager.defaultSession,
        remoteURL: URL = CatalogStore.remoteURL
    ) {
        self.cacheURL = cacheURL
        self.session = session
        self.remoteURL = remoteURL
        if let cacheURL,
           let data = try? Data(contentsOf: cacheURL),
           let cached = try? Catalog.decode(data) {
            catalog = cached
            etag = try? String(contentsOf: Self.etagURL(for: cacheURL), encoding: .utf8)
        } else {
            catalog = bundled
        }
    }

    convenience init() {
        self.init(bundled: .bundled)
    }

    // Same back-deployed MainActor deinit workaround as StatusManager.
    #if compiler(>=6.2)
    nonisolated deinit {}
    #endif

    /// Fetches the hosted catalog, sending the last ETag so an unchanged
    /// file costs a bodiless 304. Throws on a network error, any other
    /// non-200 status, an oversized body or a file with no usable entry, and
    /// leaves the current catalog in place.
    func refresh() async throws {
        var request = URLRequest(url: remoteURL)
        if let etag { request.setValue(etag, forHTTPHeaderField: "If-None-Match") }
        let (data, response) = try await session.data(for: request)
        let http = response as? HTTPURLResponse
        let status = http?.statusCode ?? 0
        if status == 304 {
            logger.notice("Catalog is current: not modified")
            return
        }
        guard status == 200 else { throw RefreshError.badStatus(status) }
        guard data.count <= Self.maxBytes else { throw RefreshError.tooLarge(data.count) }
        let fetched = try Catalog.decode(data)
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

    /// Refreshes now and then every 6 hours, retrying hourly after a failure. Calling
    /// it again does nothing. A sleeping Mac refreshes soon after it wakes,
    /// because the sleep runs on a clock that keeps counting while asleep.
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
    /// unless `startRefreshing()` turned remote updates on.
    func checkNow() {
        guard refreshTask != nil else { return }
        Task { _ = await refreshOnce() }
    }

    private func refreshOnce() async -> Duration {
        do {
            try await refresh()
            return Self.refreshInterval
        } catch {
            logger.error("Catalog refresh failed: \(error.localizedDescription)")
            return Self.retryInterval
        }
    }

    private static func etagURL(for cacheURL: URL) -> URL {
        cacheURL.deletingPathExtension().appendingPathExtension("etag")
    }

    /// Writes the fetched file and its ETag, and deletes files left by
    /// other builds.
    private func writeCache(_ data: Data) {
        guard let cacheURL else { return }
        let directory = cacheURL.deletingLastPathComponent()
        let etagURL = Self.etagURL(for: cacheURL)
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try? FileManager.default.removeItem(at: etagURL)
            try data.write(to: cacheURL, options: .atomic)
            if let etag { try Data(etag.utf8).write(to: etagURL, options: .atomic) }
            let keep: Set = [cacheURL.lastPathComponent, etagURL.lastPathComponent]
            let siblings = try FileManager.default.contentsOfDirectory(atPath: directory.path)
            for name in siblings where name.hasPrefix("catalog-") && !keep.contains(name) {
                try? FileManager.default.removeItem(at: directory.appendingPathComponent(name))
            }
        } catch {
            logger.error("Failed to cache catalog: \(error.localizedDescription)")
        }
    }
}
