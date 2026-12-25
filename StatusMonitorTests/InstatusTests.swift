import XCTest
@testable import StatusMonitor

final class InstatusTests: XCTestCase {

    // MARK: - Status mapping

    func testFromInstatusUp() {
        XCTAssertEqual(ComponentStatus(fromInstatus: "UP"), .operational)
    }

    func testFromInstatusOperationalComponent() {
        XCTAssertEqual(ComponentStatus(fromInstatus: "OPERATIONAL"), .operational)
    }

    func testFromInstatusDegraded() {
        XCTAssertEqual(ComponentStatus(fromInstatus: "DEGRADEDPERFORMANCE"), .degradedPerformance)
    }

    func testFromInstatusHasIssues() {
        XCTAssertEqual(ComponentStatus(fromInstatus: "HASISSUES"), .partialOutage)
    }

    func testFromInstatusPartialOutage() {
        XCTAssertEqual(ComponentStatus(fromInstatus: "PARTIALOUTAGE"), .partialOutage)
    }

    func testFromInstatusMajorOutage() {
        XCTAssertEqual(ComponentStatus(fromInstatus: "MAJOROUTAGE"), .majorOutage)
    }

    /// A minor outage must not be reported as a major one.
    func testFromInstatusMinorOutageIsPartial() {
        XCTAssertEqual(ComponentStatus(fromInstatus: "MINOROUTAGE"), .partialOutage)
    }

    func testFromInstatusUnderMaintenance() {
        XCTAssertEqual(ComponentStatus(fromInstatus: "UNDERMAINTENANCE"), .underMaintenance)
    }

    func testFromInstatusUnknownString() {
        XCTAssertEqual(ComponentStatus(fromInstatus: "garbage"), .unknown)
    }

    // MARK: - Decoding

    /// Captured from https://recraft.instatus.com/summary.json — the common
    /// case, where a healthy page omits the incident arrays entirely.
    private let healthyJSON = """
    {"page":{"name":"Recraft","url":"https://recraft.instatus.com","status":"UP"}}
    """

    /// Captured from https://manychat.instatus.com/summary.json — a page
    /// reporting UP while carrying an open degraded-performance incident.
    private let incidentJSON = """
    {
      "page": { "name": "Manychat", "url": "https://status.manychat.com", "status": "UP" },
      "activeIncidents": [
        {
          "id": "cmmxljn3s01ntuud42lsa7zud",
          "name": "Delays in Instagram automation",
          "started": "2026-03-17T03:00:00.000Z",
          "status": "IDENTIFIED",
          "impact": "DEGRADEDPERFORMANCE",
          "url": "https://status.manychat.com/cmmxljn3s01ntuud42lsa7zud",
          "updatedAt": "2026-05-06T15:19:52.073Z"
        }
      ]
    }
    """

    func testDecodesHealthyPageWithoutIncidentArrays() throws {
        let summary = try JSONDecoder().decode(InstatusSummary.self, from: Data(healthyJSON.utf8))
        XCTAssertEqual(summary.page.name, "Recraft")
        XCTAssertEqual(summary.page.status, "UP")
        XCTAssertNil(summary.activeIncidents)
        XCTAssertNil(summary.activeMaintenances)
    }

    func testDecodesActiveIncident() throws {
        let summary = try JSONDecoder().decode(InstatusSummary.self, from: Data(incidentJSON.utf8))
        let incident = try XCTUnwrap(summary.activeIncidents?.first)
        XCTAssertEqual(incident.impact, "DEGRADEDPERFORMANCE")
        XCTAssertEqual(incident.status, "IDENTIFIED")
    }

    /// The page-level status trails its own incidents on some Instatus pages,
    /// so the worst signal has to win or an active outage renders as healthy.
    func testIncidentImpactOverridesHealthyPageStatus() throws {
        let summary = try JSONDecoder().decode(InstatusSummary.self, from: Data(incidentJSON.utf8))
        let pageStatus = ComponentStatus(fromInstatus: summary.page.status)
        let incidentMax = (summary.activeIncidents ?? [])
            .map { ComponentStatus(fromInstatus: $0.impact ?? "") }
            .max() ?? .operational

        XCTAssertEqual(pageStatus, .operational)
        XCTAssertEqual(max(pageStatus, incidentMax), .degradedPerformance)
    }

    /// Atlassian pages put `status` at the top level. Instatus nests it inside
    /// `page`, so an Atlassian payload must not decode as Instatus.
    func testAtlassianPayloadDoesNotDecodeAsInstatus() {
        let atlassian = """
        {"page":{"name":"GitHub","url":"https://www.githubstatus.com"},
         "status":{"indicator":"none","description":"All Systems Operational"}}
        """
        XCTAssertThrowsError(
            try JSONDecoder().decode(InstatusSummary.self, from: Data(atlassian.utf8))
        )
    }

    /// An incident with no impact field must not turn a healthy page Unknown.
    func testIncidentWithoutImpactDoesNotElevateHealthyPage() throws {
        let json = """
        {"page":{"name":"X","status":"UP"},
         "activeIncidents":[{"id":"i1","name":"Something","status":"INVESTIGATING"}]}
        """
        let summary = try JSONDecoder().decode(InstatusSummary.self, from: Data(json.utf8))
        let pageStatus = ComponentStatus(fromInstatus: summary.page.status)
        let impact = summary.activeIncidents?.first?.impact
            .map(ComponentStatus.init(fromInstatus:)) ?? pageStatus
        XCTAssertEqual(max(pageStatus, impact), .operational)
    }

    @MainActor
    func testIncidentsAndMaintenanceShowTheirLastUpdate() async {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [StubURLProtocol.self]
        let manager = StatusManager(session: URLSession(configuration: config), notifier: StatusManagerPollTests.NotificationSpy())
        let provider = Provider(name: "Recraft", baseURL: "https://recraft.instatus.com", type: .instatus)
        manager.providers = [provider]
        manager.snapshots = []
        let json = """
        {"page": {"name": "Recraft", "url": "https://recraft.instatus.com", "status": "UP"},
         "activeIncidents": [{"id": "i1", "name": "API errors", "status": "IDENTIFIED", "impact": "PARTIALOUTAGE",
           "started": "2026-12-21T21:45:00.592Z", "updatedAt": "2026-12-21T21:51:02.342Z",
           "lastUpdate": {"message": "We found the cause.", "createdAt": "2026-12-21T21:50:29.766Z"}}],
         "activeMaintenances": [{"id": "m1", "name": "Network upgrade", "status": "INPROGRESS", "start": "2026-12-21T07:00:00.000Z",
           "updatedAt": "2026-12-20T07:00:00.602Z",
           "lastUpdate": {"message": "We will upgrade the network.", "createdAt": "2026-12-17T14:20:17.291Z"}}]}
        """
        StubURLProtocol.register(url: URL(string: "https://recraft.instatus.com/summary.json")!, response: (Data(json.utf8), 200))
        defer { StubURLProtocol.clearStubs() }
        await manager.poll(provider: provider)
        let shown = manager.snapshots.first?.activeIncidents ?? []
        XCTAssertEqual(shown.map(\.latestUpdate), ["We found the cause.", "We will upgrade the network."])
        XCTAssertEqual(shown.map(\.updatedAt), [StatusDate.parse("2026-12-21T21:50:29.766Z"), StatusDate.parse("2026-12-17T14:20:17.291Z")])
    }

    /// Shaped like https://status.owndata.com/summary.json, a healthy page with maintenance three weeks away.
    @MainActor
    func testMaintenanceThatHasNotStartedDoesNotCount() async {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [StubURLProtocol.self]
        let manager = StatusManager(session: URLSession(configuration: config), notifier: StatusManagerPollTests.NotificationSpy())
        let provider = Provider(name: "Own", baseURL: "https://status.owndata.com", type: .instatus)
        manager.providers = [provider]
        manager.snapshots = []
        let json = """
        {"page": {"name": "Own from Salesforce", "url": "https://status.owndata.com", "status": "UP"},
         "activeMaintenances": [{"id": "m1", "name": "Standard Maintenance", "status": "NOTSTARTEDYET",
           "start": "2027-01-12T14:00:00.000Z", "duration": 120}]}
        """
        StubURLProtocol.register(url: URL(string: "https://status.owndata.com/summary.json")!, response: (Data(json.utf8), 200))
        defer { StubURLProtocol.clearStubs() }
        await manager.poll(provider: provider)
        XCTAssertEqual(manager.snapshots.first?.overallStatus, .operational)
        XCTAssertEqual(manager.snapshots.first?.activeIncidents.count, 0)
    }

    // MARK: - Provider wiring

    func testInstatusProviderUsesSummaryEndpoint() {
        let provider = Provider(name: "Recraft", baseURL: "https://recraft.instatus.com", type: .instatus)
        XCTAssertEqual(provider.apiURL?.absoluteString, "https://recraft.instatus.com/summary.json")
    }
}
