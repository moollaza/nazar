import XCTest
@testable import StatusMonitor

@MainActor
final class SlackStatusTests: XCTestCase {
    /// 2027-01-15T08:00:00Z
    private let now = Date(timeIntervalSince1970: 1_800_000_000)
    private let provider = Provider(name: "Slack", baseURL: "https://slack-status.com", type: .slack)

    private let healthy = #"{"status":"ok","date_created":"2026-12-09T08:37:05-08:00","date_updated":"2026-12-09T08:37:05-08:00","active_incidents":[]}"#

    /// Shaped like the live v2.0.0 API: numeric ids, HTML notes oldest first, local offsets.
    private let busy = #"""
    {"status":"active","date_created":"2027-01-15T07:30:00Z","date_updated":"2027-01-15T07:55:00Z","active_incidents":[
      {"id":1601,"title":"Trouble uploading files","type":"incident","status":"active","url":"https://slack-status.com/2027-01/a",
       "date_created":"2027-01-14T23:10:00-08:00","date_updated":"2027-01-14T23:40:00-08:00","services":["Files"],
       "notes":[{"date_created":"2027-01-14T23:10:00-08:00","body":"<p>We're investigating.</p>"},
                {"date_created":"2027-01-14T23:40:00-08:00","body":"<p>We found the cause.&nbsp;</p><ul><li>Uploads may fail.</li><li>Retry later.</li></ul>"}]},
      {"id":1602,"title":"Messages failing to send","type":"outage","status":"active","url":"https://slack-status.com/2027-01/b",
       "date_created":"2027-01-14T23:20:00-08:00","date_updated":"2027-01-14T23:30:00-08:00","services":["Messaging","Connectivity"],
       "notes":[{"date_created":"2027-01-14T23:30:00-08:00","body":"<p>Messages are not sending.</p>"}]},
      {"id":1603,"title":"Encryption update rollout","type":"notice","status":"active","url":"https://slack-status.com/2027-01/c",
       "date_created":"2027-01-10T09:00:00-08:00","date_updated":"2027-01-14T09:00:00-08:00","services":["Huddles"],"notes":[]},
      {"id":1604,"title":"Search fixed","type":"incident","status":"resolved","url":"https://slack-status.com/2027-01/d",
       "date_created":"2027-01-14T20:00:00-08:00","date_updated":"2027-01-14T21:00:00-08:00","services":["Search"],"notes":[]},
      {"id":1605,"title":"Database maintenance","type":"notice","status":"scheduled","url":"https://slack-status.com/2027-01/e",
       "date_created":"2027-01-14T23:00:00-08:00","date_updated":"2027-01-14T22:00:00-08:00","services":["Workflows"],"notes":[]},
      {"id":1606,"title":"Future maintenance","type":"notice","status":"scheduled","url":"https://slack-status.com/2027-01/f",
       "date_created":"2027-01-20T23:00:00-08:00","date_updated":"2027-01-14T22:00:00-08:00","services":["Canvases"],"notes":[]},
      {"id":"1607","title":"New service trouble","type":"incident","status":"active","url":"https://slack-status.com/2027-01/g",
       "date_created":"2027-01-14T23:50:00-08:00","date_updated":"2027-01-14T23:50:00-08:00","services":["Lists"],"notes":[]}
    ]}
    """#

    private func parse(_ text: String) throws -> ProviderSnapshot {
        try SlackStatus.snapshot(from: Data(text.utf8), provider: provider, now: now)
    }

    private func status(of service: String, in snapshot: ProviderSnapshot) -> ComponentStatus? {
        snapshot.components.first { $0.id == service }?.status
    }

    func testHealthyPageListsEveryServiceAsOperational() throws {
        let snapshot = try parse(healthy)
        XCTAssertNil(snapshot.error)
        XCTAssertEqual(snapshot.overallStatus, .operational)
        XCTAssertEqual(snapshot.components.map(\.name), SlackStatus.services)
        XCTAssertTrue(snapshot.components.allSatisfy { $0.status == .operational })
        XCTAssertTrue(snapshot.activeIncidents.isEmpty)
        XCTAssertEqual(snapshot.lastUpdated, now)
    }

    func testOpenIssuesSetServiceStatusesBySlackSeverity() throws {
        let snapshot = try parse(busy)
        XCTAssertEqual(snapshot.overallStatus, .majorOutage)
        XCTAssertEqual(status(of: "Messaging", in: snapshot), .majorOutage)
        XCTAssertEqual(status(of: "Connectivity", in: snapshot), .majorOutage)
        XCTAssertEqual(status(of: "Files", in: snapshot), .degradedPerformance)
        XCTAssertEqual(status(of: "Workflows", in: snapshot), .underMaintenance)
        XCTAssertEqual(status(of: "Huddles", in: snapshot), .operational, "a notice is informational")
        XCTAssertEqual(status(of: "Search", in: snapshot), .operational, "resolved issues do not count")
        XCTAssertEqual(status(of: "Canvases", in: snapshot), .operational, "maintenance that has not started does not count")
        XCTAssertEqual(status(of: "Lists", in: snapshot), .degradedPerformance, "undocumented services are added")
        XCTAssertEqual(snapshot.components.last?.id, "Lists")
    }

    func testIncidentsAreWorstFirstWithTheNewestNote() throws {
        let snapshot = try parse(busy)
        XCTAssertEqual(snapshot.activeIncidents.map(\.id), ["1602", "1607", "1601", "1605", "1603"])
        let files = try XCTUnwrap(snapshot.activeIncidents.first { $0.id == "1601" })
        XCTAssertEqual(files.name, "Trouble uploading files")
        XCTAssertEqual(files.status, "Active")
        XCTAssertEqual(files.latestUpdate, "We found the cause.\n• Uploads may fail.\n• Retry later.")
        XCTAssertEqual(files.updates.map(\.body).last, "We're investigating.")
        XCTAssertEqual(files.updatedAt, StatusDate.parse("2027-01-15T07:40:00Z"))
        XCTAssertEqual(snapshot.activeIncidents.first { $0.id == "1605" }?.status, "Maintenance")
    }

    func testUnknownIssueTypeOrStatusIsUnknown() throws {
        let payload = #"{"status":"active","active_incidents":[{"id":1,"title":"?","type":"mystery","status":"active","services":["Search"]},{"id":2,"title":"?","type":"incident","status":"monitoring","services":["Files"]}]}"#
        let snapshot = try parse(payload)
        XCTAssertEqual(status(of: "Search", in: snapshot), .unknown)
        XCTAssertEqual(status(of: "Files", in: snapshot), .unknown)
        XCTAssertEqual(snapshot.overallStatus, .unknown)
    }

    func testOnlySlacksOwnPageIsValid() {
        XCTAssertEqual(provider.apiURL, URL(string: "https://slack-status.com/api/v2.0.0/current"))
        XCTAssertEqual(Provider(name: "Slack", baseURL: "https://slack-status.com/", type: .slack).apiURL, SlackStatus.currentURL)
        for url in ["http://slack-status.com", "https://status.slack.com", "https://slack-status.com.evil.example", "https://user@slack-status.com", "https://slack-status.com:444", "https://slack-status.com/feed/rss", "https://slack-status.com?x=1"] {
            XCTAssertNil(Provider(name: "Slack", baseURL: url, type: .slack).apiURL, url)
        }
        XCTAssertFalse(ProviderType.slack.acceptsCustomURL)
    }

    func testCatalogEntryPollsTheCurrentEndpoint() throws {
        let entry = try XCTUnwrap(Catalog.bundled.entries.first { $0.id == "slack" })
        XCTAssertEqual(entry.type, .slack)
        XCTAssertEqual(Provider(from: entry).apiURL, SlackStatus.currentURL)
    }

    // MARK: - Poll pipeline

    override func tearDown() {
        StubURLProtocol.clearStubs()
        super.tearDown()
    }

    private func makeManager(spy: StatusManagerPollTests.NotificationSpy) -> StatusManager {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [StubURLProtocol.self]
        return StatusManager(
            session: URLSession(configuration: config),
            notifier: spy,
            defaults: UserDefaults(suiteName: "SlackStatusTests.\(UUID())")!,
            now: { self.now }
        )
    }

    func testPollingNotifiesOnRecoveryAndKeepsLastGoodSnapshotOnBadJSON() async throws {
        let spy = StatusManagerPollTests.NotificationSpy()
        let manager = makeManager(spy: spy)
        manager.providers = [provider]
        let url = try XCTUnwrap(provider.apiURL)

        StubURLProtocol.register(url: url, response: (Data(busy.utf8), 200))
        await manager.poll(provider: provider)
        XCTAssertEqual(manager.worstStatus, .majorOutage)

        StubURLProtocol.register(url: url, response: (Data(#"{"status":"ok"}"#.utf8), 200))
        await manager.poll(provider: provider)
        let failed = try XCTUnwrap(manager.snapshots.first)
        XCTAssertEqual(failed.error?.message, "Status format not recognized")
        XCTAssertEqual(failed.overallStatus, .majorOutage)

        StubURLProtocol.register(url: url, response: (Data(healthy.utf8), 200))
        await manager.poll(provider: provider)
        XCTAssertEqual(manager.snapshots.first?.overallStatus, .operational)
        XCTAssertNil(manager.snapshots.first?.error)
        XCTAssertEqual(spy.calls.count, 1)
        XCTAssertEqual(spy.calls.first?.from, .majorOutage)
        XCTAssertEqual(spy.calls.first?.to, .operational)
    }
}
