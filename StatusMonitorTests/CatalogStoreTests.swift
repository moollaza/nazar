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
            "42",
        ])
        let catalog = try Catalog.decode(data)
        XCTAssertEqual(catalog.entries.map(\.id), ["ok"])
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
        let cacheURL = makeTempDirectory().appendingPathComponent("catalog-1.json")
        try catalogData([entryJSON(id: "cached", name: "Cached")]).write(to: cacheURL)
        let store = CatalogStore(bundled: .bundled, cacheURL: cacheURL, session: makeSession())
        XCTAssertEqual(store.catalog.entries.map(\.id), ["cached"])
    }

    func testDefaultCacheIsKeyedToTheBuild() throws {
        let build = try XCTUnwrap(Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String)
        XCTAssertEqual(CatalogStore.defaultCacheURL?.lastPathComponent, "catalog-\(build).json")
    }

    func testCorruptCacheFallsBackToBundled() throws {
        let cacheURL = makeTempDirectory().appendingPathComponent("catalog-1.json")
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
        let cacheURL = makeTempDirectory().appendingPathComponent("catalog-1.json")
        let stale = cacheURL.deletingLastPathComponent().appendingPathComponent("catalog-0.json")
        try Data("old build".utf8).write(to: stale)
        let store = makeStore(cacheURL: cacheURL)
        var changes = 0
        store.onChange = { changes += 1 }

        let body = catalogData([entryJSON(id: "new", name: "New")])
        StubURLProtocol.register(url: remote, response: (body, 200))
        try await store.refresh()

        XCTAssertEqual(store.catalog.entries.map(\.id), ["new"])
        XCTAssertEqual(changes, 1)
        XCTAssertEqual(try Data(contentsOf: cacheURL), body)
        XCTAssertFalse(FileManager.default.fileExists(atPath: stale.path))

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
        let cacheURL = makeTempDirectory().appendingPathComponent("catalog-1.json")
        FakeCatalogHost.serve(catalogData([entryJSON(id: "new", name: "New")]), etag: #""v1""#)
        try await makeHostedStore(cacheURL: cacheURL).refresh()

        let relaunched = makeHostedStore(cacheURL: cacheURL)
        XCTAssertEqual(relaunched.catalog.entries.map(\.id), ["new"])
        FakeCatalogHost.serve(catalogData([entryJSON(id: "newer", name: "Newer")]), etag: #""v2""#)
        try await relaunched.refresh()

        XCTAssertEqual(FakeCatalogHost.ifNoneMatchSent, [#""v1""#])
        XCTAssertEqual(relaunched.catalog.entries.map(\.id), ["newer"])
    }

    func testETagWithoutCacheIsNotUsed() async throws {
        let cacheURL = makeTempDirectory().appendingPathComponent("catalog-1.json")
        try Data(#""v1""#.utf8).write(to: cacheURL.deletingPathExtension().appendingPathExtension("etag"))
        FakeCatalogHost.serve(catalogData([entryJSON(id: "new", name: "New")]), etag: #""v1""#)

        let store = makeHostedStore(cacheURL: cacheURL)
        try await store.refresh()

        XCTAssertEqual(FakeCatalogHost.ifNoneMatchSent, [nil], "a 304 would keep the bundled catalog")
        XCTAssertEqual(store.catalog.entries.map(\.id), ["new"])
    }

    // MARK: - StatusManager

    func testProviderFollowsCatalogChange() async throws {
        let suiteName = "catalog-store-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        addTeardownBlock { UserDefaults().removePersistentDomain(forName: suiteName) }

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
    private(set) static var ifNoneMatchSent: [String?] = []
    private(set) static var statusesServed: [Int] = []

    static func serve(_ data: Data, etag: String) {
        lock.lock(); defer { lock.unlock() }
        body = data
        self.etag = etag
        ifNoneMatchSent = []
        statusesServed = []
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        Self.lock.lock()
        let sent = request.value(forHTTPHeaderField: "If-None-Match")
        let status = sent == Self.etag ? 304 : 200
        Self.ifNoneMatchSent.append(sent)
        Self.statusesServed.append(status)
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
