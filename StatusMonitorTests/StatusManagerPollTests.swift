import XCTest
@testable import StatusMonitor

/// Exercises the full poll() path by injecting a mock URLSession and a
/// notification spy. Covers the branches the audit flagged as zero-coverage:
/// success/HTTP error/thrown-error/size-cap, and status-transition notification
/// dispatch.
@MainActor
final class StatusManagerPollTests: XCTestCase {

    // MARK: - Spy

    final class NotificationSpy: NotificationServicing {
        struct Call: Equatable {
            let providerId: UUID
            let provider: String
            let from: ComponentStatus
            let to: ComponentStatus
            let incident: String?
            let recentChangeCount: Int
        }
        var calls: [Call] = []
        func notify(providerId: UUID, provider: String, from: ComponentStatus, to: ComponentStatus, incident: String?, recentChangeCount: Int) {
            calls.append(Call(providerId: providerId, provider: provider, from: from, to: to, incident: incident, recentChangeCount: recentChangeCount))
        }
    }

    // MARK: - Mock URLSession helpers

    private func makeSession() -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [StubURLProtocol.self]
        return URLSession(configuration: config)
    }

    /// A throwaway defaults suite, removed when the test ends.
    private func freshDefaults() -> UserDefaults {
        let name = "poll-\(UUID().uuidString)"
        addTeardownBlock { UserDefaults().removePersistentDomain(forName: name) }
        return UserDefaults(suiteName: name)!
    }

    override func tearDown() {
        super.tearDown()
        StubURLProtocol.clearStubs()
    }

    // MARK: - Fixtures

    private let operationalJSON = #"""
    {
      "page": {"name": "Test Status", "url": "https://status.example.com"},
      "status": {"indicator": "none", "description": "All Systems Operational"},
      "components": [
        {"id": "c1", "name": "API", "status": "operational"}
      ],
      "incidents": [],
      "scheduled_maintenances": []
    }
    """#.data(using: .utf8)!

    private let majorOutageJSON = #"""
    {
      "page": {"name": "Test Status", "url": "https://status.example.com"},
      "status": {"indicator": "critical", "description": "Major Outage"},
      "components": [
        {"id": "c1", "name": "API", "status": "major_outage"}
      ],
      "incidents": [
        {"id": "i1", "name": "API unreachable", "status": "investigating", "impact": "critical", "updated_at": "2026-04-16T12:00:00Z", "incident_updates": []}
      ],
      "scheduled_maintenances": []
    }
    """#.data(using: .utf8)!

    // Better Stack index.json shape (JSON:API):
    // https://betterstack.com/docs/uptime/status-pages/subscribing-to-status-updates/subscribing-to-api/
    private let betterStackOperationalJSON = #"""
    {
      "data": { "attributes": { "aggregate_state": "operational" } },
      "included": [
        { "id": "s1", "type": "status_page_section", "attributes": { "name": "Core" } },
        { "id": "r1", "type": "status_page_resource",
          "attributes": { "public_name": "API", "status": "operational", "status_page_section_id": "s1" } },
        { "id": "r2", "type": "status_page_resource",
          "attributes": { "public_name": "Docs", "status": "not_monitored" } }
      ]
    }
    """#.data(using: .utf8)!

    private let betterStackOutageJSON = #"""
    {
      "data": { "attributes": { "aggregate_state": "degraded" } },
      "included": [
        { "id": "s1", "type": "status_page_section", "attributes": { "name": "Core" } },
        { "id": "r1", "type": "status_page_resource",
          "attributes": { "public_name": "API", "status": "operational", "status_page_section_id": "s1" } },
        { "id": "r2", "type": "status_page_resource",
          "attributes": { "public_name": "Dashboard", "status": "downtime", "status_page_section_id": "s1" } },
        { "id": "u1", "type": "status_update",
          "attributes": { "message": "We are investigating elevated errors.", "published_at": "2026-04-16T12:00:00Z" } },
        { "id": "rep1", "type": "status_report",
          "attributes": { "title": "Elevated error rates", "report_type": "incident", "aggregate_state": "investigating" },
          "relationships": { "status_updates": { "data": [ { "id": "u1" } ] } } },
        { "id": "rep2", "type": "status_report",
          "attributes": { "title": "Old incident", "report_type": "incident", "aggregate_state": "resolved" } },
        { "id": "rep3", "type": "status_report",
          "attributes": { "title": "Scheduled network maintenance", "report_type": "maintenance", "aggregate_state": "maintenance" } }
      ]
    }
    """#.data(using: .utf8)!

    /// Trimmed from the live https://status.novita.ai/index.json (2026-12-22):
    /// resources reference sections by number, sections have string ids. The
    /// untitled section (as on https://status.helicone.ai) and the second,
    /// newer update are added.
    private let betterStackLiveJSON = #"""
    {
      "data": {
        "id": "179971", "type": "status_page",
        "attributes": { "company_name": "Novita AI", "timezone": "UTC", "announcement": null, "aggregate_state": "degraded" }
      },
      "included": [
        { "id": "199097", "type": "status_page_section", "attributes": { "name": "Platform", "position": 0 } },
        { "id": "199098", "type": "status_page_section", "attributes": { "name": "", "position": 1 } },
        { "id": "8362144", "type": "status_page_resource",
          "attributes": { "status_page_section_id": 199098, "public_name": "Console", "status": "operational" } },
        { "id": "8362143", "type": "status_page_resource",
          "attributes": { "status_page_section_id": 199097, "resource_id": 1715921, "chart_id": null, "resource_type": "Monitor",
                          "public_name": "API Gateway", "explanation": "", "position": 0, "availability": 1.0,
                          "status": "operational", "status_not_updated_since": null,
                          "status_history": [ { "day": "2026-09-24", "status": "operational", "downtime_duration": 0, "maintenance_duration": 0 } ] } },
        { "id": "6295070", "type": "status_update",
          "attributes": { "message": "sandbox event success rate check: status=degraded", "published_at": "2026-12-21T18:08:38.993Z",
                          "published_at_timezone": null, "notify_subscribers": true,
                          "affected_resources": [ { "status_page_resource_id": "8980837", "status": "degraded" } ] } },
        { "id": "6295071", "type": "status_update",
          "attributes": { "message": "sandbox recovering", "published_at": "2026-12-21T18:20:00.000Z" } },
        { "id": "1162611", "type": "status_report",
          "attributes": { "title": "Degraded Performance", "report_type": "manual", "starts_at": "2026-12-21T18:08:38.993Z", "ends_at": null,
                          "affected_resources": [ { "status_page_resource_id": "8980837", "status": "degraded" } ], "aggregate_state": "degraded" },
          "relationships": { "status_updates": { "data": [ { "id": "6295070", "type": "status_update" }, { "id": "6295071", "type": "status_update" } ] } } }
      ]
    }
    """#.data(using: .utf8)!

    // MARK: - Happy path

    func testPoll200AppliesSnapshotAsOperational() async {
        let url = URL(string: "https://status.example.com/api/v2/summary.json")!
        StubURLProtocol.register(url: url, response: (operationalJSON, 200))

        let manager = StatusManager(session: makeSession(), notifier: NotificationSpy())
        manager.snapshots = []
        manager.providers = []

        let provider = Provider(name: "Test", baseURL: "https://status.example.com")
        manager.providers = [provider]

        await manager.poll(provider: provider)

        XCTAssertEqual(manager.snapshots.count, 1)
        XCTAssertEqual(manager.snapshots[0].overallStatus, .operational)
        XCTAssertNil(manager.snapshots[0].error)
    }

    func testPoll200WithMajorOutageReflectsOutage() async {
        let url = URL(string: "https://status.example.com/api/v2/summary.json")!
        StubURLProtocol.register(url: url, response: (majorOutageJSON, 200))

        let manager = StatusManager(session: makeSession(), notifier: NotificationSpy())
        let provider = Provider(name: "Test", baseURL: "https://status.example.com")
        manager.providers = [provider]
        manager.snapshots = []

        await manager.poll(provider: provider)

        XCTAssertEqual(manager.snapshots[0].overallStatus, .majorOutage)
        XCTAssertEqual(manager.snapshots[0].activeIncidents.count, 1)
    }

    // MARK: - Incident pages

    private func statuspageJSON(id: String) -> Data {
        Data(String(decoding: majorOutageJSON, as: UTF8.self).replacingOccurrences(of: #""id": "i1""#, with: #""id": "\#(id)""#).utf8)
    }

    private func incidentURLs(_ type: ProviderType, _ path: String, _ json: Data) async -> [String?] {
        let base = "https://status.example.com"
        StubURLProtocol.register(url: URL(string: "\(base)/\(path)")!, response: (json, 200))
        let manager = StatusManager(session: makeSession(), notifier: NotificationSpy())
        let provider = Provider(name: "Test", baseURL: base, type: type)
        manager.providers = [provider]
        await manager.poll(provider: provider)
        return manager.snapshots[0].activeIncidents.map { $0.url?.absoluteString }
    }

    func testIncidentsLinkToTheirOwnPage() async {
        let statuspage = await incidentURLs(.statuspage, "api/v2/summary.json", statuspageJSON(id: "zchzddvx94ls"))
        XCTAssertEqual(statuspage, ["https://status.example.com/incidents/zchzddvx94ls"])
        let incidentIO = await incidentURLs(.statuspage, "api/v2/summary.json", statuspageJSON(id: "01KDDZ6M3Q8R5T7V9X1B2C4D6F"))
        XCTAssertEqual(incidentIO, ["https://status.example.com/incidents/01KDDZ6M3Q8R5T7V9X1B2C4D6F"])
        let betterStack = await incidentURLs(.betterstack, "index.json", betterStackLiveJSON)
        XCTAssertEqual(betterStack, ["https://status.example.com/incident/1162611"])
        let instatus = await incidentURLs(.instatus, "summary.json", Data(#"""
        {"page": {"name": "Test", "status": "HASISSUES"},
         "activeIncidents": [{"id": "abc", "name": "Slow", "impact": "DEGRADEDPERFORMANCE"}],
         "activeMaintenances": [{"id": "def", "name": "Upgrade", "status": "INPROGRESS"}]}
        """#.utf8))
        XCTAssertEqual(instatus, ["https://status.example.com/abc", "https://status.example.com/def"])
    }

    /// Some pages copy another service's JSON but have no page per incident.
    /// Their ids give them away.
    func testAPageThatOnlyCopiesTheJSONHasNoIncidentLinks() async {
        let statuspage = await incidentURLs(.statuspage, "api/v2/summary.json", statuspageJSON(id: "a723910e-3e09-4c11-b727-e16b53f2265f"))
        XCTAssertEqual(statuspage, [nil])
        let betterStack = await incidentURLs(.betterstack, "index.json", betterStackOutageJSON)
        XCTAssertFalse(betterStack.isEmpty)
        XCTAssertTrue(betterStack.allSatisfy { $0 == nil })
    }

    func testASimulatedIncidentHasNoLink() {
        let manager = StatusManager(session: makeSession(), notifier: NotificationSpy())
        let provider = Provider(name: "Test", baseURL: "https://status.example.com")
        manager.providers = [provider]
        manager.simulate(.majorOutage, for: provider.id)
        XCTAssertEqual(manager.snapshots[0].activeIncidents.count, 1)
        XCTAssertNil(manager.snapshots[0].activeIncidents[0].url)
    }

    // MARK: - HTTP error branches

    func testPoll404SetsErrorAndRecordsFailure() async {
        let url = URL(string: "https://status.example.com/api/v2/summary.json")!
        StubURLProtocol.register(url: url, response: (Data(), 404))

        let manager = StatusManager(session: makeSession(), notifier: NotificationSpy())
        let provider = Provider(name: "Gone", baseURL: "https://status.example.com")
        manager.providers = [provider]

        await manager.poll(provider: provider)

        XCTAssertEqual(manager.snapshots.count, 1)
        XCTAssertNotNil(manager.snapshots[0].error)
        XCTAssertTrue(manager.snapshots[0].error!.message.contains("404"),
                      "404 message should include the status code for diagnosability")
    }

    func testPoll500SetsError() async {
        let url = URL(string: "https://status.example.com/api/v2/summary.json")!
        StubURLProtocol.register(url: url, response: (Data(), 503))

        let manager = StatusManager(session: makeSession(), notifier: NotificationSpy())
        let provider = Provider(name: "Sick", baseURL: "https://status.example.com")
        manager.providers = [provider]

        await manager.poll(provider: provider)

        XCTAssertNotNil(manager.snapshots[0].error)
    }

    func testLastUpdatedIsSetOnlyByASuccessfulCheck() async throws {
        let url = URL(string: "https://status.example.com/api/v2/summary.json")!
        let manager = StatusManager(session: makeSession(), notifier: NotificationSpy())
        let provider = Provider(name: "Cloud", baseURL: "https://status.example.com")
        manager.providers = [provider]

        StubURLProtocol.register(url: url, response: (Data(), 503))
        for _ in 1...2 {
            await manager.poll(provider: provider, force: true)
            XCTAssertNil(manager.snapshots[0].lastUpdated, "Never read, so never updated")
        }

        StubURLProtocol.register(url: url, response: (operationalJSON, 200))
        await manager.poll(provider: provider, force: true)
        let read = try XCTUnwrap(manager.snapshots[0].lastUpdated)

        StubURLProtocol.register(url: url, response: (Data(), 503))
        await manager.poll(provider: provider, force: true)
        XCTAssertEqual(manager.snapshots[0].lastUpdated, read)
    }

    // MARK: - Invalid URL

    func testPollInvalidURLSetsError() async {
        let manager = StatusManager(session: makeSession(), notifier: NotificationSpy())
        let provider = Provider(name: "Bad", baseURL: "not a url")
        manager.providers = [provider]

        await manager.poll(provider: provider)

        XCTAssertEqual(manager.snapshots.count, 1)
        XCTAssertEqual(manager.snapshots[0].error, .invalidURL)
    }

    // MARK: - Last-good preservation

    func testErrorPreservesLastGoodStatus() async {
        let url = URL(string: "https://status.example.com/api/v2/summary.json")!

        // First poll: healthy
        StubURLProtocol.register(url: url, response: (operationalJSON, 200))
        let manager = StatusManager(session: makeSession(), notifier: NotificationSpy())
        let provider = Provider(name: "Flappy", baseURL: "https://status.example.com")
        manager.providers = [provider]
        await manager.poll(provider: provider)
        XCTAssertEqual(manager.snapshots[0].overallStatus, .operational)

        // Second poll: 500 error
        StubURLProtocol.register(url: url, response: (Data(), 500))
        await manager.poll(provider: provider)

        // Last-good status (operational) preserved; error annotated
        XCTAssertEqual(manager.snapshots[0].overallStatus, .operational,
                       "Error must preserve last-good overallStatus so the UI doesn't revert to green by accident")
        XCTAssertNotNil(manager.snapshots[0].error)
    }

    func testOneFailureIsUnreadableOnlyWhenNothingElseIsLeftToShow() async {
        let instatusURL = URL(string: "https://instatus.example.com/summary.json")!
        let statuspageURL = URL(string: "https://status.example.com/api/v2/summary.json")!
        let instatusJSON = Data(#"{"page":{"name":"Recraft","url":"https://instatus.example.com","status":"UP"}}"#.utf8)
        let instatus = Provider(name: "No components", baseURL: "https://instatus.example.com", type: .instatus)
        let statuspage = Provider(name: "Has components", baseURL: "https://status.example.com")
        let manager = StatusManager(session: makeSession(), notifier: NotificationSpy())
        manager.snapshots = []
        manager.providers = [instatus, statuspage]

        StubURLProtocol.register(url: instatusURL, response: (instatusJSON, 200))
        StubURLProtocol.register(url: statuspageURL, response: (operationalJSON, 200))
        for provider in manager.providers { await manager.poll(provider: provider) }
        XCTAssertEqual(manager.snapshots.map(\.overallStatus), [.operational, .operational])
        XCTAssertEqual(manager.snapshots.map(\.unreadableError), [nil, nil])

        StubURLProtocol.register(url: instatusURL, response: (Data(), 500))
        StubURLProtocol.register(url: statuspageURL, response: (Data(), 500))
        for provider in manager.providers { await manager.poll(provider: provider) }
        XCTAssertEqual(manager.snapshots.map(\.unreadableError), [.http(500), nil])
    }

    // MARK: - Better Stack polling

    func testBetterStackPollFillsTheHistory() async {
        let format = DateFormatter()
        format.locale = Locale(identifier: "en_US_POSIX")
        format.dateFormat = "yyyy-MM-dd"
        let entries = (0..<30).map { ago -> String in
            let day = format.string(from: Calendar.current.date(byAdding: .day, value: -ago, to: Date())!)
            return #"{"day": "\#(day)", "status": "\#(ago == 3 ? "downtime" : "operational")", "downtime_duration": \#(ago == 3 ? 600 : 0)}"#
        }
        let json = #"{"data": {"attributes": {"aggregate_state": "operational"}}, "included": [{"id": "r1", "type": "status_page_resource", "attributes": {"public_name": "API", "status": "operational", "status_history": [\#(entries.joined(separator: ","))]}}]}"#
        StubURLProtocol.register(url: URL(string: "https://status.example.com/index.json")!, response: (Data(json.utf8), 200))
        let manager = StatusManager(session: makeSession(), notifier: NotificationSpy(), defaults: freshDefaults())
        let provider = Provider(name: "BetterStack", baseURL: "https://status.example.com", type: .betterstack)
        manager.providers = [provider]
        await manager.poll(provider: provider)
        XCTAssertEqual(manager.history(for: provider.id)?.days.enumerated().filter { $0.element != .clear }.map(\.offset), [24])

        let history = manager.history(for: provider.id)?.days
        manager.removeForUndo(provider)
        XCTAssertNil(manager.history(for: provider.id))
        manager.undoRemoving(provider.id)
        XCTAssertEqual(manager.history(for: provider.id)?.days, history, "Undo brings it back before the next check")
    }

    func testPollBetterStackOperationalAppliesSnapshot() async {
        let url = URL(string: "https://status.example.com/index.json")!
        StubURLProtocol.register(url: url, response: (betterStackOperationalJSON, 200))

        let manager = StatusManager(session: makeSession(), notifier: NotificationSpy())
        manager.snapshots = []
        let provider = Provider(name: "BetterStack", baseURL: "https://status.example.com", type: .betterstack)
        manager.providers = [provider]

        await manager.poll(provider: provider)

        XCTAssertEqual(manager.snapshots.count, 1)
        XCTAssertEqual(manager.snapshots[0].overallStatus, .operational)
        XCTAssertNil(manager.snapshots[0].error)
        XCTAssertTrue(manager.snapshots[0].activeIncidents.isEmpty)

        // `not_monitored` resources are informational-only and must be filtered out;
        // sectioned resources get the Statuspage-style "Name (Section)" display name.
        XCTAssertEqual(manager.snapshots[0].components.count, 1)
        XCTAssertEqual(manager.snapshots[0].components[0].name, "API (Core)")
        XCTAssertEqual(manager.snapshots[0].components[0].status, .operational)
    }

    // MARK: - Undo a removal

    func testUndoBringsAServiceBackAsItWas() async {
        let url = URL(string: "https://status.example.com/api/v2/summary.json")!
        StubURLProtocol.register(url: url, response: (majorOutageJSON, 200))
        let manager = StatusManager(session: makeSession(), notifier: NotificationSpy(), defaults: freshDefaults())
        let service = Provider(name: "Test", baseURL: "https://status.example.com", pollIntervalSeconds: 300, isMuted: true)
        manager.providers = [service]
        await manager.poll(provider: service)
        manager.ignoreIncident("i1", for: service.id)
        let provider = manager.providers[0], snapshot = manager.snapshots[0]

        manager.removeForUndo(provider)
        XCTAssertTrue(manager.providers.isEmpty)
        XCTAssertTrue(manager.snapshots.isEmpty)
        XCTAssertEqual(manager.undoableRemovals, [provider])

        manager.undoRemoving(provider.id)
        XCTAssertEqual(manager.providers, [provider], "With its interval, mute and ignored incidents")
        XCTAssertEqual(manager.snapshots.map(\.overallStatus), [snapshot.overallStatus], "Before the next check ends")
        XCTAssertTrue(manager.undoableRemovals.isEmpty)
    }

    func testUndoKeepsTheRecoveredBadge() async {
        let url = URL(string: "https://status.example.com/api/v2/summary.json")!
        StubURLProtocol.register(url: url, response: (majorOutageJSON, 200))
        let manager = StatusManager(session: makeSession(), notifier: NotificationSpy(), defaults: freshDefaults())
        let service = Provider(name: "Test", baseURL: "https://status.example.com")
        manager.providers = [service]
        await manager.poll(provider: service)
        StubURLProtocol.register(url: url, response: (operationalJSON, 200))
        await manager.poll(provider: service, force: true)
        let recovered = manager.recentRecovery(for: service.id)
        XCTAssertNotNil(recovered)
        manager.removeForUndo(service)
        manager.undoRemoving(service.id)
        XCTAssertEqual(manager.recentRecovery(for: service.id), recovered)
    }

    func testAnOutageThatStartsBeforeUndoStillNotifies() async {
        let url = URL(string: "https://status.example.com/api/v2/summary.json")!
        StubURLProtocol.register(url: url, response: (operationalJSON, 200))
        let spy = NotificationSpy()
        let manager = StatusManager(session: makeSession(), notifier: spy, defaults: freshDefaults())
        let service = Provider(name: "Test", baseURL: "https://status.example.com")
        manager.providers = [service]
        await manager.poll(provider: service)
        manager.removeForUndo(service)
        StubURLProtocol.register(url: url, response: (majorOutageJSON, 200))
        manager.undoRemoving(service.id)
        await manager.poll(provider: service)
        XCTAssertEqual(spy.calls.map(\.to), [.majorOutage])
    }

    func testACheckThatFailsAfterTheRemovalDoesNotHoldBackTheNextOne() async {
        let url = URL(string: "https://status.example.com/api/v2/summary.json")!
        StubURLProtocol.register(url: url, response: (operationalJSON, 200))
        let manager = StatusManager(session: makeSession(), notifier: NotificationSpy(), defaults: freshDefaults())
        let service = Provider(name: "Test", baseURL: "https://status.example.com")
        manager.providers = [service]
        await manager.poll(provider: service)
        manager.removeForUndo(service)
        StubURLProtocol.register(url: url, response: (Data(), 500))
        await manager.poll(provider: service)
        StubURLProtocol.register(url: url, response: (majorOutageJSON, 200))
        manager.undoRemoving(service.id)
        await manager.poll(provider: service)
        XCTAssertEqual(manager.snapshots.map(\.overallStatus), [.majorOutage])
    }

    func testAServiceAddedAgainCannotBeUndoneOrListedTwice() {
        let manager = StatusManager(session: makeSession(), notifier: NotificationSpy(), defaults: freshDefaults())
        let first = Provider(name: "Test", baseURL: "https://status.example.com")
        let second = Provider(name: "Test", baseURL: "https://status.example.com")
        manager.providers = [first]
        manager.removeForUndo(first)
        manager.addProvider(second)
        XCTAssertTrue(manager.undoableRemovals.isEmpty)
        manager.undoRemoving(first.id)
        XCTAssertEqual(manager.providers.map(\.id), [second.id])
        manager.removeForUndo(second)
        XCTAssertEqual(manager.undoableRemovals.map(\.id), [second.id])
    }

    func testClosingThePanelKeepsOnlyCustomServicesUndoable() throws {
        let manager = StatusManager(session: makeSession(), catalogStore: CatalogStore(bundled: .bundled, cacheURL: nil),
                                    notifier: NotificationSpy(), defaults: freshDefaults())
        let github = Provider(from: try XCTUnwrap(manager.catalogStore.catalog.entries.first { $0.id == "github" }))
        let custom = Provider(name: "Test", baseURL: "https://status.example.com")
        manager.providers = [github, custom]
        manager.providers.forEach(manager.removeForUndo)
        manager.forgetCatalogRemovals()
        XCTAssertEqual(manager.undoableRemovals.map(\.id), [custom.id])
        manager.forgetRemovals()
        XCTAssertTrue(manager.undoableRemovals.isEmpty)
    }

    /// Latitude.sh's incident.io page sends its updates without an `id`.
    func testPollStatuspageListsEveryIncidentWorstFirst() async {
        let impacts = ["minor", "minor", "major", "minor", "minor", "minor", "critical", "major"]
        let incidents = impacts.enumerated().map { i, impact in
            #"{"id": "i\#(i)", "name": "Incident \#(i)", "status": "investigating", "impact": "\#(impact)", "updated_at": "2026-12-22T12:00:00Z", "incident_updates": []}"#
        }.joined(separator: ",")
        let json = #"{"page": {"id": "p", "name": "P", "url": "https://status.example.com"}, "status": {"indicator": "critical", "description": ""}, "components": [], "incidents": [\#(incidents)], "scheduled_maintenances": []}"#
        let spy = NotificationSpy()
        let manager = StatusManager(session: makeSession(), notifier: spy)
        let provider = Provider(name: "P", baseURL: "https://status.example.com")
        manager.providers = [provider]
        let url = URL(string: "https://status.example.com/api/v2/summary.json")!
        StubURLProtocol.register(url: url, response: (operationalJSON, 200))
        await manager.poll(provider: provider)
        StubURLProtocol.register(url: url, response: (Data(json.utf8), 200))
        await manager.poll(provider: provider)

        XCTAssertEqual(manager.snapshots.first?.activeIncidents.map(\.id), ["i6", "i2", "i7", "i0", "i1", "i3", "i4", "i5"])
        XCTAssertEqual(spy.calls.last?.incident, "Incident 6")
    }

    func testPollStatuspageReadsUpdatesWithoutAnId() async throws {
        let json = #"""
        {
          "page": {"id": "p", "name": "Latitude.sh", "url": "https://status.latitude.sh"},
          "status": {"indicator": "major", "description": "Partial System Outage"},
          "components": [{"id": "api", "name": "API", "status": "partial_outage", "group": false}],
          "incidents": [{
            "id": "i1", "name": "Service degradation identified", "status": "monitoring", "impact": "major",
            "updated_at": "2026-12-22T12:54:16.080Z",
            "incident_updates": [
              {"status": "monitoring", "body": "Restoration is ongoing.", "created_at": "2026-12-22T12:54:16.080Z"},
              {"status": "investigating", "body": "We are investigating.", "created_at": "2026-12-07T15:16:27.973Z"}
            ]
          }],
          "scheduled_maintenances": []
        }
        """#
        let manager = StatusManager(session: makeSession(), notifier: NotificationSpy())
        let provider = Provider(name: "Latitude.sh", baseURL: "https://status.latitude.sh")
        manager.providers = [provider]
        StubURLProtocol.register(url: URL(string: "https://status.latitude.sh/api/v2/summary.json")!, response: (Data(json.utf8), 200))

        await manager.poll(provider: provider)

        let snapshot = try XCTUnwrap(manager.snapshots.first)
        XCTAssertNil(snapshot.error)
        XCTAssertEqual(snapshot.overallStatus, .partialOutage)
        let updates = try XCTUnwrap(snapshot.activeIncidents.first?.updates)
        XCTAssertEqual(updates.map(\.body), ["Restoration is ongoing.", "We are investigating."])
        XCTAssertEqual(updates.map(\.id), ["i1-2", "i1-1"])
    }

    func testPollBetterStackReadsLivePayload() async throws {
        let url = URL(string: "https://status.example.com/index.json")!
        StubURLProtocol.register(url: url, response: (betterStackLiveJSON, 200))

        let manager = StatusManager(session: makeSession(), notifier: NotificationSpy())
        let provider = Provider(name: "Novita AI", baseURL: "https://status.example.com", type: .betterstack)
        manager.providers = [provider]

        await manager.poll(provider: provider)

        let snapshot = try XCTUnwrap(manager.snapshots.first)
        XCTAssertNil(snapshot.error)
        XCTAssertEqual(snapshot.overallStatus, .degradedPerformance)
        XCTAssertEqual(snapshot.components.map(\.name), ["Console", "API Gateway (Platform)"])
        XCTAssertEqual(snapshot.activeIncidents.map(\.name), ["Degraded Performance"])
        let incident = try XCTUnwrap(snapshot.activeIncidents.first)
        XCTAssertEqual(incident.updates.map(\.id), ["6295071", "6295070"], "newest first")
        XCTAssertEqual(incident.latestUpdate, "sandbox recovering")
        XCTAssertEqual(incident.updatedAt, incident.updates.first?.createdAt)
    }

    func testPollBetterStackOutageReflectsWorstComponentAndActiveReports() async {
        let url = URL(string: "https://status.example.com/index.json")!
        StubURLProtocol.register(url: url, response: (betterStackOutageJSON, 200))

        let manager = StatusManager(session: makeSession(), notifier: NotificationSpy())
        let provider = Provider(name: "BetterStack", baseURL: "https://status.example.com", type: .betterstack)
        manager.providers = [provider]

        await manager.poll(provider: provider)

        let snapshot = manager.snapshots[0]
        XCTAssertNil(snapshot.error)

        // Component `downtime` (major outage) beats the page-level `degraded` aggregate.
        XCTAssertEqual(snapshot.overallStatus, .majorOutage)
        XCTAssertEqual(snapshot.components.count, 2)
        XCTAssertEqual(snapshot.components.first { $0.id == "r2" }?.status, .majorOutage)

        // Resolved reports are dropped; the ongoing incident and the maintenance
        // report both surface as active incidents with their status updates.
        XCTAssertEqual(snapshot.activeIncidents.count, 2)

        let incident = snapshot.activeIncidents.first { $0.id == "rep1" }
        XCTAssertNotNil(incident)
        XCTAssertEqual(incident?.name, "Elevated error rates")
        XCTAssertEqual(incident?.status, "investigating")
        XCTAssertEqual(incident?.latestUpdate, "We are investigating elevated errors.")
        XCTAssertEqual(incident?.updates.count, 1)
        XCTAssertNotNil(incident?.updatedAt)

        let maintenance = snapshot.activeIncidents.first { $0.id == "rep3" }
        XCTAssertNotNil(maintenance)
        XCTAssertEqual(maintenance?.status, "maintenance")
        XCTAssertEqual(maintenance?.impact, .underMaintenance)
    }

    func testPollBetterStackMalformedJSONSetsError() async {
        let url = URL(string: "https://status.example.com/index.json")!
        StubURLProtocol.register(url: url, response: (Data("<html>not json</html>".utf8), 200))

        let manager = StatusManager(session: makeSession(), notifier: NotificationSpy())
        let provider = Provider(name: "BetterStack", baseURL: "https://status.example.com", type: .betterstack)
        manager.providers = [provider]

        await manager.poll(provider: provider)

        XCTAssertEqual(manager.snapshots.count, 1)
        XCTAssertEqual(manager.snapshots[0].error, .formatNotRecognized)
    }

    // MARK: - Component-scoped entries

    // A page shared by two products. "Other" is down and the page indicator
    // says so; "Ours" is a group with one healthy child plus a healthy
    // top-level component.
    private let sharedPageJSON = #"""
    {
      "page": {"name": "Parent Co", "url": "https://status.example.com"},
      "status": {"indicator": "critical", "description": "Major Outage"},
      "components": [
        {"id": "g1", "name": "Ours", "status": "operational", "group": true},
        {"id": "c1", "name": "API", "status": "operational", "group_id": "g1"},
        {"id": "c2", "name": "Ours Website", "status": "operational"},
        {"id": "c3", "name": "Other", "status": "major_outage"}
      ],
      "incidents": [
        {"id": "i1", "name": "Other is down", "status": "investigating", "impact": "critical",
         "updated_at": "2026-04-16T12:00:00Z", "components": [{"id": "c3"}]},
        {"id": "i2", "name": "Untagged issue", "status": "investigating", "impact": "major",
         "updated_at": "2026-04-16T12:00:00Z", "components": []},
        {"id": "i3", "name": "Slow API", "status": "identified", "impact": "minor",
         "updated_at": "2026-04-16T12:00:00Z", "components": [{"id": "c1", "group_id": "g1"}, {"id": "c3"}]}
      ],
      "scheduled_maintenances": [
        {"id": "m1", "name": "Website upgrade", "status": "in_progress", "impact": "maintenance",
         "updated_at": "2026-04-16T12:00:00Z", "components": [{"id": "c2"}]},
        {"id": "m2", "name": "Other upgrade", "status": "in_progress", "impact": "maintenance",
         "updated_at": "2026-04-16T12:00:00Z", "components": [{"id": "c3"}]}
      ]
    }
    """#.data(using: .utf8)!

    private func pollSharedPage(componentIds: [String]?) async -> ProviderSnapshot? {
        StubURLProtocol.register(url: URL(string: "https://status.example.com/api/v2/summary.json")!,
                                 response: (sharedPageJSON, 200))
        let manager = StatusManager(session: makeSession(), notifier: NotificationSpy(), defaults: freshDefaults())
        let provider = Provider(name: "Ours", baseURL: "https://status.example.com", componentIds: componentIds)
        manager.providers = [provider]
        manager.snapshots = []
        await manager.poll(provider: provider)
        return manager.snapshots.first
    }

    func testMaintenanceStatusReadsWithoutUnderscores() async {
        let json = """
        {"page": {"name": "Page", "url": "https://status.example.com"}, "status": {"indicator": "none", "description": ""},
         "components": [], "incidents": [],
         "scheduled_maintenances": [{"id": "m1", "name": "Upgrade", "status": "in_progress", "impact": "maintenance", "updated_at": "2026-04-16T12:00:00Z",
           "incident_updates": [{"id": "u1", "status": "in_progress", "body": "Under way."}]}]}
        """
        StubURLProtocol.register(url: URL(string: "https://status.example.com/api/v2/summary.json")!, response: (Data(json.utf8), 200))
        let manager = StatusManager(session: makeSession(), notifier: NotificationSpy(), defaults: freshDefaults())
        let provider = Provider(name: "Page", baseURL: "https://status.example.com")
        manager.providers = [provider]
        manager.snapshots = []
        await manager.poll(provider: provider)
        let maintenance = manager.snapshots.first?.activeIncidents.first
        XCTAssertEqual(maintenance?.status, "in progress")
        XCTAssertEqual(maintenance?.updates.map(\.status), ["in progress"])
    }

    func testScopedEntryShowsOnlyItsComponentsAndGroupChildren() async {
        let snapshot = await pollSharedPage(componentIds: ["g1", "c2"])
        XCTAssertEqual(snapshot?.components.map(\.name), ["API (Ours)", "Ours Website"])
    }

    func testScopedEntryIgnoresOtherProductsAndPageIndicator() async {
        let snapshot = await pollSharedPage(componentIds: ["g1", "c2"])
        XCTAssertNil(snapshot?.error)
        XCTAssertEqual(snapshot?.activeIncidents.map(\.id), ["i3", "m1"],
                       "keeps incidents and maintenances tagged with a followed component, drops the rest")
        XCTAssertEqual(snapshot?.overallStatus, .degradedPerformance,
                       "a minor incident on a followed component, not the critical page indicator")
    }

    func testUnscopedEntryStillFollowsWholePage() async {
        let snapshot = await pollSharedPage(componentIds: nil)
        XCTAssertEqual(snapshot?.overallStatus, .majorOutage)
        XCTAssertEqual(snapshot?.activeIncidents.count, 5)
    }

    func testScopedEntryWithNoMatchingComponentsReportsError() async {
        let snapshot = await pollSharedPage(componentIds: ["gone"])
        XCTAssertEqual(snapshot?.error, .followedComponentsMissing)
    }

    // MARK: - Transition notifications

    func testStatusTransitionFiresNotification() async {
        let url = URL(string: "https://status.example.com/api/v2/summary.json")!
        let spy = NotificationSpy()

        // First poll: operational — must NOT notify (first poll)
        StubURLProtocol.register(url: url, response: (operationalJSON, 200))
        let manager = StatusManager(session: makeSession(), notifier: spy)
        let provider = Provider(name: "T", baseURL: "https://status.example.com")
        manager.providers = [provider]
        await manager.poll(provider: provider)
        XCTAssertTrue(spy.calls.isEmpty, "First poll must not notify")

        // Second poll: major outage — must notify
        StubURLProtocol.register(url: url, response: (majorOutageJSON, 200))
        await manager.poll(provider: provider)

        XCTAssertEqual(spy.calls.count, 1)
        XCTAssertEqual(spy.calls.first?.from, .operational)
        XCTAssertEqual(spy.calls.first?.to, .majorOutage)
    }

    // MARK: - Recovery tracking

    func testRecoveryIsRecordedPersistedAndExpires() async {
        let url = URL(string: "https://status.example.com/api/v2/summary.json")!
        let suiteName = "recovery-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }
        var clock = Date(timeIntervalSince1970: 1_800_000_000)

        let manager = StatusManager(session: makeSession(), notifier: NotificationSpy(), defaults: defaults, now: { clock })
        let provider = Provider(name: "R", baseURL: "https://status.example.com")
        manager.providers = [provider]
        manager.saveProviders()

        StubURLProtocol.register(url: url, response: (operationalJSON, 200))
        await manager.poll(provider: provider)
        XCTAssertNil(manager.recentRecovery(for: provider.id), "First operational poll is not a recovery")

        StubURLProtocol.register(url: url, response: (majorOutageJSON, 200))
        await manager.poll(provider: provider)
        XCTAssertNil(manager.recentRecovery(for: provider.id))

        let recoveredAt = clock
        StubURLProtocol.register(url: url, response: (operationalJSON, 200))
        await manager.poll(provider: provider)
        XCTAssertEqual(manager.recentRecovery(for: provider.id), recoveredAt)

        // Survives a relaunch.
        let relaunched = StatusManager(session: makeSession(), notifier: NotificationSpy(), defaults: defaults, now: { clock })
        XCTAssertEqual(relaunched.recentRecovery(for: provider.id), recoveredAt)

        // Unseen: still showing well past 5 minutes.
        clock = recoveredAt.addingTimeInterval(RecoveryTracker.recoverySeenWindow * 10)
        XCTAssertEqual(manager.recentRecovery(for: provider.id), recoveredAt)

        // Gone after the 24-hour cap even if never seen.
        clock = recoveredAt.addingTimeInterval(RecoveryTracker.recoveryWindow + 1)
        XCTAssertNil(manager.recentRecovery(for: provider.id))
    }

    /// Recovers `provider` at the current clock time via two polls.
    private func recover(_ manager: StatusManager, _ provider: Provider, url: URL) async {
        StubURLProtocol.register(url: url, response: (majorOutageJSON, 200))
        await manager.poll(provider: provider)
        StubURLProtocol.register(url: url, response: (operationalJSON, 200))
        await manager.poll(provider: provider)
    }

    func testSeenRecoveryExpiresFiveMinutesAfterSeen() async {
        let url = URL(string: "https://status.example.com/api/v2/summary.json")!
        let suiteName = "recovery-seen-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }
        var clock = Date(timeIntervalSince1970: 1_800_000_000)
        let manager = StatusManager(session: makeSession(), notifier: NotificationSpy(), defaults: defaults, now: { clock })
        let provider = Provider(name: "R", baseURL: "https://status.example.com")
        manager.providers = [provider]
        manager.saveProviders()

        await recover(manager, provider, url: url)
        let recoveredAt = clock

        // Panel opens an hour later: the 5-minute clock starts then.
        clock = recoveredAt.addingTimeInterval(3600)
        manager.markRecoveriesSeen()
        let seenAt = clock

        // Seen state survives a relaunch.
        let relaunched = StatusManager(session: makeSession(), notifier: NotificationSpy(), defaults: defaults, now: { clock })
        XCTAssertEqual(relaunched.recovery.recoverySeenAt[provider.id], seenAt)

        clock = seenAt.addingTimeInterval(RecoveryTracker.recoverySeenWindow - 1)
        XCTAssertEqual(manager.recentRecovery(for: provider.id), recoveredAt)
        clock = seenAt.addingTimeInterval(RecoveryTracker.recoverySeenWindow)
        XCTAssertNil(manager.recentRecovery(for: provider.id))
    }

    func testRecoveryWhilePanelOpenCountsAsSeen() async {
        let url = URL(string: "https://status.example.com/api/v2/summary.json")!
        var clock = Date(timeIntervalSince1970: 1_800_000_000)
        let manager = StatusManager(session: makeSession(), notifier: NotificationSpy(), defaults: freshDefaults(), now: { clock })
        let provider = Provider(name: "R", baseURL: "https://status.example.com")
        manager.providers = [provider]

        await recover(manager, provider, url: url)
        manager.markRecoveriesSeen()
        let recoveredAt = clock
        clock = recoveredAt.addingTimeInterval(RecoveryTracker.recoverySeenWindow)
        XCTAssertNil(manager.recentRecovery(for: provider.id))
    }

    func testClearRecoveryRemovesBadgeAndSeenState() async {
        let url = URL(string: "https://status.example.com/api/v2/summary.json")!
        let manager = StatusManager(session: makeSession(), notifier: NotificationSpy(), defaults: freshDefaults())
        let provider = Provider(name: "R", baseURL: "https://status.example.com")
        manager.providers = [provider]

        await recover(manager, provider, url: url)
        manager.markRecoveriesSeen()
        XCTAssertNotNil(manager.recentRecovery(for: provider.id))

        manager.clearRecovery(for: provider.id)
        XCTAssertNil(manager.recentRecovery(for: provider.id))
        XCTAssertNil(manager.recovery.recoverySeenAt[provider.id])
    }

    func testAllClearLastsUntilTheUserHasSeenTheRecovery() async {
        let url = URL(string: "https://status.example.com/api/v2/summary.json")!
        var clock = Date(timeIntervalSince1970: 1_800_000_000)
        let manager = StatusManager(session: makeSession(), notifier: NotificationSpy(), defaults: freshDefaults(), now: { clock })
        let provider = Provider(name: "R", baseURL: "https://status.example.com")
        manager.providers = [provider]

        StubURLProtocol.register(url: url, response: (operationalJSON, 200))
        await manager.poll(provider: provider)
        XCTAssertNil(manager.allClear, "Nothing recovered")

        await recover(manager, provider, url: url)
        let recoveredAt = clock
        clock = recoveredAt.addingTimeInterval(3600)
        XCTAssertEqual(manager.allClear, recoveredAt)

        manager.markRecoveriesSeen()
        XCTAssertEqual(manager.allClear, recoveredAt, "Opening the panel marks it as seen before the panel can show it")
        clock = clock.addingTimeInterval(RecoveryTracker.firstLook)
        XCTAssertNil(manager.allClear)
    }

    func testOnlyARecoveryGivesTheAllClear() async {
        let brokenURL = URL(string: "https://broken.example.com/api/v2/summary.json")!
        let url = URL(string: "https://status.example.com/api/v2/summary.json")!
        let broken = Provider(name: "Broken", baseURL: "https://broken.example.com")
        let provider = Provider(name: "R", baseURL: "https://status.example.com")
        func manager() async -> StatusManager {
            let manager = StatusManager(session: makeSession(), notifier: NotificationSpy(), defaults: freshDefaults())
            manager.providers = [broken, provider]
            StubURLProtocol.register(url: brokenURL, response: (majorOutageJSON, 200))
            StubURLProtocol.register(url: url, response: (operationalJSON, 200))
            await manager.poll(provider: broken)
            await manager.poll(provider: provider)
            return manager
        }

        let removed = await manager()
        removed.removeProvider(broken)
        XCTAssertEqual(removed.statusSummary?.text, "All operational")
        XCTAssertNil(removed.allClear)

        let muted = await manager()
        muted.toggleMute(for: broken)
        XCTAssertNil(muted.allClear)
        await recover(muted, muted.providers[0], url: brokenURL)
        XCTAssertEqual(muted.statusSummary?.text, "All operational")
        XCTAssertNil(muted.allClear, "A muted service recovered")

        let another = await manager()
        await recover(another, provider, url: url)
        XCTAssertNil(another.allClear, "One is still broken")
        await recover(another, broken, url: brokenURL)
        XCTAssertNotNil(another.allClear)
        another.providers.append(Provider(name: "New", baseURL: "https://new.example.com"))
        XCTAssertNil(another.allClear, "One has not been checked yet")
    }

    func testMaintenanceEndingIsNotARecovery() {
        let manager = StatusManager(session: makeSession(), notifier: NotificationSpy(), defaults: freshDefaults())
        let id = UUID()
        manager.recordRecovery(for: id, from: .underMaintenance, to: .operational)
        XCTAssertNil(manager.recentRecovery(for: id))
        manager.recordRecovery(for: id, from: .majorOutage, to: .operational)
        XCTAssertNotNil(manager.recentRecovery(for: id))
    }

    func testSameStatusDoesNotNotify() async {
        let url = URL(string: "https://status.example.com/api/v2/summary.json")!
        StubURLProtocol.register(url: url, response: (operationalJSON, 200))
        let spy = NotificationSpy()
        let manager = StatusManager(session: makeSession(), notifier: spy)
        let provider = Provider(name: "Steady", baseURL: "https://status.example.com")
        manager.providers = [provider]

        await manager.poll(provider: provider)
        await manager.poll(provider: provider)
        await manager.poll(provider: provider)

        XCTAssertTrue(spy.calls.isEmpty, "No transition — no notification")
    }

    func testFlapCountIncrementsWithEachTransition() async {
        let url = URL(string: "https://status.example.com/api/v2/summary.json")!
        let spy = NotificationSpy()
        let manager = StatusManager(session: makeSession(), notifier: spy)
        let provider = Provider(name: "Flappy", baseURL: "https://status.example.com")
        manager.providers = [provider]

        // Prime (first poll never notifies)
        StubURLProtocol.register(url: url, response: (operationalJSON, 200))
        await manager.poll(provider: provider)

        // 3 real transitions: op→out, out→op, op→out
        StubURLProtocol.register(url: url, response: (majorOutageJSON, 200))
        await manager.poll(provider: provider)
        StubURLProtocol.register(url: url, response: (operationalJSON, 200))
        await manager.poll(provider: provider)
        StubURLProtocol.register(url: url, response: (majorOutageJSON, 200))
        await manager.poll(provider: provider)

        XCTAssertEqual(spy.calls.count, 3)
        XCTAssertEqual(spy.calls.map(\.recentChangeCount), [1, 2, 3],
                       "Each transition within the 1h window should increment the change count")
    }

    func testMutedProviderDoesNotNotifyOnTransition() async {
        let url = URL(string: "https://status.example.com/api/v2/summary.json")!
        let spy = NotificationSpy()

        let manager = StatusManager(session: makeSession(), notifier: spy)
        var provider = Provider(name: "Muted", baseURL: "https://status.example.com")
        provider.isMuted = true
        manager.providers = [provider]

        StubURLProtocol.register(url: url, response: (operationalJSON, 200))
        await manager.poll(provider: provider)

        StubURLProtocol.register(url: url, response: (majorOutageJSON, 200))
        await manager.poll(provider: provider)

        XCTAssertTrue(spy.calls.isEmpty, "Muted providers must not fire transition notifications")
    }
    // MARK: - RSS item order

    /// Some feeds list items oldest first. The newest item is the one believed,
    /// not the first one in the file.
    func testRSSFindsTheNewestItemWhateverTheFeedOrder() async {
        let feed = #"""
        <?xml version="1.0" encoding="UTF-8"?>
        <rss version="2.0"><channel><title>Example</title>
          <item><title>Incident: Major outage</title><description>We are investigating a major outage.</description><guid>old</guid><pubDate>Fri, 26 Jun 2026 03:09:39 -0700</pubDate></item>
          <item><title>Incident: Delayed messages</title><description>The issue has been resolved.</description><guid>new</guid><pubDate>Thu, 17 Dec 2026 11:20:45 -0800</pubDate></item>
          <item><title>Incident: Slow uploads</title><description>The issue has been resolved.</description><guid>mid</guid><pubDate>Wed, 09 Dec 2026 08:37:05 -0800</pubDate></item>
        </channel></rss>
        """#.data(using: .utf8)!
        let url = URL(string: "https://status.example.com/feed/rss")!
        StubURLProtocol.register(url: url, response: (feed, 200))

        let manager = StatusManager(session: makeSession(), notifier: NotificationSpy(), defaults: freshDefaults())
        manager.snapshots = []
        let provider = Provider(name: "Example", baseURL: url.absoluteString, type: .rss)
        manager.providers = [provider]

        await manager.poll(provider: provider)

        XCTAssertEqual(manager.snapshots.first?.overallStatus, .operational)
        XCTAssertEqual(manager.snapshots.first?.activeIncidents.map(\.id), [])
    }

    // MARK: - RSS open incidents

    private struct FeedItem {
        let title: String
        var text = ""
        let daysAgo: Double
    }

    /// The snapshot after one poll of a feed with `items`.
    private func snapshot(ofFeed items: [FeedItem]) async -> ProviderSnapshot? {
        let clock = Date(timeIntervalSince1970: 1_798_000_000)
        let xml = items.enumerated().map { index, item in
            "<entry><title>\(item.title)</title><id>\(index)</id><updated>\(clock.addingTimeInterval(-item.daysAgo * 86_400).ISO8601Format())</updated><summary>\(item.text)</summary></entry>"
        }.joined()
        let url = URL(string: "https://status.example.com/feed.atom")!
        StubURLProtocol.register(url: url, response: (Data("<feed>\(xml)</feed>".utf8), 200))
        let manager = StatusManager(session: makeSession(), notifier: NotificationSpy(), defaults: freshDefaults(), now: { clock })
        manager.snapshots = []
        let provider = Provider(name: "Example", baseURL: url.absoluteString, type: .rss)
        manager.providers = [provider]
        await manager.poll(provider: provider)
        return manager.snapshots.first
    }

    func testRSSOlderOpenIncidentCountsWhenANewerOneIsResolved() async {
        // The markup is from xAI's and MiniMax's feeds.
        for status in ["&lt;h3&gt;Status: IDENTIFIED&lt;/h3&gt;", "&lt;strong&gt;Status:&lt;/strong&gt; Investigating"] {
            let snapshot = await snapshot(ofFeed: [
                FeedItem(title: "Login errors", text: "Status: Resolved", daysAgo: 0.1),
                FeedItem(title: "Uploads partially unavailable", text: status, daysAgo: 0.5),
            ])
            XCTAssertEqual(snapshot?.overallStatus, .partialOutage, status)
            XCTAssertEqual(snapshot?.activeIncidents.map(\.name), ["Uploads partially unavailable"], "A resolved incident is not active")
        }
    }

    func testRSSListsTheWorstOpenIncidentFirst() async {
        let snapshot = await snapshot(ofFeed: [
            FeedItem(title: "Slow uploads", text: "Status: Investigating. Degraded performance.", daysAgo: 0.1),
            FeedItem(title: "Login errors", text: "Status: Investigating. Major outage.", daysAgo: 0.5),
        ])
        XCTAssertEqual(snapshot?.overallStatus, .majorOutage)
        XCTAssertEqual(snapshot?.activeIncidents.map(\.name), ["Login errors", "Slow uploads"])
    }

    func testRSSStatusLineIsBelievedOverTheText() async {
        let open = await snapshot(ofFeed: [
            FeedItem(title: "Degraded performance on chat", text: "Status: Monitoring. We will post again once this is resolved.", daysAgo: 0.1),
        ])
        XCTAssertEqual(open?.overallStatus, .degradedPerformance)
        let vague = await snapshot(ofFeed: [
            FeedItem(title: "Login errors", text: "Status: Resolved", daysAgo: 0.1),
            FeedItem(title: "Increased latency", text: "Status: Monitoring. A fix is in place.", daysAgo: 0.5),
        ])
        XCTAssertEqual(vague?.overallStatus, .degradedPerformance)
        let ended = await snapshot(ofFeed: [FeedItem(title: "Database upgrade", text: "Status: Complete", daysAgo: 0.1)])
        XCTAssertEqual(ended?.overallStatus, .operational)
    }

    /// Feeds keep old items that never say they ended.
    func testRSSOlderItemsThatAreNotStatedOpenDoNotCount() async {
        for leftover in [
            FeedItem(title: "Critical security patching", text: "Work starts at 9 PM.", daysAgo: 1),
            // Some feeds post one item per update, each under its own id.
            FeedItem(title: "Investigating: Major API outage", daysAgo: 0.2),
            // CloudSigma leaves finished maintenance on this status.
            FeedItem(title: "Storage cluster maintenance", text: "Status: Monitoring. We are planning an upgrade.", daysAgo: 1),
        ] {
            let snapshot = await snapshot(ofFeed: [FeedItem(title: "Resolved: API errors", daysAgo: 0.1), leftover])
            XCTAssertEqual(snapshot?.overallStatus, .operational, leftover.title)
            XCTAssertEqual(snapshot?.activeIncidents.map(\.name), [], leftover.title)
        }
    }

    func testRSSRecoveryIsNamedAfterTheIncidentThatEnded() async {
        let url = URL(string: "https://status.example.com/feed.atom")!
        let spy = NotificationSpy()
        let manager = StatusManager(session: makeSession(), notifier: spy, defaults: freshDefaults())
        let provider = Provider(name: "Example", baseURL: url.absoluteString, type: .rss)
        manager.providers = [provider]
        for status in ["Investigating", "Resolved"] {
            let xml = "<feed><entry><title>Login errors</title><id>new</id><updated>2026-12-20T10:00:00Z</updated><summary>Status: Resolved</summary></entry>"
                + "<entry><title>Slow uploads</title><id>old</id><updated>2026-12-19T10:00:00Z</updated><summary>Status: \(status)</summary></entry></feed>"
            StubURLProtocol.register(url: url, response: (Data(xml.utf8), 200))
            await manager.poll(provider: provider, force: true)
        }
        XCTAssertEqual(spy.calls.map(\.to), [.operational])
        XCTAssertEqual(spy.calls.map(\.incident), ["Slow uploads"])
    }

    func testRSSNewestItemCountsHoweverOldOrVague() async {
        let old = await snapshot(ofFeed: [FeedItem(title: "Major outage", daysAgo: 90)])
        XCTAssertEqual(old?.overallStatus, .majorOutage)
        let vague = await snapshot(ofFeed: [FeedItem(title: "Onboarding access is disabled", daysAgo: 1)])
        XCTAssertEqual(vague?.overallStatus, .unknown)
        XCTAssertEqual(vague?.activeIncidents.count, 1)
    }
}

// MARK: - URLProtocol stub

/// Minimal URLProtocol that returns canned (data, statusCode) responses for
/// exact URL matches. Register with `StubURLProtocol.register(url:response:)`
/// before issuing a request.
final class StubURLProtocol: URLProtocol {
    private static var stubs: [URL: (Data, Int)] = [:]
    private static let lock = NSLock()

    static func register(url: URL, response: (Data, Int)) {
        lock.lock(); defer { lock.unlock() }
        stubs[url] = response
    }

    static func clearStubs() {
        lock.lock(); defer { lock.unlock() }
        stubs.removeAll()
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        Self.lock.lock()
        let stub = request.url.flatMap { Self.stubs[$0] }
        Self.lock.unlock()

        guard let url = request.url else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }

        if let (data, code) = stub {
            let response = HTTPURLResponse(
                url: url,
                statusCode: code,
                httpVersion: "HTTP/1.1",
                headerFields: ["Content-Type": "application/json"]
            )!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } else {
            client?.urlProtocol(self, didFailWithError: URLError(.cannotConnectToHost))
        }
    }

    override func stopLoading() {}
}

