import XCTest
@testable import StatusMonitor

@MainActor
final class StatusIOTests: XCTestCase {
    private let pageId = "59dd23da8827c804746f1664"

    private var provider: Provider {
        Provider(name: "OVHcloud US", baseURL: "https://status.us.ovhcloud.com", type: .statusio, pageId: pageId)
    }

    /// Cut down from https://api.status.io/1.0/status/59dd23da8827c804746f1664
    /// during open incidents. The last incident is resolved but still listed.
    private let busy = #"""
    {"result":{"status_overall":{"updated":"2026-12-24T17:03:14.257Z","status":"Partial Service Disruption","status_code":400},
     "status":[
      {"id":"c-metal","name":"Bare Metal Services","status":"Operational","status_code":100,"containers":[{"id":"r1","name":"VIN","status":"Operational","status_code":100}]},
      {"id":"c-vps","name":"Virtual Private Services","status":"Partial Service Disruption","status_code":400,"containers":[]},
      {"id":"c-web","name":"OVHcloud US Website Services","status":"Degraded Performance","status_code":300,"containers":[]}],
     "incidents":[
      {"_id":"i-vps","name":"Issue reported with ordering additional IPV4 for VPS","datetime_open":"2026-11-24T03:21:00.000Z","current_active":true,
       "messages":[{"details":"Ordering is unavailable.","state":100,"status":400,"datetime":"2026-11-24T03:21:00.000Z"}],
       "containers_affected":[{"_id":"r1","name":"VIN"}],"components_affected":[{"_id":"c-vps","name":"Virtual Private Services"}]},
      {"_id":"i-web","name":"Issue reported renaming baremetal dedicated server","datetime_open":"2026-11-24T03:05:10.295Z","current_active":true,
       "messages":[{"details":"We are looking into it.","state":100,"status":300,"datetime":"2026-11-24T03:05:10.303Z"},
                   {"details":"Issue has been resolved. Team is monitoring.","state":300,"status":100,"datetime":"2026-12-17T19:36:47.759Z"}],
       "containers_affected":[],"components_affected":[{"_id":"c-web","name":"OVHcloud US Website Services"}]},
      {"_id":"i-old","name":"One VPS host down in VIN","datetime_open":"2026-03-24T19:52:00.000Z","current_active":true,
       "messages":[{"details":"All instances are running normally.","state":400,"status":100,"datetime":"2026-03-24T19:52:00.000Z"}],
       "containers_affected":[],"components_affected":[{"_id":"c-vps","name":"Virtual Private Services"}]}],
     "maintenance":{"active":[],"upcoming":[{"_id":"m-next","name":"Router upgrade","datetime_open":"2026-10-20T13:00:00.000Z",
       "messages":[{"details":"Planned.","state":100,"status":200,"datetime":"2026-10-20T13:00:00.000Z"}],"components_affected":[]}]}}}
    """#

    private let healthy = #"{"result":{"status_overall":{"updated":"2026-12-24T05:03:05.181Z","status":"Fully Operational","status_code":100},"status":[{"id":"c1","name":"Colocation","status":"Fully Operational","status_code":100,"containers":[]}],"incidents":[],"maintenance":{"active":[],"upcoming":[]}}}"#

    private func parse(_ text: String) throws -> ProviderSnapshot {
        try StatusIO.snapshot(from: Data(text.utf8), provider: provider, now: Date())
    }

    func testHealthyPage() throws {
        let snapshot = try parse(healthy)
        XCTAssertEqual(snapshot.overallStatus, .operational)
        XCTAssertEqual(snapshot.components.map(\.name), ["Colocation"])
        XCTAssertTrue(snapshot.activeIncidents.isEmpty)
    }

    func testOpenIncidentsAreListedAndResolvedOnesAreNot() throws {
        let snapshot = try parse(busy)
        XCTAssertEqual(snapshot.overallStatus, .partialOutage)
        XCTAssertEqual(snapshot.components.map(\.status), [.operational, .partialOutage, .degradedPerformance])
        XCTAssertEqual(snapshot.activeIncidents.map(\.id), ["i-vps", "i-web"])
        XCTAssertEqual(snapshot.activeIncidents[0].url?.absoluteString, "https://status.us.ovhcloud.com/pages/incident/\(pageId)/i-vps")
    }

    func testIncidentTakesSeverityAndTextFromItsNewestMessage() throws {
        let incidents = try parse(busy).activeIncidents
        XCTAssertEqual(incidents.map(\.impact), [.partialOutage, .operational])
        let monitored = try XCTUnwrap(incidents.last)
        XCTAssertEqual(monitored.latestUpdate, "Issue has been resolved. Team is monitoring.")
        XCTAssertEqual(monitored.status, "Monitoring")
        XCTAssertEqual(monitored.updatedAt, StatusDate.parse("2026-12-17T19:36:47.759Z"))
        XCTAssertEqual(monitored.updates.map(\.status), ["Monitoring", "Investigating"])
    }

    func testIgnoringAnIncidentClearsTheComponentsItLists() throws {
        let page = try parse(busy)
        let ignores = page.ignoring(try XCTUnwrap(page.activeIncidents.first), with: [])
        XCTAssertEqual(page.applying(ignores).overallStatus, .degradedPerformance)
    }

    func testMaintenanceCountsOnlyOnceActive() throws {
        let active = healthy.replacingOccurrences(of: #""active":[]"#, with: #""active":[{"_id":"m1","name":"Network Upgrade","messages":[{"details":"Starting maintenance now.","state":200,"status":200,"datetime":"2026-12-24T05:00:00.000Z"}],"components_affected":[{"_id":"c1","name":"Colocation"}]}]"#)
        let snapshot = try parse(active)
        XCTAssertEqual(snapshot.overallStatus, .underMaintenance)
        XCTAssertEqual(snapshot.activeIncidents.map(\.name), ["Network Upgrade"])
        XCTAssertEqual(snapshot.activeIncidents[0].url?.absoluteString, "https://status.us.ovhcloud.com/pages/maintenance/\(pageId)/m1")
    }

    func testStatusCodes() {
        let expected: [Int: ComponentStatus] = [
            100: .operational, 200: .underMaintenance, 300: .degradedPerformance,
            400: .partialOutage, 500: .majorOutage, 600: .majorOutage, 999: .unknown,
        ]
        for (code, status) in expected {
            XCTAssertEqual(ComponentStatus(fromStatusIO: code), status, "\(code)")
        }
    }

    // MARK: - Page id

    func testPollsTheApiByPageIdAndOpensTheHumanPage() {
        XCTAssertEqual(provider.apiURL?.absoluteString, "https://api.status.io/1.0/status/\(pageId)")
        XCTAssertEqual(provider.externalURL?.absoluteString, "https://status.us.ovhcloud.com")
    }

    func testNeedsAValidPageId() {
        for id in [nil, "", "59dd23da", "../../59dd23da8827c804746", "59dd23da8827c804746f166g"] {
            let provider = Provider(name: "X", baseURL: "https://status.example.com", type: .statusio, pageId: id)
            XCTAssertNil(provider.apiURL, id ?? "nil")
            XCTAssertFalse(provider.hasValidURL, id ?? "nil")
        }
        XCTAssertFalse(ProviderType.statusio.acceptsCustomURL)
    }

    func testSavedServiceKeepsItsPageId() throws {
        let saved = try JSONDecoder().decode(Provider.self, from: JSONEncoder().encode(provider))
        XCTAssertEqual(saved.pageId, pageId)
        XCTAssertTrue(saved.pollsSameFeed(as: provider))
        var moved = saved
        moved.pageId = "5cf02dde58a00904bda41926"
        XCTAssertFalse(moved.pollsSameFeed(as: provider))
    }

    func testEveryCatalogEntryHasAPageId() {
        let entries = Catalog.bundled.entries.filter { $0.type == .statusio }
        XCTAssertFalse(entries.isEmpty)
        for entry in entries { XCTAssertNotNil(Provider(from: entry).apiURL, entry.id) }
    }
}
