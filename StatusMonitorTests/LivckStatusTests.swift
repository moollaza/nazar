import XCTest
@testable import StatusMonitor

@MainActor
final class LivckStatusTests: XCTestCase {
    private let provider = Provider(name: "united hoster", baseURL: "https://status.united-hoster.de", type: .livck)

    /// Cut down from https://status.united-hoster.de/status.json.
    private let healthy = #"{"page":{"id":"ZWDXQHX6EnoO97PTSh5lK","name":"united hoster GmbH - Systemstatus","url":"https://status.united-hoster.de","locale":"de","updated_at":"2027-01-02T00:24:57.108Z"},"status":{"indicator":"operational","description":"Alle Systeme funktionsfähig"},"components":[{"id":"1Ty6Lc3g4wzsVODOAdG9s","name":"Kundenportal","status":"operational","is_group":true,"group_id":null},{"id":"t33DsjkA9MQ97TXg9JoLK","name":"Kundenportal","status":"operational","is_group":false,"group_id":"1Ty6Lc3g4wzsVODOAdG9s"},{"id":"uk55WuP7F8lmImBQ0o4QM","name":"Rechenzentrum","status":"operational","is_group":true,"group_id":null},{"id":"TXxgR55QhRF6wZrWN3clq","name":"Frankfurt 1","status":"operational","is_group":false,"group_id":"uk55WuP7F8lmImBQ0o4QM"}],"incidents":[],"maintenances":[],"notices":[]}"#

    /// `healthy` with an open entry. No page had an open incident or maintenance
    /// to record, so these use the values in LIVCK's API reference.
    private func page(indicator: String = "operational", frankfurt: String = "operational", incident: String = "", maintenance: String = "", notice: String = "") -> String {
        healthy
            .replacingOccurrences(of: #""indicator":"operational""#, with: #""indicator":"\#(indicator)""#)
            .replacingOccurrences(of: #""Frankfurt 1","status":"operational""#, with: #""Frankfurt 1","status":"\#(frankfurt)""#)
            .replacingOccurrences(of: #""incidents":[]"#, with: #""incidents":[\#(incident)]"#)
            .replacingOccurrences(of: #""maintenances":[]"#, with: #""maintenances":[\#(maintenance)]"#)
            .replacingOccurrences(of: #""notices":[]"#, with: #""notices":[\#(notice)]"#)
    }

    private func parse(_ text: String) throws -> ProviderSnapshot {
        try LivckStatus.snapshot(from: Data(text.utf8), provider: provider, now: Date())
    }

    func testHealthyPageListsServicesWithTheirGroup() throws {
        let snapshot = try parse(healthy)
        XCTAssertEqual(snapshot.overallStatus, .operational)
        XCTAssertEqual(snapshot.components.map(\.name), ["Kundenportal", "Frankfurt 1 (Rechenzentrum)"])
        XCTAssertTrue(snapshot.activeIncidents.isEmpty)
    }

    func testComponentStatuses() throws {
        let expected: [String: ComponentStatus] = [
            "degraded": .degradedPerformance,
            "partial_outage": .partialOutage,
            "major_outage": .majorOutage,
            "under_maintenance": .underMaintenance,
            "something_new": .unknown,
        ]
        for (raw, status) in expected {
            let snapshot = try parse(page(indicator: raw, frankfurt: raw))
            XCTAssertEqual(snapshot.components.last?.status, status, raw)
            XCTAssertEqual(snapshot.overallStatus, status, raw)
        }
    }

    func testPageStatusCountsWhenNoComponentExplainsIt() throws {
        let snapshot = try parse(page(indicator: "major_outage"))
        XCTAssertEqual(snapshot.overallStatus, .majorOutage)
    }

    func testIncidentSeverity() throws {
        for (raw, impact) in ["minor": ComponentStatus.degradedPerformance, "major": .partialOutage, "critical": .majorOutage] {
            let snapshot = try parse(page(incident: #"{"id":"i1","name":"Störung","status":"investigating","severity":"\#(raw)","started_at":"2026-12-21T09:15:30+00:00"}"#))
            let incident = try XCTUnwrap(snapshot.activeIncidents.first)
            XCTAssertEqual(incident.name, "Störung")
            XCTAssertEqual(incident.status, "Investigating")
            XCTAssertEqual(incident.impact, impact, raw)
            XCTAssertEqual(incident.updatedAt, StatusDate.parse("2026-12-21T09:15:30Z"))
            XCTAssertEqual(snapshot.overallStatus, impact, raw)
        }
    }

    func testIncidentWithoutASeverityTakesThePageStatus() throws {
        let snapshot = try parse(page(indicator: "partial_outage", frankfurt: "partial_outage", incident: #"{"id":"i1","name":"Störung"}"#))
        XCTAssertEqual(snapshot.activeIncidents.first?.impact, .partialOutage)
        XCTAssertEqual(snapshot.activeIncidents.first?.impactIsItsOwn, false)
    }

    func testUnreadableEntryDoesNotHideTheOutage() throws {
        let noUsableId = try parse(page(indicator: "major_outage", incident: #"{"id":42,"name":"Störung"}"#, maintenance: #""soon""#))
        XCTAssertEqual(noUsableId.overallStatus, .majorOutage)
        XCTAssertTrue(noUsableId.activeIncidents.isEmpty)

        let oddSeverity = try parse(page(indicator: "major_outage", incident: #"{"id":"i1","name":"Störung","severity":{"value":"critical"}}"#))
        XCTAssertEqual(oddSeverity.activeIncidents.first?.name, "Störung")
        XCTAssertEqual(oddSeverity.activeIncidents.first?.impact, .majorOutage)
    }

    func testResolvedIncidentDoesNotCount() throws {
        let snapshot = try parse(page(incident: #"{"id":"i1","name":"Störung","status":"resolved","severity":"critical"}"#))
        XCTAssertEqual(snapshot.overallStatus, .operational)
        XCTAssertTrue(snapshot.activeIncidents.isEmpty)
    }

    func testOnlyMaintenanceInProgressCounts() throws {
        func maintenance(_ status: String) throws -> ProviderSnapshot {
            try parse(page(maintenance: #"{"id":"m1","name":"Wartung","status":"\#(status)"}"#))
        }
        XCTAssertEqual(try maintenance("in_progress").overallStatus, .underMaintenance)
        XCTAssertEqual(try maintenance("scheduled").overallStatus, .operational)
        XCTAssertTrue(try maintenance("scheduled").activeIncidents.isEmpty)
    }

    /// The notice is from https://cloud.statuspage.de/status.json.
    func testNoticeIsNotAnIncident() throws {
        let snapshot = try parse(page(notice: #"{"id":"3KnKQiYs6dNwUTwKc4wXJ","name":"Support über die Feiertage eingeschränkt","started_at":"2026-12-21T09:15:30+00:00"}"#))
        XCTAssertEqual(snapshot.overallStatus, .operational)
        XCTAssertTrue(snapshot.activeIncidents.isEmpty)
    }

    // MARK: - Polling

    private func poll(_ body: String) async -> ProviderSnapshot? {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [StubURLProtocol.self]
        let manager = StatusManager(session: URLSession(configuration: config), notifier: StatusManagerPollTests.NotificationSpy())
        manager.providers = [provider]
        manager.snapshots = []
        StubURLProtocol.register(url: URL(string: "https://status.united-hoster.de/status.json")!, response: (Data(body.utf8), 200))
        defer { StubURLProtocol.clearStubs() }
        await manager.poll(provider: provider)
        return manager.snapshots.first
    }

    func testPollReadsStatusJSON() async {
        let snapshot = await poll(page(indicator: "partial_outage", frankfurt: "partial_outage"))
        XCTAssertNil(snapshot?.error)
        XCTAssertEqual(snapshot?.overallStatus, .partialOutage)
    }

    func testPollRejectsAnotherFormat() async {
        let snapshot = await poll(#"{"page":{"status":"UP"}}"#)
        XCTAssertEqual(snapshot?.error, .formatNotRecognized)
    }
}
