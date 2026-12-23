import XCTest
import SwiftUI
import AppKit
@testable import StatusMonitor

/// Ignoring one incident inside a service: it stops counting toward the
/// service's status, does not notify, survives a relaunch, and is forgotten
/// once the incident leaves the feed.
@MainActor
final class IgnoreIncidentTests: XCTestCase {

    final class Spy: NotificationServicing {
        var count = 0
        func notify(providerId: UUID, provider: String, from: ComponentStatus, to: ComponentStatus, incident: String?, recentChangeCount: Int) {
            count += 1
        }
    }

    private let summaryURL = URL(string: "https://status.example.com/api/v2/summary.json")!
    private let awsURL = URL(string: "https://status.aws.amazon.com/rss/all.rss")!

    private func makeSession() -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [StubURLProtocol.self]
        return URLSession(configuration: config)
    }

    private func freshDefaults() -> UserDefaults {
        let name = "ignore-\(UUID().uuidString)"
        addTeardownBlock { UserDefaults().removePersistentDomain(forName: name) }
        return UserDefaults(suiteName: name)!
    }

    private func incident(_ id: String, _ impact: ComponentStatus, components: [String] = [], posted: TimeInterval = 0) -> IncidentSnapshot {
        IncidentSnapshot(id: id, name: id, impact: impact, status: impact.label, latestUpdate: nil,
                         updatedAt: Date(timeIntervalSince1970: posted), componentIds: components)
    }

    private func page(_ components: [String: ComponentStatus] = [:], _ incidents: [IncidentSnapshot], rollup: IncidentRollup = .componentsAndIncidents) -> ProviderSnapshot {
        ProviderSnapshot(
            id: UUID(), name: "Page", overallStatus: .majorOutage,
            components: components.map { ComponentSnapshot(id: $0.key, name: $0.key, status: $0.value) },
            activeIncidents: incidents, lastUpdated: Date(), error: nil, rollup: rollup)
    }

    override func tearDown() {
        super.tearDown()
        StubURLProtocol.clearStubs()
    }

    private func summary(components: String, incidents: String) -> Data {
        Data(#"""
        {
          "page": {"name": "Test", "url": "https://status.example.com"},
          "status": {"indicator": "major", "description": "Partial System Outage"},
          "components": [\#(components)],
          "incidents": [\#(incidents)],
          "scheduled_maintenances": []
        }
        """#.utf8)
    }

    /// The long-running regional outage the user wants to ignore, tagged with
    /// its region's component, plus an unrelated healthy component.
    private var regionalOutage: Data {
        summary(
            components: #"""
            {"id": "uae", "name": "UAE", "status": "major_outage"},
            {"id": "us", "name": "US", "status": "operational"}
            """#,
            incidents: #"""
            {"id": "i-uae", "name": "UAE region unavailable", "status": "identified", "impact": "major",
             "updated_at": "2026-09-15T10:00:00Z", "incident_updates": [], "components": [{"id": "uae"}]}
            """#)
    }

    private var allClear: Data {
        summary(components: #"{"id": "uae", "name": "UAE", "status": "operational"}"#, incidents: "")
    }

    func testIgnoredIncidentStopsCountingAndDoesNotNotify() async {
        let spy = Spy()
        let manager = StatusManager(session: makeSession(), notifier: spy, defaults: freshDefaults())
        let provider = Provider(name: "Cloud", baseURL: "https://status.example.com")
        manager.providers = [provider]
        StubURLProtocol.register(url: summaryURL, response: (regionalOutage, 200))
        await manager.poll(provider: provider)
        XCTAssertEqual(manager.snapshots[0].overallStatus, .majorOutage)

        var refreshes = 0
        manager.onPollCycleComplete = { refreshes += 1 }
        manager.ignoreIncident("i-uae", for: provider.id)
        XCTAssertEqual(refreshes, 1, "The menu bar tooltip follows at once")

        XCTAssertEqual(manager.snapshots[0].overallStatus, .operational)
        XCTAssertTrue(manager.snapshots[0].activeIncidents.isEmpty)
        XCTAssertEqual(manager.snapshots[0].ignoredIncidents.map(\.id), ["i-uae"])
        XCTAssertEqual(manager.worstStatus, .operational)

        // The next poll sees the same outage: still ignored, still quiet.
        await manager.poll(provider: provider)
        XCTAssertEqual(manager.snapshots[0].overallStatus, .operational)
        XCTAssertEqual(spy.count, 0)

        manager.stopIgnoringIncident("i-uae", for: provider.id)
        XCTAssertEqual(manager.snapshots[0].overallStatus, .majorOutage)
        XCTAssertEqual(manager.snapshots[0].activeIncidents.map(\.id), ["i-uae"])
    }

    func testIgnoreSurvivesRelaunch() async {
        let defaults = freshDefaults()
        let manager = StatusManager(session: makeSession(), notifier: Spy(), defaults: defaults)
        let provider = Provider(name: "Cloud", baseURL: "https://status.example.com")
        manager.providers = [provider]
        manager.saveProviders()
        StubURLProtocol.register(url: summaryURL, response: (regionalOutage, 200))
        await manager.poll(provider: provider)
        manager.ignoreIncident("i-uae", for: provider.id)

        let relaunched = StatusManager(session: makeSession(), notifier: Spy(), defaults: defaults)
        await relaunched.poll(provider: relaunched.providers[0])
        XCTAssertEqual(relaunched.snapshots[0].overallStatus, .operational)
        XCTAssertEqual(relaunched.snapshots[0].ignoredIncidents.map(\.id), ["i-uae"])
    }

    func testIgnoreIsForgottenWhenIncidentLeavesFeed() async {
        let manager = StatusManager(session: makeSession(), notifier: Spy(), defaults: freshDefaults())
        let provider = Provider(name: "Cloud", baseURL: "https://status.example.com")
        manager.providers = [provider]
        StubURLProtocol.register(url: summaryURL, response: (regionalOutage, 200))
        await manager.poll(provider: provider)
        manager.ignoreIncident("i-uae", for: provider.id)

        StubURLProtocol.register(url: summaryURL, response: (allClear, 200))
        await manager.poll(provider: provider)
        XCTAssertTrue(manager.providers[0].incidentIgnores.isEmpty)

        // The same incident id coming back is a new problem, so it counts.
        StubURLProtocol.register(url: summaryURL, response: (regionalOutage, 200))
        await manager.poll(provider: provider)
        XCTAssertEqual(manager.snapshots[0].overallStatus, .majorOutage)
    }

    func testIgnoringKeepsComponentsOtherIncidentsAffect() {
        let snapshot = ProviderSnapshot(
            id: UUID(), name: "Cloud", overallStatus: .majorOutage,
            components: [ComponentSnapshot(id: "uae", name: "UAE", status: .majorOutage),
                         ComponentSnapshot(id: "us", name: "US", status: .degradedPerformance)],
            activeIncidents: [
                IncidentSnapshot(id: "a", name: "UAE down", impact: .majorOutage, status: "identified",
                                 latestUpdate: nil, updatedAt: nil, componentIds: ["uae"]),
                IncidentSnapshot(id: "b", name: "US slow", impact: .degradedPerformance, status: "investigating",
                                 latestUpdate: nil, updatedAt: nil, componentIds: ["us"]),
            ],
            lastUpdated: Date(), error: nil)

        let shown = snapshot.ignoring(["a"])
        XCTAssertEqual(shown.overallStatus, .degradedPerformance)
        XCTAssertEqual(shown.activeIncidents.map(\.id), ["b"])
        XCTAssertEqual(snapshot.applying([]).overallStatus, .majorOutage)
    }

    // MARK: - Pages that report component status and incidents separately

    private func assertIgnoringClears(_ incidentId: String, _ snapshot: ProviderSnapshot, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertNotEqual(snapshot.overallStatus, .operational, file: file, line: line)
        XCTAssertEqual(snapshot.ignoring([incidentId]).overallStatus, .operational, file: file, line: line)
    }

    func testIgnoringASlackIssueClearsTheServicesItNames() throws {
        let json = #"""
        {"status":"active","active_incidents":[
          {"id":1601,"title":"Messages failing","type":"outage","status":"active","date_created":"2026-12-22T10:00:00Z",
           "date_updated":"2026-12-22T10:00:00Z","services":["Messaging","Connectivity"],"notes":[]}]}
        """#
        let provider = Provider(name: "Slack", baseURL: "https://slack-status.com", type: .slack)
        assertIgnoringClears("1601", try SlackStatus.snapshot(from: Data(json.utf8), provider: provider, now: Date()))
    }

    func testIgnoringASlackOutageLeavesTheOtherIssueForTheSameService() throws {
        func issue(_ id: Int, _ type: String) -> String {
            #"{"id":\#(id),"title":"t","type":"\#(type)","status":"active","date_created":"2026-12-22T10:00:00Z","date_updated":"2026-12-22T10:00:00Z","services":["Messaging"],"notes":[]}"#
        }
        let provider = Provider(name: "Slack", baseURL: "https://slack-status.com", type: .slack)
        for (other, expected) in [("notice", ComponentStatus.operational), ("incident", .degradedPerformance)] {
            let json = #"{"status":"active","active_incidents":[\#(issue(1, "outage")),\#(issue(2, other))]}"#
            let snapshot = try SlackStatus.snapshot(from: Data(json.utf8), provider: provider, now: Date())
            XCTAssertEqual(snapshot.ignoring(["1"]).overallStatus, expected)
        }
    }

    func testIgnoringAnAppleEventClearsEveryServiceThatListsIt() throws {
        let event = #"{"messageId":"e1","statusType":"Outage","eventStatus":"ongoing","message":"Users are affected."}"#
        let json = #"{"services":[{"serviceName":"iCloud Mail","events":[\#(event)]},{"serviceName":"iCloud Drive","events":[\#(event)]}]}"#
        let provider = Provider(name: "Apple", baseURL: "https://www.apple.com/support/systemstatus", type: .apple)
        assertIgnoringClears("e1", try AppleSystemStatus.snapshot(from: Data(json.utf8), provider: provider, now: Date()))
    }

    func testIgnoringABetterStackReportClearsItsResources() async throws {
        // The page sends affected resource ids as strings and as numbers.
        let json = #"""
        {"data":{"attributes":{"aggregate_state":"downtime"}},"included":[
          {"id":"11","type":"status_page_resource","attributes":{"public_name":"API","status":"downtime"}},
          {"id":"12","type":"status_page_resource","attributes":{"public_name":"Web","status":"degraded"}},
          {"id":"r1","type":"status_report","attributes":{"title":"API down","report_type":"manual","aggregate_state":"downtime",
           "affected_resources":[{"status_page_resource_id":"11","status":"downtime"},{"status_page_resource_id":12,"status":"degraded"}]}}]}
        """#
        StubURLProtocol.register(url: URL(string: "https://status.example.com/index.json")!, response: (Data(json.utf8), 200))
        let manager = StatusManager(session: makeSession(), notifier: Spy(), defaults: freshDefaults())
        let provider = Provider(name: "Better", baseURL: "https://status.example.com", type: .betterstack)
        manager.providers = [provider]
        await manager.poll(provider: provider)
        assertIgnoringClears("r1", try XCTUnwrap(manager.snapshots.first))
    }

    func testBetterStackCountsWhatAnIgnoredReportDoesNotExplain() async throws {
        let url = URL(string: "https://status.example.com/index.json")!
        let manager = StatusManager(session: makeSession(), notifier: Spy(), defaults: freshDefaults())
        let provider = Provider(name: "Better", baseURL: "https://status.example.com", type: .betterstack)
        manager.providers = [provider]
        func poll(api: String) async {
            let json = #"""
            {"data":{"attributes":{"aggregate_state":"downtime"}},"included":[
              {"id":"11","type":"status_page_resource","attributes":{"public_name":"API","status":"\#(api)"}},
              {"id":"12","type":"status_page_resource","attributes":{"public_name":"Web","status":"downtime"}},
              {"id":"r1","type":"status_report","attributes":{"title":"Web down","report_type":"manual","aggregate_state":"downtime",
               "affected_resources":[{"status_page_resource_id":11,"status":"resolved"},{"status_page_resource_id":12,"status":"downtime"}]}}]}
            """#
            StubURLProtocol.register(url: url, response: (Data(json.utf8), 200))
            await manager.poll(provider: provider)
        }
        await poll(api: "operational")
        manager.ignoreIncident("r1", for: provider.id)
        XCTAssertEqual(manager.snapshots[0].overallStatus, .operational)
        // The report says API recovered, so an API failure is a new one.
        await poll(api: "downtime")
        XCTAssertEqual(manager.snapshots[0].overallStatus, .majorOutage)
    }

    func testPageStatusFromAHiddenComponent() {
        func hidden(_ status: ComponentStatus, _ incident: IncidentSnapshot) -> ProviderSnapshot {
            var snapshot = page(["api": .operational], [incident], rollup: .components(countsNewIncidents: false))
            if status != .operational { snapshot.unlistedComponents = [.page(status)] }
            return snapshot
        }
        // The report lists a resource the page doesn't show.
        let report = incident("a", .underMaintenance, components: ["hidden"])
        XCTAssertEqual(hidden(.underMaintenance, report).ignoring(["a"]).overallStatus, .operational)
        XCTAssertEqual(hidden(.majorOutage, report).ignoring(["a"]).overallStatus, .majorOutage, "Maintenance doesn't explain an outage")

        // It recovers, then breaks again.
        let mild = incident("a", .degradedPerformance)
        let ignore = IncidentIgnore(mild, in: hidden(.majorOutage, mild)).updated(for: hidden(.operational, mild))
        XCTAssertEqual(hidden(.majorOutage, mild).applying([ignore].compactMap { $0 }).overallStatus, .majorOutage)
    }

    func testIgnoredIncidentsDoNotUseUpTheIncidentLimit() async {
        let manager = StatusManager(session: makeSession(), notifier: Spy(), defaults: freshDefaults())
        let provider = Provider(name: "Cloud", baseURL: "https://status.example.com")
        manager.providers = [provider]
        let uae = #"{"id": "i-uae", "name": "UAE region unavailable", "status": "identified", "impact": "major", "updated_at": "2026-09-15T10:00:00Z", "incident_updates": [], "components": [{"id": "uae"}]}"#
        let newer = (1...ProviderSnapshot.incidentLimit + 1).map { n in
            #"{"id": "n\#(n)", "name": "Issue \#(n)", "status": "investigating", "impact": "none", "updated_at": "2026-12-19T10:00:00Z", "incident_updates": []}"#
        }.joined(separator: ",")
        let component = #"{"id": "uae", "name": "UAE", "status": "major_outage"}"#
        StubURLProtocol.register(url: summaryURL, response: (summary(components: component, incidents: uae), 200))
        await manager.poll(provider: provider)
        manager.ignoreIncident("i-uae", for: provider.id)

        // Newer incidents push the ignored one past the limit. It stays
        // ignored and still doesn't count.
        StubURLProtocol.register(url: summaryURL, response: (summary(components: component, incidents: newer + "," + uae), 200))
        await manager.poll(provider: provider)
        XCTAssertEqual(manager.snapshots[0].overallStatus, .operational)
        XCTAssertEqual(manager.snapshots[0].ignoredIncidents.map(\.id), ["i-uae"])
        XCTAssertEqual(manager.snapshots[0].activeIncidents.count, ProviderSnapshot.incidentLimit)

        // Ignoring one of the newer ones makes room for the one that was cut.
        manager.ignoreIncident("n1", for: provider.id)
        XCTAssertEqual(manager.snapshots[0].activeIncidents.map(\.id), ["n2", "n3", "n4", "n5", "n6"])

        // Gone from a page that still has many incidents: forgotten.
        StubURLProtocol.register(url: summaryURL, response: (summary(components: component, incidents: newer), 200))
        await manager.poll(provider: provider)
        XCTAssertEqual(manager.providers[0].incidentIgnores.map(\.id), ["n1"])
    }

    func testComponentAnActiveIncidentAlsoListsStillCounts() {
        let snapshot = page(["api": .majorOutage], [incident("a", .majorOutage, components: ["api"]), incident("b", .operational, components: ["api"])])
        XCTAssertEqual(snapshot.ignoring(["a"]).overallStatus, .majorOutage)
        XCTAssertEqual(snapshot.ignoring(["a", "b"]).overallStatus, .operational)
    }

    /// The page as it was when the user ignored `a`, then as `later`.
    private func status(ignoring ids: Set<String> = ["a"], in before: ProviderSnapshot, then later: ProviderSnapshot) -> ComponentStatus {
        later.applying(before.activeIncidents.filter { ids.contains($0.id) }.map { IncidentIgnore($0, in: before) }).overallStatus
    }

    func testIncidentThatListsNoComponentsAccountsForWhatWasAlreadyBroken() {
        // Component and incident severities use different scales, so an
        // incident can be milder than the component it broke.
        let open = incident("a", .partialOutage)
        let before = page(["api": .majorOutage, "web": .operational], [open])
        XCTAssertEqual(status(in: before, then: before), .operational)
        XCTAssertEqual(status(in: before, then: page(["api": .degradedPerformance, "web": .operational], [open])), .operational)
        // A component that breaks later is a new problem, even a milder one,
        // and even if the ignored incident gets worse.
        XCTAssertEqual(status(in: before, then: page(["api": .majorOutage, "web": .degradedPerformance], [open])), .degradedPerformance)
        XCTAssertEqual(status(in: before, then: page(["api": .majorOutage, "web": .majorOutage], [incident("a", .majorOutage)])), .majorOutage)
        // So is a known one that gets worse.
        let mild = page(["api": .degradedPerformance], [open])
        XCTAssertEqual(status(in: mild, then: page(["api": .majorOutage], [open])), .majorOutage)

        let claimed = page(["api": .degradedPerformance], [open, incident("b", .operational, components: ["api"])])
        XCTAssertEqual(status(in: claimed, then: claimed), .degradedPerformance, "Another incident lists it")
    }

    func testAKnownComponentThatRecoversCountsIfItBreaksAgain() throws {
        let open = incident("a", .partialOutage)
        let broken = page(["api": .majorOutage], [open])
        let ignore = IncidentIgnore(open, in: broken)
        let after = try XCTUnwrap(ignore.updated(for: page(["api": .operational], [open])))
        XCTAssertEqual(broken.applying([ignore]).overallStatus, .operational)
        XCTAssertEqual(broken.applying([after]).overallStatus, .majorOutage)
    }

    func testTroubleTwoUnclearIncidentsShareCountsUntilBothAreIgnored() {
        let shared = page(["api": .majorOutage], [incident("a", .partialOutage), incident("b", .degradedPerformance)], rollup: .components(countsNewIncidents: false))
        XCTAssertEqual(shared.ignoring(["a"]).overallStatus, .majorOutage)
        XCTAssertEqual(shared.ignoring(["a", "b"]).overallStatus, .operational)
    }

    func testStatuspageIncidentThatDidNotCountStillDoesNot() async {
        let manager = StatusManager(session: makeSession(), notifier: Spy(), defaults: freshDefaults())
        let provider = Provider(name: "Cloud", baseURL: "https://status.example.com")
        manager.providers = [provider]
        let incidents = [("a", "critical", "uae"), ("b", "major", "us")].map { id, impact, component in
            #"{"id": "\#(id)", "name": "\#(id)", "status": "monitoring", "impact": "\#(impact)", "updated_at": "2026-12-19T10:00:00Z", "incident_updates": [], "components": [{"id": "\#(component)"}]}"#
        }.joined(separator: ",")
        let components = #"{"id": "uae", "name": "UAE", "status": "major_outage"}, {"id": "us", "name": "US", "status": "operational"}"#
        StubURLProtocol.register(url: summaryURL, response: (summary(components: components, incidents: incidents), 200))
        await manager.poll(provider: provider)
        manager.ignoreIncident("a", for: provider.id)
        XCTAssertEqual(manager.snapshots[0].overallStatus, .operational)
        XCTAssertEqual(manager.snapshots[0].activeIncidents.map(\.id), ["b"])
    }

    /// Polls `components`, ignores incident `a`, then polls again with `later`.
    private func pollIgnoringA(componentIds: [String]? = nil, _ first: (String, String), then later: (String, String)) async -> (StatusManager, Spy) {
        let spy = Spy()
        let manager = StatusManager(session: makeSession(), notifier: spy, defaults: freshDefaults())
        let provider = Provider(name: "Cloud", baseURL: "https://status.example.com", componentIds: componentIds)
        manager.providers = [provider]
        StubURLProtocol.register(url: summaryURL, response: (summary(components: first.0, incidents: first.1), 200))
        await manager.poll(provider: provider)
        manager.ignoreIncident("a", for: provider.id)
        XCTAssertEqual(manager.snapshots[0].overallStatus, .operational)
        await manager.poll(provider: provider)
        XCTAssertEqual(spy.count, 0, "The ignored incident is quiet")
        StubURLProtocol.register(url: summaryURL, response: (summary(components: later.0, incidents: later.1), 200))
        await manager.poll(provider: provider)
        return (manager, spy)
    }

    private func component(_ id: String, _ status: String) -> String {
        #"{"id": "\#(id)", "name": "\#(id)", "status": "\#(status)"}"#
    }

    private func incidentJSON(_ id: String, _ impact: String, _ components: [String]) -> String {
        let tags = components.map { #"{"id": "\#($0)"}"# }.joined(separator: ",")
        return #"{"id": "\#(id)", "name": "\#(id)", "status": "investigating", "impact": "\#(impact)", "updated_at": "2026-12-19T10:00:00Z", "incident_updates": [], "components": [\#(tags)]}"#
    }

    func testNewIncidentCountsWhileAnotherIsIgnored() async {
        let parts = component("uae", "major_outage") + "," + component("us", "operational")
        let a = incidentJSON("a", "major", ["uae"])
        for scope in [nil, ["uae", "us"]] {
            for b in [incidentJSON("b", "major", ["us"]), scope == nil ? incidentJSON("b", "major", []) : nil].compactMap({ $0 }) {
                let (manager, spy) = await pollIgnoringA(componentIds: scope, (parts, a), then: (parts, a + "," + b))
                XCTAssertEqual(manager.snapshots[0].overallStatus, .partialOutage)
                XCTAssertEqual(manager.worstStatus, .partialOutage)
                XCTAssertEqual(spy.count, 1)
            }
        }
    }

    func testIncidentThatWasOpenCountsOnceItGetsWorse() async {
        let parts = component("uae", "major_outage") + "," + component("us", "operational")
        let a = incidentJSON("a", "major", ["uae"])
        let (manager, spy) = await pollIgnoringA((parts, a + "," + incidentJSON("b", "minor", ["us"])),
                                                 then: (parts, a + "," + incidentJSON("b", "major", ["us"])))
        XCTAssertEqual(manager.snapshots[0].overallStatus, .partialOutage)
        XCTAssertEqual(spy.count, 1)
    }

    func testIgnoredIncidentComesBackWhenItGetsWorse() async {
        let ok = component("uae", "operational"), degraded = component("uae", "degraded_performance"), down = component("uae", "major_outage")
        func a(_ impact: String) -> String { incidentJSON("a", impact, ["uae"]) }
        for (before, later) in [
            ((degraded, a("minor")), (degraded, a("critical"))),
            ((degraded, a("minor")), (down, a("minor"))),
            // A page rates the incident and its components apart, so one being
            // bad already doesn't excuse the other.
            ((degraded, a("critical")), (down, a("critical"))),
            ((ok, a("critical")), (down, a("critical"))),
            ((down, a("minor")), (down, a("critical"))),
        ] {
            let (manager, spy) = await pollIgnoringA(before, then: later)
            XCTAssertGreaterThanOrEqual(manager.snapshots[0].overallStatus, .partialOutage)
            XCTAssertEqual(manager.snapshots[0].activeIncidents.map(\.id), ["a"])
            XCTAssertTrue(manager.snapshots[0].ignoredIncidents.isEmpty)
            XCTAssertEqual(spy.count, 1)

            // It doesn't go back to Ignored by itself.
            StubURLProtocol.register(url: summaryURL, response: (summary(components: before.0, incidents: before.1), 200))
            await manager.poll(provider: manager.providers[0])
            XCTAssertEqual(manager.snapshots[0].activeIncidents.map(\.id), ["a"])
        }
    }

    func testIgnoredIncidentStaysIgnoredWhileItIsNoWorse() async {
        let ok = component("us", "operational")
        let before = (component("uae", "partial_outage") + "," + ok, incidentJSON("a", "major", ["uae"]))
        for later in [
            (component("uae", "degraded_performance") + "," + ok, incidentJSON("a", "minor", ["uae"])),
            (component("uae", "operational") + "," + ok, before.1),
        ] {
            let (manager, spy) = await pollIgnoringA(before, then: later)
            XCTAssertEqual(manager.snapshots[0].overallStatus, .operational)
            // Back to where it was.
            StubURLProtocol.register(url: summaryURL, response: (summary(components: before.0, incidents: before.1), 200))
            await manager.poll(provider: manager.providers[0])
            XCTAssertEqual(manager.snapshots[0].overallStatus, .operational)
            XCTAssertEqual(manager.snapshots[0].ignoredIncidents.map(\.id), ["a"])
            XCTAssertEqual(spy.count, 0)
        }
    }

    func testIgnoredIncidentComesBackWhenItSpreads() async {
        let uae = component("uae", "major_outage"), us = component("us", "operational")
        for ids in [["uae"], ["uae", "us"]] {
            let (manager, spy) = await pollIgnoringA((uae + "," + us, incidentJSON("a", "major", ids)),
                                                     then: (uae + "," + component("us", "partial_outage"), incidentJSON("a", "major", ["uae", "us"])))
            XCTAssertEqual(manager.snapshots[0].overallStatus, .majorOutage)
            XCTAssertEqual(manager.snapshots[0].activeIncidents.map(\.id), ["a"])
            XCTAssertEqual(spy.count, 1)
        }
    }

    func testIgnoringASecondIncidentOnTheSameComponentKeepsTheFirstIgnored() async {
        let a = incidentJSON("a", "minor", ["uae"]), degraded = component("uae", "degraded_performance")
        for (worse, impact) in [("major_outage", "critical"), ("under_maintenance", "maintenance")] {
            let (manager, spy) = await pollIgnoringA((degraded, a), then: (component("uae", worse), a + "," + incidentJSON("b", impact, ["uae"])))
            manager.ignoreIncident("b", for: manager.providers[0].id)
            await manager.poll(provider: manager.providers[0])
            XCTAssertEqual(manager.snapshots[0].overallStatus, .operational)
            XCTAssertEqual(manager.snapshots[0].ignoredIncidents.map(\.id), ["a", "b"])
            XCTAssertEqual(spy.count, 1, "Only for b, before it was ignored")
        }
    }

    func testIgnoredSlackIssueComesBackWhenItSpreads() throws {
        func slack(_ services: String) throws -> ProviderSnapshot {
            let json = #"{"status":"active","active_incidents":[{"id":1,"title":"t","type":"incident","status":"active","date_created":"2026-12-22T10:00:00Z","date_updated":"2026-12-22T10:00:00Z","services":[\#(services)],"notes":[]}]}"#
            return try SlackStatus.snapshot(from: Data(json.utf8), provider: Provider(name: "Slack", baseURL: "https://slack-status.com", type: .slack), now: Date())
        }
        XCTAssertEqual(status(ignoring: ["1"], in: try slack(#""Search""#), then: try slack(#""Search""#)), .operational)
        XCTAssertEqual(status(ignoring: ["1"], in: try slack(#""Search""#), then: try slack(#""Search","Messaging""#)), .degradedPerformance)
    }

    func testIgnoredIncidentThatLaterListsAnotherIgnoredOnesComponentStaysIgnored() async {
        let parts = component("uae", "degraded_performance") + "," + component("us", "major_outage")
        let b = incidentJSON("b", "major", ["us"])
        for before in [[], ["uae"]] {
            let manager = StatusManager(session: makeSession(), notifier: Spy(), defaults: freshDefaults())
            let provider = Provider(name: "Cloud", baseURL: "https://status.example.com")
            manager.providers = [provider]
            StubURLProtocol.register(url: summaryURL, response: (summary(components: parts, incidents: incidentJSON("a", "minor", before) + "," + b), 200))
            await manager.poll(provider: provider)
            manager.ignoreIncident("a", for: provider.id)
            manager.ignoreIncident("b", for: provider.id)
            StubURLProtocol.register(url: summaryURL, response: (summary(components: parts, incidents: incidentJSON("a", "minor", ["uae", "us"]) + "," + b), 200))
            await manager.poll(provider: provider)
            XCTAssertEqual(manager.snapshots[0].overallStatus, .operational)
            XCTAssertEqual(manager.snapshots[0].ignoredIncidents.map(\.id), ["a", "b"])
        }
    }

    func testIgnoredIncidentThatLaterListsAComponentThatStillCountsComesBack() async {
        let parts = component("uae", "partial_outage") + "," + component("us", "partial_outage")
        let spy = Spy()
        let manager = StatusManager(session: makeSession(), notifier: spy, defaults: freshDefaults())
        let provider = Provider(name: "Cloud", baseURL: "https://status.example.com")
        manager.providers = [provider]
        StubURLProtocol.register(url: summaryURL, response: (summary(components: parts, incidents: incidentJSON("a", "major", ["uae"])), 200))
        await manager.poll(provider: provider)
        manager.ignoreIncident("a", for: provider.id)
        XCTAssertEqual(manager.snapshots[0].overallStatus, .partialOutage, "No incident accounts for us")
        StubURLProtocol.register(url: summaryURL, response: (summary(components: parts, incidents: incidentJSON("a", "major", ["uae", "us"])), 200))
        await manager.poll(provider: provider)
        XCTAssertEqual(manager.snapshots[0].overallStatus, .partialOutage)
        XCTAssertEqual(manager.snapshots[0].activeIncidents.map(\.id), ["a"])
        XCTAssertEqual(spy.count, 0, "Us never recovered")
    }

    func testIgnoredIncidentThatSpreadsToARecoveredComponentComesBack() {
        func now(_ db: ComponentStatus, _ aLists: [String], _ b: [IncidentSnapshot] = []) -> ProviderSnapshot {
            page(["api": .degradedPerformance, "db": db], [incident("a", .degradedPerformance, components: aLists)] + b)
        }
        let before = now(.majorOutage, ["api"], [incident("b", .majorOutage, components: ["db"])])
        var ignores = before.ignoring(before.activeIncidents[0], with: [])
        ignores = before.ignoring(before.activeIncidents[1], with: ignores)
        XCTAssertEqual(before.applying(ignores).overallStatus, .operational)
        ignores = now(.operational, ["api"]).keeping(ignores)
        let spread = now(.majorOutage, ["api", "db"])
        XCTAssertEqual(spread.applying(spread.keeping(ignores)).activeIncidents.map(\.id), ["a"])
    }

    func testStoppingAnIgnoreRestoresTheStatusBeforeIt() {
        let feed = page([:], [incident("new", .degradedPerformance, posted: 200), incident("old", .majorOutage, posted: 100)], rollup: .newestIncident)
        let ignores = feed.ignoring(feed.activeIncidents[0], with: [])
        XCTAssertEqual(feed.applying(ignores).overallStatus, .degradedPerformance)
        let both = feed.ignoring(feed.activeIncidents[1], with: ignores)
        XCTAssertEqual(feed.applying(both).overallStatus, .operational)
        XCTAssertEqual(feed.applying(both.filter { $0.id == "new" }).overallStatus, .degradedPerformance)
    }

    /// Datadog, PagerDuty and Better Stack stop listing a recovered component.
    func testComponentThatRecoversAndReturnsStaysIgnoredWhenThePageStopsListingIt() {
        let bad = page(["api": .degradedPerformance], [incident("a", .degradedPerformance, components: ["api"])])
        let fine = page(["api": .operational], [incident("a", .degradedPerformance)])
        let ignores = fine.keeping(bad.ignoring(bad.activeIncidents[0], with: []))
        XCTAssertEqual(bad.applying(bad.keeping(ignores)).overallStatus, .operational)
    }

    func testStoppingAnIgnoreShowsAnIncidentThatGotWorseBeforeIt() async {
        let parts = component("x", "operational") + "," + component("y", "major_outage")
        let a = incidentJSON("a", "major", ["y"])
        let (manager, _) = await pollIgnoringA((parts, a + "," + incidentJSON("b", "minor", ["x"])),
                                               then: (parts, a + "," + incidentJSON("b", "critical", ["x"])))
        let shown = manager.snapshots[0].overallStatus
        XCTAssertNotEqual(shown, .operational)
        manager.ignoreIncident("b", for: manager.providers[0].id)
        XCTAssertEqual(manager.snapshots[0].overallStatus, .operational)
        manager.stopIgnoringIncident("b", for: manager.providers[0].id)
        XCTAssertEqual(manager.snapshots[0].overallStatus, shown)
    }

    func testIgnoredIncidentThatLaterListsAKnownBrokenComponentStaysIgnored() async {
        let down = component("uae", "major_outage")
        let (manager, spy) = await pollIgnoringA((down, incidentJSON("a", "minor", [])), then: (down, incidentJSON("a", "minor", ["uae"])))
        XCTAssertEqual(manager.snapshots[0].overallStatus, .operational)
        XCTAssertEqual(spy.count, 0)
    }

    func testAnotherIncidentOnTheSameComponentLeavesTheIgnoredOneAlone() async {
        let a = incidentJSON("a", "minor", ["uae"])
        for impact in ["minor", "major", "critical"] {
            let (manager, spy) = await pollIgnoringA((component("uae", "degraded_performance"), a),
                                                     then: (component("uae", "major_outage"), a + "," + incidentJSON("b", impact, ["uae"])))
            XCTAssertEqual(manager.snapshots[0].overallStatus, .majorOutage)
            XCTAssertEqual(manager.snapshots[0].activeIncidents.map(\.id), ["b"])
            XCTAssertEqual(manager.snapshots[0].ignoredIncidents.map(\.id), ["a"])
            XCTAssertEqual(spy.count, 1)
        }
    }

    func testDegradedAfterMaintenanceIsWorseButNotTheReverse() {
        func now(_ api: ComponentStatus, _ impact: ComponentStatus) -> ProviderSnapshot { page(["api": api], [incident("a", impact, components: ["api"])]) }
        XCTAssertEqual(status(in: now(.degradedPerformance, .degradedPerformance), then: now(.underMaintenance, .degradedPerformance)), .operational)
        XCTAssertEqual(status(in: now(.underMaintenance, .underMaintenance), then: now(.degradedPerformance, .underMaintenance)), .majorOutage)
    }

    func testTwoIgnoredIncidentsDoNotExcuseEachOther() {
        func shared(_ status: ComponentStatus) -> ProviderSnapshot {
            page(["api": status], [incident("a", .degradedPerformance, components: ["api"]), incident("b", .degradedPerformance, components: ["api"])])
        }
        XCTAssertEqual(self.status(ignoring: ["a", "b"], in: shared(.degradedPerformance), then: shared(.majorOutage)), .majorOutage)
    }

    func testIgnoringMaintenanceAndAnIncidentOnTheSameComponentsHoldsBoth() {
        let both = page(["api": .degradedPerformance, "db": .underMaintenance], [
            incident("a", .degradedPerformance, components: ["api", "db"]), incident("m", .underMaintenance, components: ["api", "db"]),
        ])
        XCTAssertEqual(both.ignoring(["a", "m"]).ignoredIncidents.map(\.id), ["a", "m"])
    }

    /// The page doesn't rate `a`, so it borrows the page's status.
    func testUnratedIncidentStaysIgnoredWhenSomethingElseBreaks() {
        func a(_ borrowed: ComponentStatus) -> IncidentSnapshot {
            IncidentSnapshot(id: "a", name: "a", impact: borrowed, status: "", latestUpdate: nil, updatedAt: nil, impactIsItsOwn: false)
        }
        let before = page([:], [a(.degradedPerformance)])
        let later = page(["web": .majorOutage], [a(.majorOutage), incident("b", .majorOutage, components: ["web"])])
        let shown = later.applying(later.keeping([IncidentIgnore(before.activeIncidents[0], in: before)]))
        XCTAssertEqual(shown.ignoredIncidents.map(\.id), ["a"])
        XCTAssertEqual(shown.overallStatus, .majorOutage)
    }

    func testIgnoredMaintenanceStaysIgnoredWhenItsWorkStarts() {
        func upgrade(_ db: ComponentStatus) -> ProviderSnapshot { page(["db": db], [incident("m", .underMaintenance, components: ["db"])]) }
        XCTAssertEqual(status(ignoring: ["m"], in: upgrade(.operational), then: upgrade(.underMaintenance)), .operational)
        XCTAssertEqual(status(ignoring: ["m"], in: upgrade(.underMaintenance), then: upgrade(.majorOutage)), .majorOutage)
    }

    func testIgnoredSlackAndFeedIncidentsComeBackWhenTheyGetWorse() {
        for rollup in [IncidentRollup.incidents, .newestIncident] {
            let before = page([:], [incident("a", .degradedPerformance, posted: 100)], rollup: rollup)
            let later = page([:], [incident("a", .majorOutage, posted: 200)], rollup: rollup)
            XCTAssertEqual(status(in: before, then: later), .majorOutage)
        }
    }

    func testComponentThatBreaksWithNoIncidentCountsBesideAnIgnoredOne() async {
        let a = incidentJSON("a", "major", ["uae"])
        let (manager, spy) = await pollIgnoringA((component("uae", "major_outage") + "," + component("us", "operational"), a),
                                                 then: (component("uae", "major_outage") + "," + component("us", "partial_outage"), a))
        XCTAssertEqual(manager.snapshots[0].overallStatus, .partialOutage)
        XCTAssertEqual(manager.worstStatus, .partialOutage)
        XCTAssertEqual(spy.count, 1)
    }

    func testSixthIncidentCountsWhenTheFirstFiveAreIgnored() async {
        let ids = (1...6).map { "c\($0)" }
        let parts = ids.map { component($0, "major_outage") }.joined(separator: ",")
        let manager = StatusManager(session: makeSession(), notifier: Spy(), defaults: freshDefaults())
        let provider = Provider(name: "Cloud", baseURL: "https://status.example.com")
        manager.providers = [provider]
        let incidents = ids.map { incidentJSON("i-\($0)", "critical", [$0]) }.joined(separator: ",")
        StubURLProtocol.register(url: summaryURL, response: (summary(components: parts, incidents: incidents), 200))
        await manager.poll(provider: provider)
        for id in ids.dropLast() { manager.ignoreIncident("i-\(id)", for: provider.id) }
        XCTAssertEqual(manager.snapshots[0].overallStatus, .majorOutage)
        XCTAssertEqual(manager.snapshots[0].activeIncidents.map(\.id), ["i-c6"])
        manager.ignoreIncident("i-c6", for: provider.id)
        XCTAssertEqual(manager.snapshots[0].overallStatus, .operational)
    }

    func testIgnoreHoldsThroughFailedChecks() async {
        let manager = StatusManager(session: makeSession(), notifier: Spy(), defaults: freshDefaults())
        let provider = Provider(name: "Cloud", baseURL: "https://status.example.com")
        manager.providers = [provider]
        StubURLProtocol.register(url: summaryURL, response: (regionalOutage, 200))
        await manager.poll(provider: provider)
        manager.ignoreIncident("i-uae", for: provider.id)

        StubURLProtocol.register(url: summaryURL, response: (Data(), 500))
        await manager.poll(provider: provider, force: true)
        XCTAssertEqual(manager.snapshots[0].ignoredIncidents.count, 1, "One failure keeps the last good data")
        await manager.poll(provider: provider, force: true)
        XCTAssertTrue(manager.snapshots[0].activeIncidents.isEmpty)
        XCTAssertTrue(manager.snapshots[0].ignoredIncidents.isEmpty, "The list is emptied, so the count goes too")

        StubURLProtocol.register(url: summaryURL, response: (regionalOutage, 200))
        await manager.poll(provider: provider, force: true)
        XCTAssertEqual(manager.snapshots[0].overallStatus, .operational)
        XCTAssertEqual(manager.snapshots[0].ignoredIncidents.map(\.id), ["i-uae"])
    }

    func testPageWithOnlyIgnoredIncidentsStaysReadableForOneFailedCheck() async {
        let manager = StatusManager(session: makeSession(), notifier: Spy(), defaults: freshDefaults())
        let provider = Provider(name: "Cloud", baseURL: "https://status.example.com")
        manager.providers = [provider]
        StubURLProtocol.register(url: summaryURL, response: (summary(components: "", incidents: incidentJSON("i", "critical", [])), 200))
        await manager.poll(provider: provider)
        manager.ignoreIncident("i", for: provider.id)

        StubURLProtocol.register(url: summaryURL, response: (Data(), 500))
        await manager.poll(provider: provider, force: true)
        XCTAssertNil(manager.snapshots[0].unreadableError, "The ignored incident is still listed")
        await manager.poll(provider: provider, force: true)
        XCTAssertEqual(manager.snapshots[0].unreadableError, .http(500))
    }

    func testIgnoredMaintenanceStaysIgnoredWhileItIsVerified() async {
        let spy = Spy()
        let manager = StatusManager(session: makeSession(), notifier: spy, defaults: freshDefaults())
        let provider = Provider(name: "Cloud", baseURL: "https://status.example.com")
        manager.providers = [provider]
        func body(_ status: String) -> Data {
            Data(#"{"page": {"name": "T", "url": "https://status.example.com"}, "status": {"indicator": "maintenance", "description": ""}, "components": [{"id": "db", "name": "DB", "status": "under_maintenance"}], "incidents": [], "scheduled_maintenances": [{"id": "m", "name": "Upgrade", "status": "\#(status)", "impact": "none", "updated_at": "2026-12-19T10:00:00Z", "incident_updates": []}]}"#.utf8)
        }
        StubURLProtocol.register(url: summaryURL, response: (body("in_progress"), 200))
        await manager.poll(provider: provider)
        manager.ignoreIncident("m", for: provider.id)
        XCTAssertEqual(manager.snapshots[0].overallStatus, .operational)
        StubURLProtocol.register(url: summaryURL, response: (body("verifying"), 200))
        await manager.poll(provider: provider)
        XCTAssertEqual(manager.snapshots[0].overallStatus, .operational)
        XCTAssertEqual(spy.count, 0)
    }

    func testMaintenanceThatListsNoComponentsAccountsOnlyForMaintenance() {
        let before = page(["api": .degradedPerformance, "db": .underMaintenance], [incident("a", .underMaintenance)])
        XCTAssertEqual(status(in: before, then: before), .degradedPerformance)
    }

    func testIgnoringAnInstatusIncidentKeepsLaterPageWarnings() async {
        let url = URL(string: "https://status.example.com/summary.json")!
        func body(_ page: String) -> Data {
            Data(#"{"page":{"name":"I","url":"https://status.example.com","status":"\#(page)"},"activeIncidents":[{"id":"i1","name":"Slow","started":"2026-12-22T10:00:00Z","status":"IDENTIFIED","impact":"MINOROUTAGE","url":"https://status.example.com/i1"}]}"#.utf8)
        }
        let manager = StatusManager(session: makeSession(), notifier: Spy(), defaults: freshDefaults())
        let provider = Provider(name: "I", baseURL: "https://status.example.com", type: .instatus)
        manager.providers = [provider]
        StubURLProtocol.register(url: url, response: (body("HASISSUES"), 200))
        await manager.poll(provider: provider)
        XCTAssertNotEqual(manager.snapshots.first?.overallStatus, .operational)
        manager.ignoreIncident("i1", for: provider.id)
        XCTAssertEqual(manager.snapshots.first?.overallStatus, .operational)

        // Its status can trail the incident, then catch up.
        StubURLProtocol.register(url: url, response: (body("UP"), 200))
        await manager.poll(provider: provider)
        StubURLProtocol.register(url: url, response: (body("HASISSUES"), 200))
        await manager.poll(provider: provider)
        XCTAssertEqual(manager.snapshots.first?.overallStatus, .operational)

        // The page gets worse before it posts an incident for it.
        StubURLProtocol.register(url: url, response: (body("MAJOROUTAGE"), 200))
        await manager.poll(provider: provider)
        XCTAssertEqual(manager.snapshots.first?.overallStatus, .majorOutage)
    }

    func testReportsThatDidNotCountStillDoNotOnceOneIsIgnored() {
        let better = page(["api": .majorOutage], [incident("a", .majorOutage, components: ["api"]), incident("b", .underMaintenance)], rollup: .components(countsNewIncidents: false))
        XCTAssertEqual(better.ignoring(["a"]).overallStatus, .operational)
    }

    func testUnlistedComponentStillCounts() {
        var snapshot = page(["api": .degradedPerformance], [incident("a", .degradedPerformance, components: ["api"])])
        snapshot.unlistedComponents = [ComponentSnapshot(id: "hidden", name: "hidden", status: .majorOutage)]
        XCTAssertEqual(snapshot.ignoring(["a"]).overallStatus, .majorOutage)
    }

    func testIgnoringDatadogMaintenanceClearsItsComponents() async throws {
        let json = #"""
        {"name":"Dog","components":[{"id":"web","name":"Web","status":"maintenance","position":0}],"incidents":[],
         "maintenances":[{"id":"m1","title":"Database upgrade","currentStatus":"in_progress","componentsAffected":[{"id":"web","name":"Web","status":"maintenance"}]}]}
        """#
        StubURLProtocol.register(url: URL(string: "https://status.example.com/config.json")!, response: (Data(json.utf8), 200))
        let manager = StatusManager(session: makeSession(), notifier: Spy(), defaults: freshDefaults())
        let provider = Provider(name: "Dog", baseURL: "https://status.example.com", type: .datadog)
        manager.providers = [provider]
        await manager.poll(provider: provider)
        XCTAssertEqual(manager.snapshots.first?.overallStatus, .underMaintenance)
        manager.ignoreIncident("m1", for: provider.id)
        XCTAssertEqual(manager.snapshots.first?.overallStatus, .operational)
    }

    // MARK: - Feeds

    func testRSSIgnoreKeepsNewestItemRule() {
        // Newest event resolved; an older event never got a resolved item.
        let snapshot = ProviderSnapshot(
            id: UUID(), name: "Feed", overallStatus: .operational, components: [],
            activeIncidents: [
                incident("new", .operational, posted: 300), incident("mid", .degradedPerformance, posted: 200), incident("old", .majorOutage, posted: 100),
            ],
            lastUpdated: Date(), error: nil, rollup: .newestIncident)
        XCTAssertEqual(snapshot.ignoring(["mid"]).overallStatus, .operational)
        XCTAssertEqual(snapshot.ignoring(["new"]).overallStatus, .operational, "Ignoring must not raise the status")
    }

    func testRSSIgnoringNewestDoesNotPromoteAWorseOldItem() {
        let feed = page([:], [incident("new", .degradedPerformance, posted: 200), incident("old", .partialOutage, posted: 100)], rollup: .newestIncident)
        XCTAssertEqual(feed.ignoring(["new"]).overallStatus, .degradedPerformance)
        XCTAssertEqual(feed.ignoring(["new", "old"]).overallStatus, .operational)
    }

    /// A feed as it was when the user ignored `a`, then as `later`.
    private func feedStatus(_ before: [IncidentSnapshot], then later: [IncidentSnapshot]) -> ComponentStatus {
        status(in: page([:], before, rollup: .newestIncident), then: page([:], later, rollup: .newestIncident))
    }

    func testRSSUpdateToAnIgnoredIncidentCountsOnlyWhenWorse() {
        let a = incident("a", .partialOutage, posted: 100)
        let outage = incident("b", .majorOutage, posted: 200)
        XCTAssertEqual(feedStatus([a], then: [outage, a]), .majorOutage)
        // The ignored one posts again and is now the newest.
        XCTAssertEqual(feedStatus([a], then: [incident("a", .partialOutage, posted: 300), outage]), .majorOutage)

        // It gets worse while an older item it was hiding is still listed.
        let mild = incident("a", .degradedPerformance, posted: 100)
        let older = incident("old", .partialOutage, posted: 50)
        XCTAssertEqual(feedStatus([mild, older], then: [incident("a", .majorOutage, posted: 300), older]), .majorOutage)
    }

    func testRSSHiddenIncidentCountsInFullOnceItIsTheNewest() throws {
        let mild = incident("a", .degradedPerformance, posted: 100), old = incident("old", .majorOutage, posted: 50)
        let before = page([:], [mild, old], rollup: .newestIncident)
        let ignore = IncidentIgnore(mild, in: before)
        XCTAssertEqual(before.applying([ignore]).overallStatus, .degradedPerformance)
        let bumped = page([:], [incident("old", .majorOutage, posted: 200), mild], rollup: .newestIncident)
        XCTAssertEqual(bumped.applying([try XCTUnwrap(ignore.updated(for: bumped))]).overallStatus, .majorOutage)
    }

    func testRSSNewOrWorseItemCountsInFullWhateverItsDate() {
        // Many feeds date an item by when the incident started.
        let mild = incident("a", .degradedPerformance, posted: 100)
        XCTAssertEqual(feedStatus([mild], then: [mild, incident("backdated", .majorOutage, posted: 50)]), .majorOutage)
        XCTAssertEqual(feedStatus([mild, incident("old", .degradedPerformance, posted: 50)],
                                  then: [mild, incident("old", .majorOutage, posted: 50)]), .majorOutage)
    }

    // MARK: - AWS

    private let awsFeed = Data(#"""
    <?xml version="1.0" encoding="UTF-8"?>
    <rss version="2.0"><channel>
      <item><title><![CDATA[Service disruption: Increased Error Rates]]></title>
        <pubDate>Tue, 15 Sep 2026 03:27:10 PDT</pubDate>
        <guid>https://status.aws.amazon.com/#multipleservices-me-central-1_1789468030</guid>
        <description><![CDATA[Update on the UAE (me-central-1) Region.]]></description></item>
      <item><title><![CDATA[Service disruption: Increased Error Rates]]></title>
        <pubDate>Tue, 15 Sep 2026 03:22:28 PDT</pubDate>
        <guid>https://status.aws.amazon.com/#multipleservices-me-south-1_1789467748</guid>
        <description><![CDATA[Update on the Bahrain (me-south-1) Region.]]></description></item>
      <item><title><![CDATA[Service disruption: Increased Error Rates]]></title>
        <pubDate>Thu, 30 Apr 2026 00:25:54 PDT</pubDate>
        <guid>https://status.aws.amazon.com/#multipleservices-me-central-1_1777533954</guid>
        <description><![CDATA[Earlier update on the UAE Region.]]></description></item>
      <item><title><![CDATA[Resolved: Increased API Error Rates]]></title>
        <pubDate>Mon, 02 Mar 2026 17:00:00 PST</pubDate>
        <guid>https://status.aws.amazon.com/#ec2-us-gov-west-1_1772456400</guid>
        <description><![CDATA[The service is operating normally.]]></description></item>
    </channel></rss>
    """#.utf8)

    func testAWSUpdatesGroupIntoOneIncidentPerEvent() throws {
        let items = try RSSStatusParser(data: awsFeed).parse()
        let incidents = StatusManager.rssIncidents(from: items)

        XCTAssertEqual(incidents.map(\.id), ["multipleservices-me-central-1", "multipleservices-me-south-1", "ec2-us-gov-west-1"])
        XCTAssertEqual(incidents[0].name, "Service disruption: Increased Error Rates (me-central-1)")
        XCTAssertEqual(incidents[0].updates.count, 2)
        XCTAssertEqual(incidents[0].latestUpdate, "Update on the UAE (me-central-1) Region.")
        XCTAssertEqual(incidents[2].name, "Resolved: Increased API Error Rates (us-gov-west-1)")
        XCTAssertEqual(incidents[2].impact, .operational)
        XCTAssertEqual(incidents.map(\.hasEnded), [false, false, true])
    }

    private func awsItem(_ title: String, _ time: Int) -> RSSItem {
        RSSItem(title: title, description: "", guid: "https://status.aws.amazon.com/#ec2-us-east-1_\(time)",
                pubDate: Date(timeIntervalSince1970: TimeInterval(time)))
    }

    func testAWSResolvedItemEndsTheIgnoreAndSplitsTheNextIncident() throws {
        let june = awsItem("Service disruption: Increased Error Rates", 100)
        let resolved = awsItem("Service is operating normally: Increased Error Rates", 200)
        let december = awsItem("Service disruption: Power Loss", 300)

        func shown(_ items: [RSSItem]) -> ProviderSnapshot { page([:], StatusManager.rssIncidents(from: items), rollup: .newestIncident) }
        let ignore = IncidentIgnore(try XCTUnwrap(shown([june]).activeIncidents.first), in: shown([june]))
        XCTAssertEqual(shown([june]).applying([ignore]).overallStatus, .operational)

        let closed = shown([resolved, june]).applying([ignore])
        XCTAssertEqual(closed.activeIncidents.map(\.id), ["ec2-us-east-1"], "Ended, so nothing is left to ignore")
        XCTAssertTrue(closed.ignoredIncidents.isEmpty)
        XCTAssertEqual(closed.activeIncidents[0].impact, .operational)

        // The app was closed while it was resolved, so only the new one is seen.
        let later = shown([december, resolved, june]).applying([ignore])
        XCTAssertEqual(later.activeIncidents.map(\.id), ["ec2-us-east-1", "ec2-us-east-1#1"])
        XCTAssertEqual(later.activeIncidents[0].name, "Service disruption: Power Loss (us-east-1)")
        XCTAssertTrue(later.ignoredIncidents.isEmpty, "A new incident in the same region is not ignored")
    }

    func testIgnoreOutlivesAnUpdateThatOnlySoundsResolved() async {
        let manager = StatusManager(session: makeSession(), notifier: Spy(), defaults: freshDefaults())
        let provider = Provider(name: "Feed", baseURL: awsURL.absoluteString, type: .rss)
        manager.providers = [provider]
        func poll(_ update: String) async {
            let xml = "<rss version=\"2.0\"><channel><item><title>Networking errors</title><guid>g1</guid><pubDate>Tue, 15 Sep 2026 03:27:10 GMT</pubDate><description>\(update)</description></item></channel></rss>"
            StubURLProtocol.register(url: awsURL, response: (Data(xml.utf8), 200))
            await manager.poll(provider: provider)
        }
        await poll("We are investigating.")
        manager.ignoreIncident("g1", for: provider.id)
        await poll("Mitigation completed in one region. Others are still affected.")
        await poll("We are investigating the remaining regions.")
        XCTAssertEqual(manager.snapshots[0].overallStatus, .operational)
        XCTAssertEqual(manager.snapshots[0].ignoredIncidents.map(\.id), ["g1"])
    }

    func testAWSIgnoreDoesNotCarryOverOnceItsPostsLeaveTheFeed() throws {
        func shown(_ items: [RSSItem]) -> ProviderSnapshot { page([:], StatusManager.rssIncidents(from: items), rollup: .newestIncident) }
        let june = [awsItem("Service disruption: Increased Error Rates", 200), awsItem("Service disruption: Increased Error Rates", 100)]
        let before = shown(june)
        let ignore = IncidentIgnore(before.activeIncidents[0], in: before)

        // An update keeps the ignore, even once the first posts are dropped.
        let update = awsItem("Service disruption: Increased Error Rates", 300)
        let kept = try XCTUnwrap(ignore.updated(for: shown([update] + june)))
        XCTAssertNotNil(kept.updated(for: shown([update])))
        XCTAssertNil(kept.updated(for: shown([awsItem("Service disruption: Power Loss", 900)])))
    }

    func testAWSUpdateThatMentionsAResolvedPartIsStillOpen() {
        var update = awsItem("Service disruption: Increased Error Rates", 100)
        update.description = "Most errors are resolved. Some instances are still affected."
        XCTAssertEqual(StatusManager.rssIncidents(from: [update]).map(\.hasEnded), [false])
    }

    func testGoogleCloudAndTrimbleUpdatesShareOneIncident() {
        func update(_ id: String, _ title: String) -> RSSItem {
            RSSItem(title: title, description: "", guid: "tag:status.cloud.google.com,2026:feed:\(id)")
        }
        XCTAssertEqual(StatusManager.rssIncidents(from: [update("abc.2", "UPDATE: Networking errors"), update("abc.1", "Networking errors")]).map(\.id),
                       ["tag:status.cloud.google.com,2026:feed:abc"])
        let trimble = ["/744598/1687683", "/744598/1687399", "/744553/1687334"].map { RSSItem(title: $0, description: "", guid: $0) }
        XCTAssertEqual(StatusManager.rssIncidents(from: trimble).map(\.id), ["/744598", "/744553"])
    }

    func testItemsThatShareAGuidButNotATitleStaySeparate() {
        // xAI posts one item per product under one guid.
        let feed = "https://status.x.ai/feed.xml"
        let items = ["[Chat] Degraded", "[iOS] Degraded"].map { RSSItem(title: $0, description: "", guid: "8nlyd6t95xjm") }
        let incidents = StatusManager.rssIncidents(from: items, feed: feed)
        XCTAssertEqual(incidents.map(\.name), ["[Chat] Degraded", "[iOS] Degraded"])
        XCTAssertEqual(incidents.map(\.id), ["8nlyd6t95xjm [Chat]", "8nlyd6t95xjm [iOS]"])
        XCTAssertEqual(StatusManager.rssIncidents(from: [items[0]], feed: feed).map(\.id), ["8nlyd6t95xjm [Chat]"], "An id must not depend on the other items")
    }

    func testOtherFeedsKeepOneIncidentPerItem() {
        let items = [
            RSSItem(title: "Investigating API errors", description: "", guid: "tag:status.example.com,2005:Incident/1"),
            RSSItem(title: "Resolved: login issue", description: "", guid: "tag:status.example.com,2005:Incident/2"),
            RSSItem(title: "No guid item", description: ""),
            RSSItem(title: "No guid item", description: "", guid: "", pubDate: Date(timeIntervalSince1970: 0)),
        ]
        let incidents = StatusManager.rssIncidents(from: items)
        XCTAssertEqual(incidents.map(\.id), ["tag:status.example.com,2005:Incident/1", "tag:status.example.com,2005:Incident/2", "No guid item", "No guid item 1970-01-01T00:00:00Z"])
        XCTAssertEqual(incidents[0].name, "Investigating API errors")
        XCTAssertTrue(incidents[0].updates.isEmpty)
    }

    func testIgnoringBothAWSRegionalEventsClearsAWS() async {
        let manager = StatusManager(session: makeSession(), notifier: Spy(), defaults: freshDefaults())
        let provider = Provider(name: "Amazon Web Services", baseURL: awsURL.absoluteString, type: .rss)
        manager.providers = [provider]
        StubURLProtocol.register(url: awsURL, response: (awsFeed, 200))
        await manager.poll(provider: provider)
        XCTAssertEqual(manager.snapshots[0].overallStatus, .partialOutage)

        manager.ignoreIncident("multipleservices-me-central-1", for: provider.id)
        XCTAssertEqual(manager.snapshots[0].overallStatus, .partialOutage, "me-south-1 is still open")

        manager.ignoreIncident("multipleservices-me-south-1", for: provider.id)
        XCTAssertEqual(manager.snapshots[0].overallStatus, .operational)
    }
}

private extension ProviderSnapshot {
    /// Ignores incidents as they are now.
    func ignoring(_ ids: Set<String>) -> ProviderSnapshot {
        applying(activeIncidents.filter { ids.contains($0.id) }.map { IncidentIgnore($0, in: self) })
    }
}

/// Throwaway: renders of the "it changed" highlight.
@MainActor
final class HighlightShotsTests: XCTestCase {
    private final class HiDPIWindow: NSWindow {
        override var backingScaleFactor: CGFloat { 2 }
    }

    private func setScale(_ layer: CALayer?) {
        guard let layer else { return }
        let old = layer.contents
        layer.contentsScale = 2
        layer.setNeedsDisplay()
        layer.displayIfNeeded()
        if layer.contents == nil { layer.contents = old }
        layer.sublayers?.forEach(setScale)
    }

    private func render<V: View>(_ view: V, _ name: String, to dir: URL) throws {
        UserDefaults.standard.set("WhenScrolling", forKey: "AppleShowScrollBars")
        for (mode, appearance) in [("light", NSAppearance.Name.aqua), ("dark", NSAppearance.Name.darkAqua)] {
            let size = NSSize(width: 420, height: 520)
            let window = HiDPIWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: .borderless,
                                     backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.appearance = NSAppearance(named: appearance)
            window.backgroundColor = .windowBackgroundColor
            let host = NSHostingView(rootView: view)
            host.frame = NSRect(origin: .zero, size: size)
            window.contentView = host
            window.orderFrontRegardless()
            RunLoop.main.run(until: Date().addingTimeInterval(0.6))
            host.layoutSubtreeIfNeeded()
            setScale(host.layer)
            RunLoop.main.run(until: Date().addingTimeInterval(0.3))
            let rep = try XCTUnwrap(NSBitmapImageRep(
                bitmapDataPlanes: nil, pixelsWide: 840, pixelsHigh: 1040, bitsPerSample: 8, samplesPerPixel: 4,
                hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
            rep.size = size
            host.cacheDisplay(in: host.bounds, to: rep)
            let png = try XCTUnwrap(rep.representation(using: .png, properties: [:]))
            try png.write(to: dir.appendingPathComponent("\(name)-\(mode).png"))
            window.close()
        }
    }


    private let now = Date()
    private func inc(_ id: String, _ name: String, _ impact: ComponentStatus, _ status: String, _ body: String, minutes: Double, comps: [String] = []) -> IncidentSnapshot {
        IncidentSnapshot(id: id, name: name, impact: impact, status: status, latestUpdate: body, updatedAt: now.addingTimeInterval(-minutes * 60), componentIds: comps)
    }
    private func detail(_ s: ProviderSnapshot, _ slug: String) -> some View {
        ServiceDetailView(snapshot: s, catalogId: slug, statusPageURL: URL(string: "https://status.example.com"),
                          onIgnoreIncident: { _ in }, onStopIgnoringIncident: { _ in }, onBack: {})
            .frame(width: 420, height: 520).background(Color(nsColor: .windowBackgroundColor))
    }
    private func snap(_ name: String, _ status: ComponentStatus, _ comps: [ComponentSnapshot], _ active: [IncidentSnapshot], error: PollError? = nil) -> ProviderSnapshot {
        ProviderSnapshot(id: UUID(), name: name, overallStatus: status, components: comps, activeIncidents: active, lastUpdated: now.addingTimeInterval(-120), error: error)
    }

    func testHighlight() throws {
        guard let path = ProcessInfo.processInfo.environment["SHOTS_DIR"] else { throw XCTSkip("SHOTS_DIR not set") }
        let dir = URL(fileURLWithPath: path)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        func set(_ ids: Set<String>, flash: Double = 0, label: Bool = false, dot: Bool = false, dash: Bool = false) {
            HighlightProto.ids = ids; HighlightProto.flash = flash; HighlightProto.label = label
            HighlightProto.dot = dot; HighlightProto.dashboardDot = dash
        }
        defer { set([]) }
        set([])
        try render(detail(snap("DNSimple", .underMaintenance, [ComponentSnapshot(id: "0", name: "Production Web", status: .unknown), ComponentSnapshot(id: "1", name: "Sandbox Web", status: .unknown), ComponentSnapshot(id: "2", name: "Registrar", status: .operational), ComponentSnapshot(id: "3", name: "Name Servers", status: .operational), ComponentSnapshot(id: "4", name: "URL Redirector", status: .operational), ComponentSnapshot(id: "5", name: "Zone deployment", status: .operational), ComponentSnapshot(id: "6", name: "Secondary DNS", status: .operational), ComponentSnapshot(id: "7", name: "SSL Certificates", status: .operational), ComponentSnapshot(id: "8", name: "Webhooks", status: .operational), ComponentSnapshot(id: "9", name: "Notifications", status: .operational), ComponentSnapshot(id: "10", name: "Email Forwards", status: .operational)], (0..<5).map { inc("m\($0)", "Scheduled maintenance \($0 + 1)", .underMaintenance, "completed", "The maintenance is complete.", minutes: Double($0 + 1) * 20160) }), "x"), "e-dnsimple-before", to: dir)
        try render(detail(snap("DNSimple", .operational, [ComponentSnapshot(id: "0", name: "Website (Production Web)", status: .operational), ComponentSnapshot(id: "1", name: "API (Production Web)", status: .operational), ComponentSnapshot(id: "2", name: "Sandbox Website (Sandbox Web)", status: .operational), ComponentSnapshot(id: "3", name: "Sandbox API (Sandbox Web)", status: .operational), ComponentSnapshot(id: "4", name: "Registrar", status: .operational), ComponentSnapshot(id: "5", name: "Name Servers", status: .operational), ComponentSnapshot(id: "6", name: "URL Redirector", status: .operational), ComponentSnapshot(id: "7", name: "Zone deployment", status: .operational), ComponentSnapshot(id: "8", name: "Secondary DNS", status: .operational), ComponentSnapshot(id: "9", name: "SSL Certificates", status: .operational), ComponentSnapshot(id: "10", name: "Webhooks", status: .operational), ComponentSnapshot(id: "11", name: "Notifications", status: .operational), ComponentSnapshot(id: "12", name: "Email Forwards", status: .operational)], []), "x"), "e-dnsimple-after", to: dir)

        try render(detail(snap("Olo", .underMaintenance, [ComponentSnapshot(id: "0", name: "Ordering API", status: .operational), ComponentSnapshot(id: "1", name: "Dispatch API", status: .operational), ComponentSnapshot(id: "2", name: "Point of Sale API", status: .operational), ComponentSnapshot(id: "3", name: "Serve", status: .operational), ComponentSnapshot(id: "4", name: "Mobile App Ordering", status: .operational), ComponentSnapshot(id: "5", name: "Olo App", status: .operational), ComponentSnapshot(id: "6", name: "Switchboard", status: .operational), ComponentSnapshot(id: "7", name: "Dashboard", status: .operational), ComponentSnapshot(id: "8", name: "Expo", status: .operational), ComponentSnapshot(id: "9", name: "Scheduler", status: .operational), ComponentSnapshot(id: "10", name: "Reporting", status: .operational), ComponentSnapshot(id: "11", name: "Content Delivery Network", status: .operational), ComponentSnapshot(id: "12", name: "Webhooks", status: .operational), ComponentSnapshot(id: "13", name: "Eighty Sixing", status: .operational), ComponentSnapshot(id: "14", name: "Checkout iFrame", status: .operational), ComponentSnapshot(id: "15", name: "Coupon API", status: .operational), ComponentSnapshot(id: "16", name: "Menu Services", status: .operational), ComponentSnapshot(id: "17", name: "Menu Exports", status: .operational), ComponentSnapshot(id: "18", name: "SMS Delivery", status: .operational), ComponentSnapshot(id: "19", name: "Email Delivery", status: .operational), ComponentSnapshot(id: "20", name: "Olo Accounts", status: .operational), ComponentSnapshot(id: "21", name: "Olo Invoicing", status: .operational), ComponentSnapshot(id: "22", name: "Olo Loyalty", status: .unknown), ComponentSnapshot(id: "23", name: "Olo Pay", status: .unknown), ComponentSnapshot(id: "24", name: "Olo Engage", status: .unknown), ComponentSnapshot(id: "25", name: "Omnivore", status: .unknown), ComponentSnapshot(id: "26", name: "Partners", status: .unknown), ComponentSnapshot(id: "27", name: "Developer Platform", status: .unknown)], (0..<5).map { inc("m\($0)", "Scheduled maintenance \($0 + 1)", .underMaintenance, "completed", "The maintenance is complete.", minutes: Double($0 + 1) * 20160) }), "x"), "e-olo-before", to: dir)
        try render(detail(snap("Olo", .operational, [ComponentSnapshot(id: "0", name: "Ordering API", status: .operational), ComponentSnapshot(id: "1", name: "Dispatch API", status: .operational), ComponentSnapshot(id: "2", name: "Point of Sale API", status: .operational), ComponentSnapshot(id: "3", name: "Serve", status: .operational), ComponentSnapshot(id: "4", name: "Mobile App Ordering", status: .operational), ComponentSnapshot(id: "5", name: "Olo App", status: .operational), ComponentSnapshot(id: "6", name: "Switchboard", status: .operational), ComponentSnapshot(id: "7", name: "Dashboard", status: .operational), ComponentSnapshot(id: "8", name: "Expo", status: .operational), ComponentSnapshot(id: "9", name: "Scheduler", status: .operational), ComponentSnapshot(id: "10", name: "Reporting", status: .operational), ComponentSnapshot(id: "11", name: "Content Delivery Network", status: .operational), ComponentSnapshot(id: "12", name: "Webhooks", status: .operational), ComponentSnapshot(id: "13", name: "Eighty Sixing", status: .operational), ComponentSnapshot(id: "14", name: "Checkout iFrame", status: .operational), ComponentSnapshot(id: "15", name: "Coupon API", status: .operational), ComponentSnapshot(id: "16", name: "Menu Services", status: .operational), ComponentSnapshot(id: "17", name: "Menu Exports", status: .operational), ComponentSnapshot(id: "18", name: "SMS Delivery", status: .operational), ComponentSnapshot(id: "19", name: "Email Delivery", status: .operational), ComponentSnapshot(id: "20", name: "Olo Accounts", status: .operational), ComponentSnapshot(id: "21", name: "Olo Invoicing", status: .operational), ComponentSnapshot(id: "22", name: "Online Ordering Integrations (Olo Loyalty)", status: .operational), ComponentSnapshot(id: "23", name: "CFE (Olo Loyalty)", status: .operational), ComponentSnapshot(id: "24", name: "Loyalty SSO (Olo Loyalty)", status: .operational), ComponentSnapshot(id: "25", name: "Infobip (Olo Loyalty)", status: .operational), ComponentSnapshot(id: "26", name: "POS (Olo Loyalty)", status: .operational), ComponentSnapshot(id: "27", name: "Payment Processing (Olo Pay)", status: .operational), ComponentSnapshot(id: "28", name: "POS Payments (Olo Pay)", status: .operational), ComponentSnapshot(id: "29", name: "Campaigns (Olo Engage)", status: .operational), ComponentSnapshot(id: "30", name: "Automations (Olo Engage)", status: .operational), ComponentSnapshot(id: "31", name: "Email (Olo Engage)", status: .operational), ComponentSnapshot(id: "32", name: "SMS (Olo Engage)", status: .operational), ComponentSnapshot(id: "33", name: "Guest Data Platform (Olo Engage)", status: .operational), ComponentSnapshot(id: "34", name: "Host App (Olo Engage)", status: .operational), ComponentSnapshot(id: "35", name: "Reservations (Olo Engage)", status: .operational), ComponentSnapshot(id: "36", name: "API (Omnivore)", status: .operational), ComponentSnapshot(id: "37", name: "Webhooks (Omnivore)", status: .operational), ComponentSnapshot(id: "38", name: "Control Panel (Omnivore)", status: .operational), ComponentSnapshot(id: "39", name: "Point of Sale Partners (Partners)", status: .operational), ComponentSnapshot(id: "40", name: "Rails Partners (Partners)", status: .operational), ComponentSnapshot(id: "41", name: "Payment Processing Partners (Partners)", status: .operational), ComponentSnapshot(id: "42", name: "Loyalty Partners (Partners)", status: .operational), ComponentSnapshot(id: "43", name: "User Authentication Partners (Partners)", status: .operational), ComponentSnapshot(id: "44", name: "Marketplace Partners (Partners)", status: .operational), ComponentSnapshot(id: "45", name: "Dispatch Partners (Partners)", status: .operational), ComponentSnapshot(id: "46", name: "Developer Portal (Developer Platform)", status: .operational), ComponentSnapshot(id: "47", name: "Sandbox (Developer Platform)", status: .operational)], []), "x"), "e-olo-after", to: dir)
        let central = inc("c", "Service disruption: Increased Error Rates (me-central-1)", .partialOutage, "Partial Outage", "Customers should use other Regions.", minutes: 25)
        let south = inc("s", "Service disruption: Increased Error Rates (me-south-1)", .partialOutage, "Partial Outage", "The Middle East (Bahrain) Region is unavailable.", minutes: 95 * 1440)
        let aws = snap("Amazon Web Services", .partialOutage, [], [central, south])
        let one = detail(aws.ignoring(["c"]), "aws"), all = detail(aws.ignoring(["c", "s"]), "aws")
        try render(one, "0-before", to: dir)
        set(["c"], flash: 0.2)
        try render(one, "a-flash-start", to: dir)
        set(["c"], flash: 0.2, label: true)
        try render(one, "b-label-start", to: dir)
        set(["c"], label: true)
        try render(one, "b-label-after", to: dir)
        try render(all, "b-label-two-ignored", to: dir)
        set(["c"], dot: true)
        try render(one, "c-dot", to: dir)

        let old = inc("old", "Amman data centre offline", .partialOutage, "identified", "Traffic is being rerouted.", minutes: 57600, comps: ["a"])
        let comps = [ComponentSnapshot(id: "a", name: "Amman, Jordan (AMM)", status: .partialOutage),
                     ComponentSnapshot(id: "b", name: "Dashboard", status: .majorOutage), ComponentSnapshot(id: "c", name: "Workers", status: .underMaintenance)]
        let five = [inc("n", "Dashboard login errors", .majorOutage, "investigating", "We are investigating failed logins.", minutes: 15, comps: ["b"]),
                    inc("m", "Scheduled database maintenance in Frankfurt", .underMaintenance, "in_progress", "Maintenance is under way.", minutes: 40, comps: ["c"]),
                    old, inc("p", "Elevated API error rates for customers in Western Europe and the Middle East", .degradedPerformance, "monitoring", "A fix is in place.", minutes: 200)]
        set(["p", "m"], flash: 0.2, label: true)
        try render(detail(snap("Cloudflare", .majorOutage, comps, five).ignoring(["old", "p", "m"]), "cloudflare"), "b-label-full-list", to: dir)

        let suite = "hl-\(UUID().uuidString)"
        let manager = StatusManager(defaults: UserDefaults(suiteName: suite)!)
        var providers: [Provider] = [], snapshots: [ProviderSnapshot] = []
        for (name, slug, status, muted, ignored) in [
            ("Amazon Web Services", "aws", ComponentStatus.operational, false, [central]),
            ("Google Cloud Platform", "gcp", .partialOutage, true, [central]),
            ("Microsoft Azure Active Directory", "azure", .majorOutage, true, [central]),
            ("Cloudflare", "cloudflare", .operational, false, [old]),
            ("GitHub", "github", .operational, false, [])] {
            var p = Provider(name: name, baseURL: "https://status.\(slug).com", catalogEntryId: slug)
            p.isMuted = muted
            providers.append(p)
            var s = ProviderSnapshot(id: p.id, name: name, overallStatus: status, components: [], activeIncidents: [], lastUpdated: now, error: nil)
            s.ignoredIncidents = ignored
            snapshots.append(s)
        }
        manager.providers = providers
        manager.snapshots = snapshots
        manager.recalcWorstStatus()
        set(["c"], dash: true)
        try render(DashboardView().environment(manager).environment(manager.catalogStore), "d-dashboard-dot", to: dir)
        UserDefaults.standard.removePersistentDomain(forName: suite)
    }
}
