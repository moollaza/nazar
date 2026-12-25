import XCTest
@testable import StatusMonitor

@MainActor
final class AWSStatusTests: XCTestCase {
    final class Spy: NotificationServicing {
        struct Call: Equatable {
            let from: ComponentStatus
            let to: ComponentStatus
            let incident: String?
        }
        var calls: [Call] = []
        func notify(providerId: UUID, provider: String, from: ComponentStatus, to: ComponentStatus, incident: String?, recentChangeCount: Int) {
            calls.append(Call(from: from, to: to, incident: incident))
        }
    }

    private let feedURL = URL(string: AWSStatus.feedURL)!
    private let provider = Provider(name: "Amazon Web Services", baseURL: AWSStatus.feedURL, type: .rss)
    private let spy = Spy()
    private let day: TimeInterval = 86_400
    private var clock = ISO8601DateFormatter().date(from: "2026-12-22T12:00:00Z")!
    private var manager: StatusManager!

    override func setUp() {
        super.setUp()
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [StubURLProtocol.self]
        let suite = "aws-\(UUID().uuidString)"
        addTeardownBlock { UserDefaults().removePersistentDomain(forName: suite) }
        manager = StatusManager(session: URLSession(configuration: config), notifier: spy,
                                defaults: UserDefaults(suiteName: suite)!, now: { [unowned self] in self.clock })
        manager.providers = [provider]
    }

    override func tearDown() {
        super.tearDown()
        StubURLProtocol.clearStubs()
    }

    private struct Post {
        let key: String
        let title: String
        var text = "We are investigating."
        let date: Date
    }

    private func poll(_ posts: [Post]) async {
        let format = DateFormatter()
        format.locale = Locale(identifier: "en_US_POSIX")
        format.dateFormat = "EEE, dd MMM yyyy HH:mm:ss Z"
        let items = posts.map {
            "<item><title>\($0.title)</title><pubDate>\(format.string(from: $0.date))</pubDate>"
                + "<guid>https://status.aws.amazon.com/#\($0.key)_\(Int($0.date.timeIntervalSince1970))</guid><description>\($0.text)</description></item>"
        }
        StubURLProtocol.register(url: feedURL, response: (Data("<rss version=\"2.0\"><channel>\(items.joined())</channel></rss>".utf8), 200))
        await manager.poll(provider: provider, force: true)
    }

    private var status: ComponentStatus? { manager.snapshots.first?.overallStatus }
    private var shown: [IncidentSnapshot] { manager.snapshots.first?.activeIncidents ?? [] }

    /// Open since March with no update since September, like me-central-1.
    private var quiet: Post {
        Post(key: "multipleservices-me-central-1", title: "Service disruption: Increased Error Rates", date: clock.addingTimeInterval(-98 * day))
    }

    private func fresh(_ key: String, _ title: String, ago: TimeInterval = 600) -> Post {
        Post(key: key, title: title, date: clock.addingTimeInterval(-ago))
    }

    private var ignored: [String] { manager.snapshots.first?.ignoredIncidents.map(\.id) ?? [] }
    private var autoIgnored: Set<String> { manager.snapshots.first?.autoIgnoredIds ?? [] }

    func testAQuietEventIsIgnoredAndDoesNotCount() async {
        await poll([quiet])
        XCTAssertEqual(status, .operational)
        XCTAssertTrue(shown.isEmpty)
        XCTAssertEqual(ignored, ["multipleservices-me-central-1"])
        XCTAssertEqual(autoIgnored, ["multipleservices-me-central-1"])
        XCTAssertEqual(manager.snapshots.first?.newUpdateIds, [])
    }

    func testStopIgnoringAQuietEventCountsItUntilItEnds() async throws {
        let id = "multipleservices-me-central-1"
        await poll([quiet])
        manager.stopIgnoringIncident(id, for: provider.id)
        XCTAssertEqual(status, .partialOutage)
        XCTAssertEqual(shown.map(\.id), [id])
        XCTAssertTrue(ignored.isEmpty)

        await poll([quiet])
        XCTAssertEqual(status, .partialOutage, "The next poll doesn't ignore it again")
        XCTAssertTrue(spy.calls.isEmpty, "The user brought it back, so it is not news")
        let saved = try JSONDecoder().decode(Provider.self, from: JSONEncoder().encode(manager.providers[0]))
        XCTAssertEqual(saved.countedQuietIncidents.map(\.id), [id])

        await poll([fresh(id, "Resolved: Increased Error Rates", ago: 60), quiet])
        XCTAssertEqual(spy.calls.map(\.to), [.operational])
        XCTAssertEqual(manager.providers[0].countedQuietIncidents, [])
    }

    func testAQuietEventCanBeIgnoredAgain() async {
        let id = "multipleservices-me-central-1"
        await poll([quiet])
        manager.stopIgnoringIncident(id, for: provider.id)
        manager.ignoreIncident(id, for: provider.id)
        await poll([quiet])
        XCTAssertEqual(status, .operational)
        XCTAssertEqual(ignored, [id])
        XCTAssertTrue(autoIgnored.isEmpty, "The user chose this one")

        manager.stopIgnoringIncident(id, for: provider.id)
        await poll([quiet])
        XCTAssertEqual(status, .partialOutage)
        XCTAssertTrue(spy.calls.isEmpty)
    }

    func testAFailedPollDoesNotTurnAQuietEventIntoTheUsersChoice() async {
        await poll([quiet])
        StubURLProtocol.register(url: feedURL, response: (Data(), 500))
        await manager.poll(provider: provider, force: true)
        XCTAssertEqual(ignored, ["multipleservices-me-central-1"])
        XCTAssertEqual(autoIgnored, ["multipleservices-me-central-1"])
    }

    func testCountingAQuietEventDoesNotCarryOverToALaterOneWithItsId() async {
        let id = "multipleservices-me-central-1", old = quiet
        await poll([old])
        manager.stopIgnoringIncident(id, for: provider.id)

        // It ended and another began between two polls.
        let next = [fresh(id, "Service impact: Latency", ago: 60), fresh(id, "Resolved: Increased Error Rates", ago: 7200), old]
        await poll(next)
        clock = clock.addingTimeInterval(AWSStatus.quietPeriod)
        await poll(next)
        XCTAssertEqual(status, .operational)
        XCTAssertEqual(autoIgnored, [id])
    }

    func testACountedQuietEventStillCountsAfterAnUpdateAndAnotherQuietPeriod() async {
        let id = "multipleservices-me-central-1", old = quiet
        await poll([old])
        manager.stopIgnoringIncident(id, for: provider.id)
        let updated = [fresh(id, "Service disruption: Increased Error Rates", ago: 60), old]
        await poll(updated)
        clock = clock.addingTimeInterval(AWSStatus.quietPeriod)
        await poll(updated)
        XCTAssertEqual(status, .partialOutage)
        XCTAssertTrue(spy.calls.isEmpty)
    }

    func testANewEventCountsOverAQuietOneAndAlertsWithItsRegion() async {
        await poll([quiet])
        await poll([fresh("ec2-us-east-1", "Service impact: Increased Error Rates"), quiet])
        XCTAssertEqual(status, .degradedPerformance)
        XCTAssertEqual(spy.calls, [.init(from: .operational, to: .degradedPerformance, incident: "Service impact: Increased Error Rates (us-east-1)")])
    }

    func testAnOlderOpenEventStillCountsUnderANewerMilderOne() async {
        await poll([fresh("s3-eu-west-1", "Service impact: Latency"), fresh("ec2-us-east-1", "Service disruption: Power Loss", ago: 7200)])
        XCTAssertEqual(status, .partialOutage)
    }

    func testANewEventAlertsWhenTheStatusStaysTheSame() async {
        let first = fresh("ec2-us-east-1", "Service disruption: Power Loss")
        await poll([first])
        XCTAssertTrue(spy.calls.isEmpty, "The first poll never alerts")

        let second = fresh("s3-eu-west-1", "Service disruption: Increased Error Rates", ago: 60)
        await poll([second, first])
        XCTAssertEqual(spy.calls, [.init(from: .partialOutage, to: .partialOutage, incident: "Service disruption: Increased Error Rates (eu-west-1)")])

        await poll([fresh("s3-eu-west-1", "Service disruption: Increased Error Rates", ago: 10), second, first])
        XCTAssertEqual(spy.calls.count, 1, "An update to a known event is not new")
    }

    func testFailedPollsDoNotMakeKnownEventsNew() async {
        let open = fresh("ec2-us-east-1", "Service disruption: Power Loss")
        await poll([open])
        StubURLProtocol.register(url: feedURL, response: (Data(), 500))
        await manager.poll(provider: provider, force: true)
        await manager.poll(provider: provider, force: true)
        await poll([open])
        XCTAssertTrue(spy.calls.isEmpty)
    }

    func testALaterEventUnderTheSameKeyIsNew() async {
        let first = fresh("ec2-us-east-1", "Service impact: Launch Failures", ago: 7200)
        let other = fresh("s3-eu-west-1", "Service impact: Latency", ago: 7000)
        await poll([first, other])
        let resolved = fresh("ec2-us-east-1", "Resolved: Launch Failures", ago: 3600)
        await poll([resolved, other, first])
        XCTAssertTrue(spy.calls.isEmpty, "The other event keeps the status where it was")
        await poll([fresh("ec2-us-east-1", "Service impact: Power Loss", ago: 60), resolved, other, first])
        XCTAssertEqual(spy.calls.map(\.incident), ["Service impact: Power Loss (us-east-1)"])
    }

    func testAnIgnoredEventDoesNotAlertAndTheRestStillCount() async {
        let first = fresh("ec2-us-east-1", "Service disruption: Power Loss")
        await poll([first])
        manager.ignoreIncident("ec2-us-east-1", for: provider.id)
        XCTAssertEqual(status, .operational)
        await poll([first])
        XCTAssertTrue(spy.calls.isEmpty)

        manager.stopIgnoringIncident("ec2-us-east-1", for: provider.id)
        await poll([first])
        XCTAssertEqual(status, .partialOutage)
        XCTAssertTrue(spy.calls.isEmpty, "The user brought it back, so it is not news")
    }

    func testGoingQuietIsNotARecovery() async {
        let open = fresh("ec2-us-east-1", "Service disruption: Power Loss")
        await poll([open])
        clock = open.date.addingTimeInterval(AWSStatus.quietPeriod + 60)
        await poll([open])
        XCTAssertEqual(status, .operational)
        XCTAssertTrue(spy.calls.isEmpty)
        XCTAssertNil(manager.recentRecovery(for: provider.id))
    }

    func testAnUpdateToAQuietEventCountsAndAlertsAgain() async {
        await poll([quiet])
        await poll([fresh("multipleservices-me-central-1", "Service disruption: Increased Error Rates"), quiet])
        XCTAssertEqual(status, .partialOutage)
        XCTAssertEqual(spy.calls.map(\.incident), ["Service disruption: Increased Error Rates (me-central-1)"])
    }

    func testAResolvedEventAnnouncesTheRecovery() async {
        let open = fresh("ec2-us-east-1", "Service impact: Launch Failures", ago: 3600)
        await poll([open, quiet])
        await poll([fresh("ec2-us-east-1", "Resolved: Launch Failures", ago: 60), open, quiet])
        XCTAssertEqual(spy.calls, [.init(from: .degradedPerformance, to: .operational, incident: "Resolved: Launch Failures (us-east-1)")])
        await poll([quiet])
        XCTAssertEqual(spy.calls.count, 1)
    }

    func testARecoveryIsNotNamedAfterAQuietEvent() async {
        await poll([fresh("ec2-us-east-1", "Service impact: Launch Failures"), quiet])
        await poll([quiet])
        XCTAssertEqual(spy.calls, [.init(from: .degradedPerformance, to: .operational, incident: nil)])
    }

    func testTheTitleSetsTheLevelNotTheText() async {
        var open = fresh("ec2-us-east-1", "Service impact: Increased Error Rates")
        open.text = "A power outage caused this. It is resolved for most customers."
        await poll([open])
        XCTAssertEqual(status, .degradedPerformance)
        XCTAssertEqual(AWSStatus.status(ofTitle: "Service degradation: Increased Error Rates"), .degradedPerformance)
        XCTAssertEqual(AWSStatus.status(ofTitle: "Service is operating normally: Increased Error Rates"), .operational)
    }

    func testAnEventPastThePanelsLimitIsNotNewWhenItMovesUp() async {
        let open = (1...6).map { fresh("ec2-us-east-\($0)", "Service disruption: Power Loss", ago: TimeInterval($0 * 600)) }
        await poll(open)
        XCTAssertEqual(shown.count, ProviderSnapshot.incidentLimit)
        let updated = [fresh("ec2-us-east-6", "Service disruption: Power Loss", ago: 60)] + open
        await poll(updated)
        await poll([fresh("ec2-us-east-1", "Resolved: Power Loss", ago: 30)] + updated)
        XCTAssertTrue(spy.calls.isEmpty)
    }

    func testACountedQuietEventStaysListedPastThePanelsLimit() async {
        let open = (1...5).map { fresh("ec2-us-east-\($0)", "Service disruption: Power Loss", ago: TimeInterval($0 * 600)) } + [quiet]
        await poll(open)
        manager.stopIgnoringIncident("multipleservices-me-central-1", for: provider.id)
        XCTAssertEqual(shown.count, ProviderSnapshot.incidentLimit + 1)
        XCTAssertEqual(shown.last?.id, "multipleservices-me-central-1", "So it can be ignored again")
    }

    func testTheWorstEventIsListedFirst() async {
        let mild = (1...5).map { fresh("ec2-us-east-\($0)", "Service impact: Latency", ago: TimeInterval($0 * 60)) }
        await poll(mild + [fresh("s3-eu-west-1", "Service disruption: Power Loss", ago: 7200)])
        XCTAssertEqual(status, .partialOutage)
        XCTAssertEqual(shown.prefix(3).map(\.id), ["s3-eu-west-1", "ec2-us-east-1", "ec2-us-east-2"])
    }

    func testAnIgnoredEventStaysIgnoredWhenItIsUpdatedAfterGoingQuiet() async {
        let open = fresh("ec2-us-east-1", "Service disruption: Power Loss")
        await poll([open])
        manager.ignoreIncident("ec2-us-east-1", for: provider.id)
        clock = open.date.addingTimeInterval(AWSStatus.quietPeriod + 60)
        await poll([open])
        XCTAssertEqual(ignored, ["ec2-us-east-1"])
        XCTAssertTrue(autoIgnored.isEmpty, "The user chose this one")
        await poll([fresh("ec2-us-east-1", "Service disruption: Power Loss", ago: 30), open])
        XCTAssertEqual(ignored, ["ec2-us-east-1"])
        XCTAssertEqual(status, .operational)
        XCTAssertTrue(spy.calls.isEmpty)
    }

    func testARecoveryIsAnnouncedWhenAnotherEventGoesQuietInTheSamePoll() async {
        let old = fresh("ec2-us-east-1", "Service impact: Power Loss")
        clock = old.date.addingTimeInterval(AWSStatus.quietPeriod - 60)
        let other = fresh("s3-eu-west-1", "Service impact: Latency", ago: 3600)
        await poll([other, old])
        clock = old.date.addingTimeInterval(AWSStatus.quietPeriod + 60)
        await poll([fresh("s3-eu-west-1", "Resolved: Latency", ago: 30), other, old])
        XCTAssertEqual(spy.calls, [.init(from: .degradedPerformance, to: .operational, incident: "Resolved: Latency (eu-west-1)")])
        XCTAssertNotNil(manager.recentRecovery(for: provider.id))
    }

    func testABetterStatusIsAnnouncedOnlyWhenTheWorstEventImproved() async {
        let old = fresh("ec2-us-east-1", "Service impact: Power Loss")
        clock = old.date.addingTimeInterval(AWSStatus.quietPeriod - 60)
        let worse = fresh("s3-eu-west-1", "Service disruption: Latency", ago: 3600)
        await poll([worse, old])
        clock = old.date.addingTimeInterval(AWSStatus.quietPeriod + 60)
        await poll([fresh("s3-eu-west-1", "Service impact: Latency", ago: 30), worse, old])
        XCTAssertEqual(spy.calls.map(\.to), [.degradedPerformance], "The other event going quiet doesn't hide it")
    }

    func testAMildRecoveryDoesNotAnnounceTheWorstEventGoingQuiet() async {
        let old = fresh("ec2-us-east-1", "Service disruption: Power Loss")
        clock = old.date.addingTimeInterval(AWSStatus.quietPeriod - 60)
        let mild = fresh("s3-eu-west-1", "Service impact: Latency", ago: 3600)
        await poll([mild, old])
        clock = old.date.addingTimeInterval(AWSStatus.quietPeriod + 60)
        await poll([fresh("s3-eu-west-1", "Resolved: Latency", ago: 30), mild, old])
        XCTAssertEqual(status, .operational)
        XCTAssertTrue(spy.calls.isEmpty)
    }

    #if DEBUG
    func testASimulatedStatusDoesNotMakeKnownEventsNew() async {
        let open = fresh("ec2-us-east-1", "Service impact: Power Loss")
        await poll([open])
        manager.simulate(.degradedPerformance, for: provider.id)
        await poll([open])
        XCTAssertTrue(spy.calls.isEmpty)
    }
    #endif

    func testSeveralNewEventsInOnePollAreCounted() async {
        await poll([quiet])
        await poll([fresh("ec2-us-east-1", "Service impact: Power Loss"), fresh("s3-eu-west-1", "Service impact: Latency", ago: 700), quiet])
        XCTAssertEqual(spy.calls.map(\.incident), ["Service impact: Power Loss (us-east-1) (+1 more)"])
    }

    // MARK: - History

    private func history(_ events: String, encoding: String.Encoding = .utf16) throws -> [IncidentInterval] {
        let data = try XCTUnwrap("{\"ec2-us-east-1\": [\(events)], \"rds-us-east-1\": [\(events)]}".data(using: encoding))
        return try HistoryFeed.aws.intervals(from: data, now: clock)
    }

    private func event(_ summary: String, _ updates: [(status: String, date: Date)]) -> String {
        let log = updates.map { #"{"status": "\#($0.status)", "timestamp": \#(Int($0.date.timeIntervalSince1970)), "summary": "", "message": ""}"# }
        return #"{"arn": "arn:aws:health:us-east-1::event/1", "date": "1", "status": "1", "summary": "\#(summary)", "event_log": [\#(log.joined(separator: ","))]}"#
    }

    func testHistoryListsAnEventOnceAndEndsItAtItsLastUpdate() throws {
        let start = clock.addingTimeInterval(-5 * day), end = clock.addingTimeInterval(-4 * day)
        let resolved = event("[RESOLVED] Increased Error Rates", [("1", start), ("3", start.addingTimeInterval(60)), ("0", end)])
        for encoding in [String.Encoding.utf16, .utf8] {
            XCTAssertEqual(try history(resolved, encoding: encoding), [IncidentInterval(start: start, end: end, severity: .major)])
        }
    }

    func testHistoryKeepsAnEventPostedAfterTheFact() throws {
        let posted = clock.addingTimeInterval(-3 * day)
        let intervals = try history(event("[RESOLVED] Network Connectivity", [("1", posted)]))
        XCTAssertEqual(ServiceHistory(intervals: intervals, now: clock).days.filter { $0 == .minor }.count, 1)
    }

    func testHistoryAppliesTheQuietPeriod() throws {
        let march = clock.addingTimeInterval(-290 * day), recent = clock.addingTimeInterval(-3 * day)
        XCTAssertEqual(try history(event("Region Availability", [("3", march)])),
                       [IncidentInterval(start: march, end: march.addingTimeInterval(AWSStatus.quietPeriod), severity: .major)])

        // A new update colours the days since, not the months between.
        XCTAssertEqual(try history(event("Region Availability", [("3", march), ("2", recent)])).last,
                       IncidentInterval(start: recent, end: nil, severity: .minor))
    }

    func testClosingAQuietEventIsNotAnIssue() throws {
        let march = clock.addingTimeInterval(-98 * day), closed = clock.addingTimeInterval(-2 * day)
        let intervals = try history(event("[RESOLVED] Region Availability", [("3", march), ("0", closed)]))
        XCTAssertEqual(ServiceHistory(intervals: intervals, now: clock).issueCount, 0)
    }

    func testHistoryWithAnotherShapeFails() {
        XCTAssertThrowsError(try HistoryFeed.aws.intervals(from: Data(#"{"events": {"a": 1}}"#.utf8), now: clock))
    }
}
