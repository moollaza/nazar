import XCTest
@testable import StatusMonitor

@MainActor
final class ChecklyStatusTests: XCTestCase {
    private let provider = Provider(name: "Portkey", baseURL: "https://status.portkey.ai", type: .checkly)

    /// Captured from https://status.portkey.ai/api/v1/summary.json.
    private let healthy = #"{"page":{"name":"Portkey Status","url":"https://status.portkey.ai","status":"OPERATIONAL"},"activeIncidents":[],"activeMaintenances":[]}"#

    /// Captured from https://acme-status.checkly-status-page.com/api/v1/summary.json,
    /// an older page, which has no components.json.
    private let minorIncident = #"{"page":{"name":"A.C.M.E Status","url":"https://acme-status.checkly-status-page.com","status":"HAS_ISSUES"},"activeIncidents":[{"id":"699fe504-ecad-4b3d-b7c9-e589a676b012","name":"API response time","startedAt":"2026-06-24T07:42:35.645Z","status":"INVESTIGATING","severity":"MINOR","affectedServices":[{"id":"9ee0808a-4814-4172-962e-00d95c6494d0","name":"API Endpoints","group":"API"}],"url":"https://acme-status.checkly-status-page.com/incident/699fe504-ecad-4b3d-b7c9-e589a676b012","updatedAt":"2026-06-24T07:42:35.645Z"}],"activeMaintenances":[]}"#

    /// Shaped like https://status.resemble.ai/api/v1/components.json.
    private func components(gateway: String = "OPERATIONAL") -> String {
        #"[{"id":"c1","name":"Control Plane","description":"","status":"OPERATIONAL","children":[]},{"id":"g1","name":"API","description":"","status":"OPERATIONAL","children":[{"id":"c2","name":"Gateway","description":"","status":"\#(gateway)","children":[]}]}]"#
    }

    private func parse(_ summary: String, components: String? = nil) throws -> ProviderSnapshot {
        try ChecklyStatus.snapshot(
            summary: Data(summary.utf8), components: components.map { Data($0.utf8) }, provider: provider, now: Date()
        )
    }

    func testHealthyPageListsServicesWithTheirGroup() throws {
        let snapshot = try parse(healthy, components: components())
        XCTAssertEqual(snapshot.overallStatus, .operational)
        XCTAssertEqual(snapshot.components.map(\.name), ["Control Plane", "Gateway (API)"])
        XCTAssertTrue(snapshot.activeIncidents.isEmpty)
    }

    func testIncidentSeveritySetsStatusWhenThePageOnlySaysItHasIssues() throws {
        let snapshot = try parse(minorIncident)
        XCTAssertEqual(snapshot.overallStatus, .degradedPerformance)
        let incident = try XCTUnwrap(snapshot.activeIncidents.first)
        XCTAssertEqual(incident.name, "API response time")
        XCTAssertEqual(incident.impact, .degradedPerformance)
        XCTAssertEqual(incident.updatedAt, StatusDate.parse("2026-06-24T07:42:35.645Z"))

        let major = minorIncident.replacingOccurrences(of: "MINOR", with: "MAJOR")
        XCTAssertEqual(try parse(major).overallStatus, .majorOutage)
    }

    func testPageWithIssuesAndNothingListedIsNotHealthy() throws {
        let page = healthy.replacingOccurrences(of: "OPERATIONAL", with: "HAS_ISSUES")
        XCTAssertEqual(try parse(page, components: components()).overallStatus, .partialOutage)

        let unknownSeverity = minorIncident.replacingOccurrences(of: "MINOR", with: "SOMETHING_NEW")
        XCTAssertEqual(try parse(unknownSeverity).overallStatus, .partialOutage)
    }

    func testComponentOutageRatesAnIncidentWithoutASeverity() throws {
        let summary = #"{"page":{"name":"P","status":"MAJOR_OUTAGE"},"activeIncidents":[{"id":"i1","name":"Downtime","status":"INVESTIGATING"}],"activeMaintenances":[]}"#
        let snapshot = try parse(summary, components: components(gateway: "MAJOR_OUTAGE"))
        XCTAssertEqual(snapshot.overallStatus, .majorOutage)
        XCTAssertEqual(snapshot.activeIncidents.first?.impact, .majorOutage)
        XCTAssertEqual(snapshot.components.last?.status, .majorOutage)
    }

    func testOnlyMaintenanceInProgressCounts() throws {
        func page(_ status: String) -> String {
            healthy.replacingOccurrences(of: #""activeMaintenances":[]"#, with: #""activeMaintenances":[{"id":"m1","name":"Upgrade","status":"\#(status)"}]"#)
        }
        XCTAssertEqual(try parse(page("IN_PROGRESS")).overallStatus, .underMaintenance)
        XCTAssertEqual(try parse(page("SCHEDULED")).overallStatus, .operational)
    }

    func testIgnoringTheOnlyIncidentClearsAPageThatHasIssues() throws {
        let page = try parse(minorIncident)
        let ignores = page.ignoring(try XCTUnwrap(page.activeIncidents.first), with: [])
        XCTAssertEqual(page.applying(ignores).overallStatus, .operational)
    }

    func testUnknownStatusIsNotHealthy() throws {
        let page = healthy.replacingOccurrences(of: "OPERATIONAL", with: "SOMETHING_NEW")
        XCTAssertEqual(try parse(page).overallStatus, .unknown)
    }

    // MARK: - Polling

    private func poll(componentsResponse: (Data, Int)) async -> ProviderSnapshot? {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [StubURLProtocol.self]
        let manager = StatusManager(session: URLSession(configuration: config), notifier: StatusManagerPollTests.NotificationSpy())
        manager.providers = [provider]
        manager.snapshots = []
        StubURLProtocol.register(url: URL(string: "https://status.portkey.ai/api/v1/summary.json")!, response: (Data(healthy.utf8), 200))
        StubURLProtocol.register(url: URL(string: "https://status.portkey.ai/api/v1/components.json")!, response: componentsResponse)
        defer { StubURLProtocol.clearStubs() }
        await manager.poll(provider: provider)
        return manager.snapshots.first
    }

    func testPollReadsComponents() async {
        let snapshot = await poll(componentsResponse: (Data(components(gateway: "PARTIAL_OUTAGE").utf8), 200))
        XCTAssertNil(snapshot?.error)
        XCTAssertEqual(snapshot?.overallStatus, .partialOutage)
        XCTAssertEqual(snapshot?.components.count, 2)
    }

    func testPollWorksOnAPageWithoutComponents() async {
        let snapshot = await poll(componentsResponse: (Data(), 404))
        XCTAssertNil(snapshot?.error)
        XCTAssertEqual(snapshot?.overallStatus, .operational)
    }

    func testPollFailsWhenComponentsCannotBeRead() async {
        let snapshot = await poll(componentsResponse: (Data(), 500))
        XCTAssertEqual(snapshot?.error, .http(500))
    }
}
