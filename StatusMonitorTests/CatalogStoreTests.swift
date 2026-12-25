import XCTest
@testable import StatusMonitor

@MainActor
final class CatalogStoreTests: XCTestCase {

    private func entryJSON(
        id: String = "a",
        name: String = "Alpha",
        url: String = "https://status.alpha.example",
        type: String = "statuspage",
        extra: String = ""
    ) -> String {
        #"{"id":"\#(id)","name":"\#(name)","base_url":"\#(url)","type":"\#(type)","category":"Dev","platform":"atlassian"\#(extra)}"#
    }

    private func catalogData(_ elements: [String]) -> Data {
        Data("[\(elements.joined(separator: ","))]".utf8)
    }

    private func makeTempDirectory() -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("catalog-store-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        return dir
    }

    private func makeSession() -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [StubURLProtocol.self]
        return URLSession(configuration: config)
    }

    override func tearDown() {
        StubURLProtocol.clearStubs()
        super.tearDown()
    }

    // MARK: - decode

    func testDecodeSkipsUnknownTypeAndIgnoresUnknownKeys() throws {
        let data = catalogData([
            entryJSON(id: "a", extra: #","future_field":{"x":1}"#),
            entryJSON(id: "b", name: "Beta", type: "carrier-pigeon"),
            entryJSON(id: "c", name: "Gamma"),
        ])
        let catalog = try Catalog.decode(data)
        XCTAssertEqual(catalog.entries.map(\.id), ["a", "c"])
    }

    func testDecodeSkipsUnusableEntries() throws {
        let data = catalogData([
            entryJSON(id: "ok"),
            entryJSON(id: "plain", name: "Plain", url: "http://status.plain.example"),
            entryJSON(id: "nohost", name: "NoHost", url: "https://"),
            entryJSON(id: "", name: "NoId"),
            entryJSON(id: "noname", name: ""),
            entryJSON(id: "apple", name: "Apple", url: "https://status.apple.example", type: "apple"),
            entryJSON(id: "slack", name: "Slack", url: "https://status.slack.example", type: "slack"),
            "42",
        ])
        let catalog = try Catalog.decode(data)
        XCTAssertEqual(catalog.entries.map(\.id), ["ok"])
    }

    func testDecodeKeepsTheFirstEntryWithAnId() throws {
        let data = catalogData([
            entryJSON(id: "a", name: "Zeta", url: "https://status.first.example"),
            entryJSON(id: "a", name: "Alpha", url: "https://status.second.example"),
        ])
        XCTAssertEqual(try Catalog.decode(data).entries.map(\.baseURL), ["https://status.first.example"])
    }

    func testDecodeThrowsWithoutUsableEntries() {
        XCTAssertThrowsError(try Catalog.decode(Data("[]".utf8)))
        XCTAssertThrowsError(try Catalog.decode(Data(#"{"entries":[]}"#.utf8)))
        XCTAssertThrowsError(try Catalog.decode(Data("not json".utf8)))
        XCTAssertThrowsError(try Catalog.decode(catalogData([entryJSON(type: "carrier-pigeon")])))
    }

    func testEveryBundledEntryDecodes() throws {
        let url = try XCTUnwrap(Bundle.main.url(forResource: "catalog", withExtension: "json"))
        let raw = try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [Any]
        XCTAssertEqual(try XCTUnwrap(raw).count, Catalog.bundled.entries.count,
                       "catalog.json has entries this build skips")
    }

    // MARK: - init

    func testValidCacheWinsOverBundled() throws {
        let cacheURL = makeTempDirectory().appendingPathComponent("catalog.json")
        try catalogData([entryJSON(id: "cached", name: "Cached")]).write(to: cacheURL)
        let store = CatalogStore(bundled: .bundled, cacheURL: cacheURL, session: makeSession())
        XCTAssertEqual(store.catalog.entries.map(\.id), ["cached"])
    }

    func testBundledCatalogWinsOnlyOverALongOutdatedCache() throws {
        let cacheURL = makeTempDirectory().appendingPathComponent("catalog.json")
        try catalogData([entryJSON(id: "cached", name: "Cached")]).write(to: cacheURL)
        let fetchedAt = try XCTUnwrap(CatalogStore.modificationDate(of: cacheURL))
        func launch(builtAt: Date) -> [String] {
            CatalogStore(bundled: makeStore().catalog, bundledDate: builtAt, cacheURL: cacheURL, session: makeSession())
                .catalog.entries.map(\.id)
        }
        let day: TimeInterval = 24 * 3600
        XCTAssertEqual(launch(builtAt: fetchedAt.addingTimeInterval(-day)), ["cached"])
        XCTAssertEqual(launch(builtAt: fetchedAt.addingTimeInterval(7 * day)), ["cached"],
                       "a release built from an older tag must not undo a hosted fix")
        XCTAssertEqual(launch(builtAt: fetchedAt.addingTimeInterval(31 * day)), ["old"])
    }

    func testBundledCatalogHasADate() throws {
        XCTAssertLessThan(try XCTUnwrap(Catalog.bundledDate), Date())
    }

    func testCorruptCacheFallsBackToBundled() throws {
        let cacheURL = makeTempDirectory().appendingPathComponent("catalog.json")
        try Data("garbage".utf8).write(to: cacheURL)
        let store = CatalogStore(bundled: .bundled, cacheURL: cacheURL, session: makeSession())
        XCTAssertEqual(store.catalog.entries, Catalog.bundled.entries)
    }

    // MARK: - refresh

    private func makeStore(cacheURL: URL? = nil) -> CatalogStore {
        CatalogStore(
            bundled: Catalog(entries: [CatalogEntry(id: "old", name: "Old", baseURL: "https://status.old.example",
                                                    type: .statuspage, category: "Dev", platform: "atlassian")]),
            cacheURL: cacheURL,
            session: makeSession(),
            remoteURL: remote
        )
    }

    private let remote = URL(string: "https://catalog.test/catalog.json")!

    private func assertRefreshThrows(_ store: CatalogStore, _ message: String, line: UInt = #line) async {
        do {
            try await store.refresh()
            XCTFail("expected a throw: \(message)", line: line)
        } catch {}
    }

    func testRefreshUpdatesCatalogWritesCacheAndNotifiesOnce() async throws {
        let cacheURL = makeTempDirectory().appendingPathComponent("catalog.json")
        let store = makeStore(cacheURL: cacheURL)
        var changes = 0
        store.onChange = { changes += 1 }

        let body = catalogData([entryJSON(id: "new", name: "New")])
        StubURLProtocol.register(url: remote, response: (body, 200))
        try await store.refresh()

        XCTAssertEqual(store.catalog.entries.map(\.id), ["new"])
        XCTAssertEqual(changes, 1)
        XCTAssertEqual(try Data(contentsOf: cacheURL), body)

        try await store.refresh()
        XCTAssertEqual(changes, 1, "an unchanged catalog does not notify")
    }

    func testRefreshFailuresLeaveCatalogUnchanged() async throws {
        let store = makeStore()
        var changes = 0
        store.onChange = { changes += 1 }

        StubURLProtocol.register(url: remote, response: (catalogData([entryJSON()]), 500))
        await assertRefreshThrows(store, "HTTP 500")

        StubURLProtocol.register(url: remote, response: (Data("[]".utf8), 200))
        await assertRefreshThrows(store, "empty catalog")

        StubURLProtocol.register(url: remote, response: (Data("nope".utf8), 200))
        await assertRefreshThrows(store, "invalid JSON")

        let padding = String(repeating: " ", count: 5_000_000)
        StubURLProtocol.register(url: remote, response: (catalogData([entryJSON() + padding]), 200))
        await assertRefreshThrows(store, "oversized body")

        XCTAssertEqual(store.catalog.entries.map(\.id), ["old"])
        XCTAssertEqual(changes, 0)
    }

    func testRefreshRejectsAFileMissingMostEntries() async throws {
        let store = CatalogStore(bundled: try Catalog.decode(catalogData((1...4).map { entryJSON(id: "\($0)", name: "S\($0)") })),
                                 cacheURL: nil, session: makeSession(), remoteURL: remote)
        StubURLProtocol.register(url: remote, response: (catalogData([entryJSON(id: "1", name: "S1")]), 200))
        await assertRefreshThrows(store, "one entry of four")
        XCTAssertEqual(store.catalog.entries.count, 4)

        StubURLProtocol.register(url: remote, response: (catalogData([entryJSON(id: "1", name: "S1"), entryJSON(id: "2", name: "S2")]), 200))
        try await store.refresh()
        XCTAssertEqual(store.catalog.entries.count, 2)
    }

    // MARK: - ETag

    private func makeHostedStore(cacheURL: URL?) -> CatalogStore {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [FakeCatalogHost.self]
        return CatalogStore(bundled: makeStore().catalog, cacheURL: cacheURL,
                            session: URLSession(configuration: config), remoteURL: remote)
    }

    func testUnchangedFileIsANotModifiedCheck() async throws {
        FakeCatalogHost.serve(catalogData([entryJSON(id: "new", name: "New")]), etag: #""v1""#)
        let store = makeHostedStore(cacheURL: nil)
        var changes = 0
        store.onChange = { changes += 1 }

        try await store.refresh()
        try await store.refresh()

        XCTAssertEqual(FakeCatalogHost.ifNoneMatchSent, [nil, #""v1""#])
        XCTAssertEqual(FakeCatalogHost.statusesServed, [200, 304])
        XCTAssertEqual(store.catalog.entries.map(\.id), ["new"])
        XCTAssertEqual(changes, 1)
    }

    func testETagIsKeptWithTheCacheAcrossLaunches() async throws {
        let cacheURL = makeTempDirectory().appendingPathComponent("catalog.json")
        FakeCatalogHost.serve(catalogData([entryJSON(id: "new", name: "New")]), etag: #""v1""#)
        try await makeHostedStore(cacheURL: cacheURL).refresh()

        let relaunched = makeHostedStore(cacheURL: cacheURL)
        XCTAssertEqual(relaunched.catalog.entries.map(\.id), ["new"])
        FakeCatalogHost.serve(catalogData([entryJSON(id: "newer", name: "Newer")]), etag: #""v2""#)
        try await relaunched.refresh()

        XCTAssertEqual(FakeCatalogHost.ifNoneMatchSent, [#""v1""#])
        XCTAssertEqual(relaunched.catalog.entries.map(\.id), ["newer"])
    }

    func testNotModifiedConfirmsTheCache() async throws {
        let cacheURL = makeTempDirectory().appendingPathComponent("catalog.json")
        FakeCatalogHost.serve(catalogData([entryJSON(id: "new", name: "New")]), etag: #""v1""#)
        let store = makeHostedStore(cacheURL: cacheURL)
        try await store.refresh()
        let longAgo = Date(timeIntervalSinceNow: -90 * 24 * 3600)
        try FileManager.default.setAttributes([.modificationDate: longAgo], ofItemAtPath: cacheURL.path)

        try await store.refresh()

        XCTAssertEqual(FakeCatalogHost.statusesServed, [200, 304])
        XCTAssertGreaterThan(try XCTUnwrap(CatalogStore.modificationDate(of: cacheURL)), Date(timeIntervalSinceNow: -60))
    }

    func testFailedCacheWriteIsRetriedByTheNextCheck() async throws {
        let cacheURL = makeTempDirectory().appendingPathComponent("catalog.json")
        // A folder at the cache's path makes the write fail.
        try FileManager.default.createDirectory(at: cacheURL.appendingPathComponent("blocker"), withIntermediateDirectories: true)
        FakeCatalogHost.serve(catalogData([entryJSON(id: "new", name: "New")]), etag: #""v1""#)
        let store = makeHostedStore(cacheURL: cacheURL)
        try await store.refresh()
        try FileManager.default.removeItem(at: cacheURL)

        try await store.refresh()

        XCTAssertEqual(FakeCatalogHost.statusesServed, [200, 200], "a 304 would confirm a cache that was never written")
        XCTAssertEqual(makeHostedStore(cacheURL: cacheURL).catalog.entries.map(\.id), ["new"])
    }

    func testETagWithoutCacheIsNotUsed() async throws {
        let cacheURL = makeTempDirectory().appendingPathComponent("catalog.json")
        try Data(#""v1""#.utf8).write(to: cacheURL.deletingPathExtension().appendingPathExtension("etag"))
        FakeCatalogHost.serve(catalogData([entryJSON(id: "new", name: "New")]), etag: #""v1""#)

        let store = makeHostedStore(cacheURL: cacheURL)
        try await store.refresh()

        XCTAssertEqual(FakeCatalogHost.ifNoneMatchSent, [nil], "a 304 would keep the bundled catalog")
        XCTAssertEqual(store.catalog.entries.map(\.id), ["new"])
    }

    func testRefreshNowChecksTheCatalogOnceRefreshingStarted() async throws {
        FakeCatalogHost.serve(catalogData([entryJSON(id: "new", name: "New")]), etag: #""v1""#)
        let store = makeHostedStore(cacheURL: nil)
        let manager = StatusManager(session: makeSession(), catalogStore: store, notifier: StatusManagerPersistenceTests.NoopNotifier(), defaults: makeDefaults())
        manager.refreshNow()
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(FakeCatalogHost.statusesServed, [])

        store.startRefreshing()
        try await waitUntil { FakeCatalogHost.statusesServed == [200] && store.catalog.entries.first?.id == "new" }
        try await Task.sleep(for: .milliseconds(50))
        manager.refreshNow()
        manager.refreshNow()
        try await waitUntil { FakeCatalogHost.statusesServed.count > 1 }
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(FakeCatalogHost.statusesServed, [200, 304], "overlapping checks run once")
    }

    private func waitUntil(_ condition: () -> Bool, line: UInt = #line) async throws {
        for _ in 0..<100 {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTFail("timed out", line: line)
    }

    // MARK: - StatusManager

    private func makeDefaults() -> UserDefaults {
        let suiteName = "catalog-store-\(UUID().uuidString)"
        addTeardownBlock { UserDefaults().removePersistentDomain(forName: suiteName) }
        return UserDefaults(suiteName: suiteName)!
    }

    func testMovedServiceIsPolledAtItsNewFeed() async throws {
        let store = makeStore()
        let manager = StatusManager(session: makeSession(), catalogStore: store, notifier: StatusManagerPersistenceTests.NoopNotifier(), defaults: makeDefaults())
        manager.providers = [Provider(from: store.catalog.entries[0])]
        manager.startPolling()
        defer { manager.stopPolling() }

        let body = catalogData([entryJSON(id: "old", name: "Old", url: "https://status.moved.example")])
        StubURLProtocol.register(url: remote, response: (body, 200))
        StubURLProtocol.register(url: URL(string: "https://status.moved.example/api/v2/summary.json")!, response: (Self.outage, 200))
        try await store.refresh()

        try await waitUntil { manager.snapshots.first?.overallStatus == .majorOutage && manager.snapshots.first?.error == nil }
    }

    func testAddingAnEntryHeldFromBeforeARefreshUsesTheNewFeed() async throws {
        let store = makeStore()
        let manager = StatusManager(session: makeSession(), catalogStore: store, notifier: StatusManagerPersistenceTests.NoopNotifier(), defaults: makeDefaults())
        let held = store.catalog.entries[0]
        let body = catalogData([entryJSON(id: "old", name: "Old", url: "https://status.moved.example")])
        StubURLProtocol.register(url: remote, response: (body, 200))
        try await store.refresh()

        XCTAssertTrue(manager.addProvider(Provider(from: held)))
        defer { manager.stopPolling() }
        XCTAssertEqual(manager.providers.map(\.baseURL), ["https://status.moved.example"])
    }

    func testScopeChangeIsNotReportedAsARecovery() async throws {
        let page = URL(string: "https://status.old.example/api/v2/summary.json")!
        StubURLProtocol.register(url: page, response: (Self.outage, 200))
        let store = makeStore()
        let spy = StatusManagerPollTests.NotificationSpy()
        let manager = StatusManager(session: makeSession(), catalogStore: store, notifier: spy, defaults: makeDefaults())
        manager.providers = [Provider(from: store.catalog.entries[0])]
        await manager.poll(provider: manager.providers[0])
        XCTAssertEqual(manager.snapshots.first?.overallStatus, .majorOutage)

        // The page's outage is in c1; the entry now follows only c2.
        let body = catalogData([entryJSON(id: "old", name: "Old", url: "https://status.old.example", extra: #","component_ids":["c2"]"#)])
        StubURLProtocol.register(url: remote, response: (body, 200))
        try await store.refresh()
        XCTAssertTrue(manager.snapshots.isEmpty, "the whole page's outage is not this service's")

        await manager.poll(provider: manager.providers[0])
        XCTAssertEqual(manager.snapshots.first?.overallStatus, .operational)
        XCTAssertEqual(spy.calls, [])
        XCTAssertNil(manager.recentRecovery(for: manager.providers[0].id))
    }

    func testScopeSurvivesARelaunchWithoutTheEntry() async throws {
        let defaults = makeDefaults()
        func launch(_ catalog: Catalog) -> StatusManager {
            StatusManager(session: makeSession(), catalogStore: CatalogStore(bundled: catalog, cacheURL: nil),
                          notifier: StatusManagerPersistenceTests.NoopNotifier(), defaults: defaults)
        }
        let scoped = try Catalog.decode(catalogData([entryJSON(extra: #","component_ids":["c2"]"#)]))
        // Saved by an app version that did not save the scope.
        var saved = Provider(from: scoped.entries[0])
        saved.componentIds = nil
        defaults.set(try JSONEncoder().encode([saved]), forKey: "providers")

        XCTAssertEqual(launch(scoped).providers.map(\.componentIds), [["c2"]])
        XCTAssertEqual(launch(makeStore().catalog).providers.map(\.componentIds), [["c2"]])
    }

    /// The service moves while the old feed's response is on its way.
    func testLateResultFromTheOldFeedIsDropped() async throws {
        for body in [Self.outage, nil] {
            let config = URLSessionConfiguration.ephemeral
            config.protocolClasses = [MidRequestURLProtocol.self]
            let manager = StatusManager(session: URLSession(configuration: config), catalogStore: makeStore(),
                                        notifier: StatusManagerPersistenceTests.NoopNotifier(), defaults: makeDefaults())
            let old = Provider(name: "Old", baseURL: "https://status.old.example")
            manager.providers = [old]
            MidRequestURLProtocol.body = body
            MidRequestURLProtocol.duringRequest = { manager.providers[0].baseURL = "https://status.moved.example" }

            await manager.poll(provider: old)

            XCTAssertEqual(manager.providers[0].baseURL, "https://status.moved.example")
            XCTAssertTrue(manager.snapshots.isEmpty, body == nil ? "failed request" : "outage response")
        }
        MidRequestURLProtocol.duringRequest = nil
    }

    private static let outage = Data(#"""
    {"page": {"name": "Moved", "url": "https://status.moved.example"},
     "status": {"indicator": "critical", "description": "Major Outage"},
     "components": [{"id": "c1", "name": "API", "status": "major_outage"},
                    {"id": "c2", "name": "Docs", "status": "operational"}],
     "incidents": [], "scheduled_maintenances": []}
    """#.utf8)

    func testProviderFollowsCatalogChange() async throws {
        let defaults = makeDefaults()
        let store = makeStore()
        let manager = StatusManager(session: makeSession(), catalogStore: store, notifier: StatusManagerPersistenceTests.NoopNotifier(), defaults: defaults)
        manager.providers = [Provider(from: store.catalog.entries[0])]
        manager.saveProviders()

        let body = catalogData([entryJSON(id: "old", name: "Old", url: "https://status.moved.example")])
        StubURLProtocol.register(url: remote, response: (body, 200))
        try await store.refresh()

        XCTAssertEqual(manager.providers[0].baseURL, "https://status.moved.example")
        let saved = try JSONDecoder().decode([Provider].self, from: try XCTUnwrap(defaults.data(forKey: "providers")))
        XCTAssertEqual(saved[0].baseURL, "https://status.moved.example")
    }
}

/// A static file host: answers 304 when If-None-Match matches its ETag,
/// else 200 with the body and ETag.
final class FakeCatalogHost: URLProtocol {
    private static let lock = NSLock()
    private static var body = Data()
    private static var etag = ""
    private static var sent: [String?] = []
    private static var served: [Int] = []

    static var ifNoneMatchSent: [String?] {
        lock.lock(); defer { lock.unlock() }
        return sent
    }
    static var statusesServed: [Int] {
        lock.lock(); defer { lock.unlock() }
        return served
    }

    static func serve(_ data: Data, etag: String) {
        lock.lock(); defer { lock.unlock() }
        body = data
        self.etag = etag
        sent = []
        served = []
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        Self.lock.lock()
        let ifNoneMatch = request.value(forHTTPHeaderField: "If-None-Match")
        let status = ifNoneMatch == Self.etag ? 304 : 200
        Self.sent.append(ifNoneMatch)
        Self.served.append(status)
        let body = status == 200 ? Self.body : Data()
        let etag = Self.etag
        Self.lock.unlock()

        let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: "HTTP/1.1",
                                       headerFields: ["ETag": etag, "Content-Type": "application/json"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: body)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

/// Runs `duringRequest` on the main actor before it answers, so a test can
/// change state while a poll is in flight. No body means a failed request.
final class MidRequestURLProtocol: URLProtocol {
    static var duringRequest: (@MainActor () -> Void)?
    static var body: Data?

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let hook = Self.duringRequest
        DispatchQueue.main.sync { MainActor.assumeIsolated { hook?() } }
        guard let body = Self.body else {
            client?.urlProtocol(self, didFailWithError: URLError(.timedOut))
            return
        }
        let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: body)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}
