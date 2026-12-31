import XCTest
@testable import StatusMonitor

/// Entries for one AWS area, the services list in their detail view, and
/// alerts when several of them show the same event.
@MainActor
final class AWSAreaTests: XCTestCase {
    private final class Spy: NotificationServicing {
        struct Call: Equatable {
            var id: UUID
            var provider: String
            var from: ComponentStatus
            var to: ComponentStatus
            var incident: String?
        }
        var calls: [Call] = []
        func notify(providerId: UUID, provider: String, from: ComponentStatus, to: ComponentStatus, incident: String?, recentChangeCount: Int) {
            calls.append(Call(id: providerId, provider: provider, from: from, to: to, incident: incident))
        }
    }

    private struct Post {
        let key: String
        let title: String
        let minutesAgo: Double
    }

    private let spy = Spy()
    private var clock = ISO8601DateFormatter().date(from: "2026-12-22T12:00:00Z")!
    private var manager: StatusManager!

    override func setUp() {
        super.setUp()
        manager = makeManager()
    }

    private func makeManager() -> StatusManager {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [StubURLProtocol.self]
        let suite = "aws-area-\(UUID().uuidString)"
        addTeardownBlock { UserDefaults().removePersistentDomain(forName: suite) }
        return StatusManager(session: URLSession(configuration: config), catalogStore: CatalogStore(bundled: .bundled, cacheURL: nil),
                             notifier: spy, defaults: UserDefaults(suiteName: suite)!, now: { [unowned self] in self.clock })
    }

    override func tearDown() {
        super.tearDown()
        StubURLProtocol.clearStubs()
    }

    private func entry(_ id: String) -> CatalogEntry { Catalog.bundled.entries.first { $0.id == id }! }

    private func watch(_ ids: String...) { manager.providers = ids.map { Provider(from: entry($0)) } }

    private func publish(_ posts: [Post]) {
        let format = DateFormatter()
        format.locale = Locale(identifier: "en_US_POSIX")
        format.dateFormat = "EEE, dd MMM yyyy HH:mm:ss Z"
        let items = posts.sorted { $0.minutesAgo < $1.minutesAgo }.map { post in
            let date = clock.addingTimeInterval(-post.minutesAgo * 60)
            return "<item><title>\(post.title)</title><pubDate>\(format.string(from: date))</pubDate>"
                + "<guid>https://status.aws.amazon.com/#\(post.key)_\(Int(date.timeIntervalSince1970))</guid><description>Text.</description></item>"
        }
        StubURLProtocol.register(url: URL(string: AWSStatus.feedURL)!, response: (Data("<rss version=\"2.0\"><channel>\(items.joined())</channel></rss>".utf8), 200))
    }

    private func poll(_ posts: [Post]) async {
        publish(posts)
        for provider in manager.providers { await manager.poll(provider: provider, force: true) }
    }

    private func snapshot(_ id: String) -> ProviderSnapshot? {
        manager.providers.first { $0.catalogEntryId == id }.flatMap { provider in manager.snapshots.first { $0.id == provider.id } }
    }

    private let virginia = Post(key: "ec2-us-east-1", title: "Service impact: Increased Error Rates", minutesAgo: 30)
    private let front = Post(key: "cloudfront", title: "Service disruption: Increased Error Rates", minutesAgo: 20)
    private let bahrain = Post(key: "multipleservices-me-south-1", title: "Service disruption: Power Loss", minutesAgo: 40)

    // MARK: - Areas

    func testEveryAreaHasACatalogEntryThatReadsTheFeed() {
        for area in AWSArea.allCases {
            let provider = Provider(from: entry("aws-\(area.rawValue.lowercased())"))
            XCTAssertEqual(provider.awsScope, .area(area))
            XCTAssertEqual(provider.apiURL?.absoluteString, AWSStatus.feedURL)
            XCTAssertEqual(provider.externalURL?.absoluteString, AWSStatus.pageURL)
            XCTAssertFalse(AWSScope.area(area).regions.isEmpty)
        }
        let all = Provider(from: entry("aws"))
        XCTAssertEqual(all.type, .rss, "Older versions of the app read this entry")
        XCTAssertEqual(all.awsScope, .everywhere)
        XCTAssertEqual(all.externalURL?.absoluteString, AWSStatus.pageURL)
        XCTAssertFalse(Provider(name: "X", baseURL: AWSStatus.pageURL, type: .aws, componentIds: ["XX"]).hasValidURL)
        XCTAssertNil(Provider(name: "X", baseURL: "https://example.com/feed", type: .rss).awsScope)
    }

    func testEveryNamedRegionIsInAnArea() {
        for code in AWSRegion.names.keys { XCTAssertNotNil(AWSRegion(code: code).area, code) }
        XCTAssertTrue(AWSScope.area(.europe).includes(AWSRegion(code: "nz-north-1")), "Better to show a new place twice than not at all")
    }

    func testAnAreaShowsOnlyItsOwnAndGlobalEvents() async {
        watch("aws-na", "aws-eu", "aws-me", "aws-gc", "aws-sa")
        await poll([virginia, bahrain])
        XCTAssertEqual(snapshot("aws-na")?.activeIncidents.map(\.id), ["ec2-us-east-1"])
        XCTAssertEqual(snapshot("aws-na")?.overallStatus, .degradedPerformance)
        XCTAssertEqual(snapshot("aws-me")?.activeIncidents.map(\.id), ["multipleservices-me-south-1"])
        XCTAssertEqual(snapshot("aws-eu")?.overallStatus, .operational)

        await poll([front, virginia, bahrain])
        XCTAssertEqual(snapshot("aws-eu")?.activeIncidents.map(\.id), ["cloudfront"])
        XCTAssertEqual(snapshot("aws-gc")?.activeIncidents.map(\.id), [], "AWS lists no global services for GovCloud")
    }

    func testRowsNameTheRegion() async {
        watch("aws-na", "aws-gc", "aws")
        func places(_ id: String) -> [String] {
            let provider = manager.providers.first { $0.catalogEntryId == id }!
            return provider.awsScope!.places(of: snapshot(id)!.activeIncidents)
        }
        await poll([])
        XCTAssertEqual(places("aws-na"), [])
        let gov = Post(key: "ec2-us-gov-west-1", title: "Service impact: Latency", minutesAgo: 5)
        await poll([virginia, gov])
        XCTAssertEqual(places("aws-na"), ["N. Virginia"])
        XCTAssertEqual(places("aws-gc"), ["US-West"])
        XCTAssertEqual(places("aws"), ["2 regions"])
        await poll([virginia, front])
        XCTAssertEqual(places("aws-na"), ["Global, N. Virginia", "Global, 1 region", "Global +1"])
        await poll([front])
        XCTAssertEqual(places("aws-na"), ["Global"])
    }

    func testHistoryHasOnlyTheAreasEvents() throws {
        func event(_ arn: String, day: Double) -> String {
            #"[{"arn": "\#(arn)", "summary": "[RESOLVED] X", "event_log": [{"status": "3", "timestamp": \#(clock.timeIntervalSince1970 - day * 86_400)}]}]"#
        }
        let data = Data(#"{"ec2-us-east-1": \#(event("a", day: 1)), "s3-eu-west-1": \#(event("b", day: 2)), "cloudfront": \#(event("c", day: 3))}"#.utf8)
        func count(_ scope: AWSScope) throws -> Int { try HistoryFeed.aws(scope).intervals(from: data, now: clock).count }
        XCTAssertEqual(try count(.everywhere), 3)
        XCTAssertEqual(try count(.area(.northAmerica)), 2)
        XCTAssertEqual(try count(.area(.africa)), 1)
        XCTAssertEqual(try count(.area(.govCloud)), 0)
    }

    // MARK: - Alerts

    func testAGlobalEventSendsOneAlertForItsStartItsChangeAndItsEnd() async {
        watch("aws-na", "aws-eu", "aws-me")
        await poll([])
        let mild = Post(key: "cloudfront", title: "Service impact: Increased Error Rates", minutesAgo: 25)
        await poll([mild])
        let first = manager.providers[0].id
        XCTAssertEqual(spy.calls, [.init(id: first, provider: "AWS", from: .operational, to: .degradedPerformance, incident: "Cloudfront: Increased Error Rates")])
        XCTAssertEqual(manager.snapshots.map(\.overallStatus), Array(repeating: .degradedPerformance, count: 3), "Every row still shows it")

        await poll([front, mild])
        XCTAssertEqual(spy.calls.map(\.to), [.degradedPerformance, .partialOutage])

        // Another area sees the end first. Its alert replaces the one that is up.
        publish([Post(key: "cloudfront", title: "Service is operating normally: Increased Error Rates", minutesAgo: 2), front, mild])
        for provider in manager.providers.reversed() { await manager.poll(provider: provider, force: true) }
        XCTAssertEqual(spy.calls.map(\.to), [.degradedPerformance, .partialOutage, .operational])
        XCTAssertEqual(Set(spy.calls.map(\.id)), [first])
    }

    func testALaterEventWithTheSameKeyAlertsAgain() async {
        watch("aws-na", "aws-eu")
        await poll([])
        let end = Post(key: "cloudfront", title: "Service is operating normally: X", minutesAgo: 10)
        await poll([front])
        await poll([end, front])
        await poll([Post(key: "cloudfront", title: "Service disruption: Power Loss", minutesAgo: 1), end, front])
        XCTAssertEqual(spy.calls.map(\.to), [.partialOutage, .operational, .partialOutage])
    }

    func testRegionalEventsAlertInTheirOwnArea() async {
        watch("aws-na", "aws-eu")
        await poll([])
        await poll([virginia])
        XCTAssertEqual(spy.calls.map(\.provider), ["AWS North America"])
        XCTAssertEqual(spy.calls.map(\.incident), ["EC2 in N. Virginia: Increased Error Rates"])
        await poll([front, virginia])
        XCTAssertEqual(spy.calls.count, 2, "Both areas list CloudFront, and only one alert says so")
    }

    func testARegionalChangeStillAlertsWhileAGlobalEventIsOpen() async {
        watch("aws-eu", "aws-na")
        await poll([])
        let mild = Post(key: "cloudfront", title: "Service impact: Latency", minutesAgo: 25)
        let outage = Post(key: "ec2-us-east-1", title: "Service disruption: Power Loss", minutesAgo: 20)
        await poll([mild])
        await poll([outage, mild])
        await poll([Post(key: "ec2-us-east-1", title: "Service is operating normally: Power Loss", minutesAgo: 1), outage, mild])
        XCTAssertEqual(spy.calls.map(\.provider), ["AWS", "AWS North America", "AWS North America"])
        XCTAssertEqual(spy.calls.last?.to, .degradedPerformance)
    }

    func testAnAlertNamesWhatAnotherAreaDidNotSay() async {
        watch("aws-eu", "aws-na")
        await poll([])
        await poll([front, virginia])
        XCTAssertEqual(spy.calls.map(\.incident), ["Cloudfront: Increased Error Rates", "EC2 in N. Virginia: Increased Error Rates"])
        XCTAssertEqual(spy.calls.map(\.provider), ["AWS", "AWS North America"])
    }

    func testAMutedAreaDoesNotSpeakForTheOthers() async {
        watch("aws-na", "aws-eu")
        manager.providers[0].isMuted = true
        await poll([])
        await poll([front])
        XCTAssertEqual(spy.calls.map(\.provider), ["AWS Europe"], "It is the only one that alerts")
    }

    /// The status each alert moves to, polling every area after each post.
    private func alerts(watching ids: [String], _ feeds: [[Post]]) async -> [ComponentStatus] {
        spy.calls = []
        manager = makeManager()
        manager.providers = ids.map { Provider(from: entry($0)) }
        await poll([])
        for feed in feeds { await poll(feed) }
        return spy.calls.map(\.to)
    }

    private func post(_ key: String, _ level: String, minutesAgo: Double) -> Post {
        Post(key: key, title: "\(level): Latency", minutesAgo: minutesAgo)
    }

    func testAnEventThatEndsAndStartsAgainBetweenPollsAlertsOnce() async {
        let old = post("cloudfront", "Service disruption", minutesAgo: 300), end = post("cloudfront", "Resolved", minutesAgo: 200)
        let new = post("cloudfront", "Service disruption", minutesAgo: 5)
        let calls = await alerts(watching: ["aws-na", "aws-eu", "aws-me"], [[old], [new, end, old]])
        XCTAssertEqual(calls, [.partialOutage, .partialOutage])
    }

    func testAnOldAlertDoesNotSilenceTheSameLevelLater() async {
        // CloudFront gets better while EC2 keeps the status down, so nothing
        // says so. Then it gets worse again.
        let front = post("cloudfront", "Service disruption", minutesAgo: 60), ec2 = post("ec2-us-east-1", "Service disruption", minutesAgo: 50)
        let better = post("cloudfront", "Service impact", minutesAgo: 40), ended = post("ec2-us-east-1", "Resolved", minutesAgo: 30)
        let worse = post("cloudfront", "Service disruption", minutesAgo: 20)
        let feeds = [[front], [ec2, front], [better, ec2, front], [ended, better, ec2, front], [worse, ended, better, ec2, front]]
        for ids in [["aws"], ["aws-na"], ["aws-na", "aws-gc"]] {
            let calls = await alerts(watching: ids, feeds)
            XCTAssertEqual(calls, [.partialOutage, .partialOutage, .degradedPerformance, .partialOutage], "\(ids)")
        }
    }

    func testAnAlertAboutARegionDoesNotSilenceTheGlobalEventBesideIt() async {
        watch("aws-na", "aws-eu", "aws-sa")
        await poll([])
        let mild = post("cloudfront", "Service impact", minutesAgo: 30), ec2 = post("ec2-us-east-1", "Service disruption", minutesAgo: 29)
        await poll([ec2, mild])
        XCTAssertEqual(spy.calls.map(\.provider), ["AWS North America", "AWS Europe"])
        XCTAssertEqual(spy.calls.map(\.incident), ["EC2 in N. Virginia: Latency (+1 more)", "Cloudfront: Latency"])
        spy.calls = []
        await poll([post("ec2-us-east-1", "Resolved", minutesAgo: 1), post("cloudfront", "Resolved", minutesAgo: 2), ec2, mild])
        XCTAssertEqual(spy.calls.map(\.to), [.operational, .operational], "Europe hears that it is over")
        XCTAssertEqual(Set(spy.calls.map(\.incident)), ["EC2 in N. Virginia: Latency", "Cloudfront: Latency"])
    }

    func testAnAlertSaysAWSOnlyWhenNoAreaHasItsOwnProblem() async {
        watch("aws-eu", "aws-na")
        await poll([])
        let ec2 = post("ec2-us-east-1", "Service disruption", minutesAgo: 60)
        await poll([ec2])
        await poll([post("cloudfront", "Service impact", minutesAgo: 5), ec2])
        XCTAssertEqual(spy.calls.map(\.provider), ["AWS North America", "AWS Europe"])
    }

    func testAnEasingRegionDoesNotRepeatAGlobalEvent() async {
        watch("aws-eu", "aws-na")
        await poll([])
        let ec2 = post("ec2-us-east-1", "Service disruption", minutesAgo: 60)
        await poll([ec2])
        spy.calls = []
        await poll([post("cloudfront", "Service disruption", minutesAgo: 5), post("ec2-us-east-1", "Service impact", minutesAgo: 6), ec2])
        XCTAssertEqual(spy.calls.map(\.incident), ["Cloudfront: Latency"])
    }

    func testAGlobalEventIsNamedOnceWhateverTheRegionsDo() async {
        let ec2 = post("ec2-us-east-1", "Service disruption", minutesAgo: 60), old = post("cloudfront", "Service impact", minutesAgo: 50)
        let new = post("cloudfront", "Service impact", minutesAgo: 5)
        let feeds = [
            "EC2 eases as CloudFront starts": [[ec2], [new, post("ec2-us-east-1", "Service impact", minutesAgo: 6), ec2]],
            "EC2 ends as CloudFront starts": [[ec2], [new, post("ec2-us-east-1", "Resolved", minutesAgo: 6), ec2]],
            "Both end": [[ec2, old], [post("cloudfront", "Resolved", minutesAgo: 1), post("ec2-us-east-1", "Resolved", minutesAgo: 2), old, ec2]],
        ]
        for (name, feeds) in feeds {
            for ids in [["aws-na", "aws-eu"], ["aws-eu", "aws-na"]] {
                _ = await alerts(watching: ids, Array(feeds.dropLast()))
                spy.calls = []
                await poll(feeds.last!)
                XCTAssertEqual(spy.calls.filter { $0.incident?.hasPrefix("Cloudfront") == true }.count, 1, "\(name), \(ids)")
            }
        }
    }

    func testAnAlertNamesTheEventThatGotWorse() async {
        let ec2 = post("ec2-us-east-1", "Service impact", minutesAgo: 60), front = post("cloudfront", "Service impact", minutesAgo: 50)
        let feed = [post("route53", "Service impact", minutesAgo: 3), post("cloudfront", "Service disruption", minutesAgo: 2), front, ec2]
        _ = await alerts(watching: ["aws-na", "aws-eu", "aws-sa"], [[ec2, front]])
        spy.calls = []
        await poll(feed)
        XCTAssertEqual(spy.calls.map(\.incident), ["Cloudfront: Latency (+1 more)", "Route53: Latency"])
        _ = await alerts(watching: ["aws-eu", "aws-na"], [[ec2, front]])
        spy.calls = []
        await poll(feed)
        XCTAssertEqual(spy.calls.map(\.incident), ["Cloudfront: Latency (+1 more)"])
    }

    func testAnEventInAnUnknownPlaceAlertsOnce() async {
        let calls = await alerts(watching: ["aws-na", "aws-eu"], [[post("ec2-nz-north-1", "Service disruption", minutesAgo: 5)]])
        XCTAssertEqual(calls, [.partialOutage])
    }

    func testAnUpdateToAQuietGlobalEventAlertsAgainOnce() async {
        watch("aws-na", "aws-eu")
        await poll([])
        await poll([post("cloudfront", "Service impact", minutesAgo: 1)])
        clock += 15 * 86_400
        let old = post("cloudfront", "Service impact", minutesAgo: 1 + 15 * 1440)
        await poll([old])
        XCTAssertEqual(spy.calls.count, 1, "Going quiet is no news")
        await poll([post("cloudfront", "Service impact", minutesAgo: 1), old])
        XCTAssertEqual(spy.calls.map(\.to), [.degradedPerformance, .degradedPerformance])
    }

    func testTheEndOfAGlobalEventDoesNotSayThatAWSIsBackWhileARegionIsDown() async {
        let front = post("cloudfront", "Service disruption", minutesAgo: 60), ec2 = post("ec2-us-east-1", "Service impact", minutesAgo: 50)
        let end = post("cloudfront", "Resolved", minutesAgo: 5)
        for ids in [["aws-na", "aws-eu", "aws-sa"], ["aws-eu", "aws-sa", "aws-na"]] {
            _ = await alerts(watching: ids, [[front], [ec2, front]])
            spy.calls = []
            await poll([end, ec2, front])
            let northAmerica = manager.providers.first { $0.catalogEntryId == "aws-na" }!.id
            XCTAssertEqual(Set(spy.calls.map(\.provider)), ["AWS North America", "AWS Europe"])
            XCTAssertEqual(spy.calls.count, 2, "South America doesn't repeat Europe")
            XCTAssertEqual(spy.calls.first { $0.id == northAmerica }?.to, .degradedPerformance)
            XCTAssertEqual(spy.calls.first { $0.id != northAmerica }?.to, .operational)
        }
    }

    // MARK: - Ignoring

    func testIgnoringAnEventThatAnotherAreaKnowsOnlyAtAMilderLevel() async {
        watch("aws-na", "aws-eu")
        let mild = post("cloudfront", "Service impact", minutesAgo: 30)
        await poll([mild])
        publish([post("cloudfront", "Service disruption", minutesAgo: 5), mild])
        await manager.poll(provider: manager.providers[0], force: true)
        manager.ignoreIncident("cloudfront", for: manager.providers[0].id)
        await manager.poll(provider: manager.providers[1], force: true)
        XCTAssertEqual(manager.snapshots.map(\.overallStatus), [.operational, .operational])
    }

    func testAnAreaThatListsAnIgnoredGlobalEventLaterIgnoresItToo() async {
        watch("aws-na", "aws-eu")
        await poll([])
        publish([front])
        await manager.poll(provider: manager.providers[0], force: true)
        manager.ignoreIncident("cloudfront", for: manager.providers[0].id)
        await manager.poll(provider: manager.providers[1], force: true)
        XCTAssertEqual(snapshot("aws-eu")?.overallStatus, .operational)

        manager.addProvider(Provider(from: entry("aws-sa")))
        await poll([front])
        XCTAssertEqual(snapshot("aws-sa")?.ignoredIncidents.map(\.id), ["cloudfront"])
        XCTAssertEqual(spy.calls.count, 1, "Only the alert from before it was ignored")

        manager.stopIgnoringIncident("cloudfront", for: manager.providers[2].id)
        await poll([front])
        XCTAssertEqual(manager.snapshots.map(\.overallStatus), Array(repeating: .partialOutage, count: 3), "It stays counted")
    }

    func testAnIgnoredGlobalEventThatGotWorseCountsInEveryArea() async {
        watch("aws-na", "aws-eu")
        await poll([])
        let mild = post("cloudfront", "Service impact", minutesAgo: 100), severe = post("cloudfront", "Service disruption", minutesAgo: 80)
        let eased = post("cloudfront", "Service impact", minutesAgo: 60)
        await poll([mild])
        manager.ignoreIncident("cloudfront", for: manager.providers[0].id)
        publish([severe, mild])
        await manager.poll(provider: manager.providers[0], force: true)
        // Europe was never polled while it was worse.
        await poll([eased, severe, mild])
        spy.calls = []
        publish([post("cloudfront", "Service impact", minutesAgo: 40), eased, severe, mild])
        for provider in manager.providers.reversed() { await manager.poll(provider: provider, force: true) }
        XCTAssertEqual(manager.snapshots.map(\.overallStatus), [.degradedPerformance, .degradedPerformance])
        XCTAssertEqual(spy.calls, [])
    }

    func testANewAreaTakesTheIgnoreThatStillHolds() async {
        watch("aws-eu", "aws-na")
        let mild = post("cloudfront", "Service impact", minutesAgo: 30)
        await poll([mild])
        publish([post("cloudfront", "Service disruption", minutesAgo: 5), mild])
        await manager.poll(provider: manager.providers[1], force: true)
        manager.ignoreIncident("cloudfront", for: manager.providers[1].id)
        manager.providers.append(Provider(from: entry("aws-sa")))
        for provider in manager.providers.reversed() { await manager.poll(provider: provider, force: true) }
        XCTAssertEqual(manager.snapshots.map(\.overallStatus), [.operational, .operational, .operational])
        XCTAssertEqual(manager.providers.map(\.incidentIgnores.count), [1, 1, 1])
    }

    func testUndoKeepsAGlobalEventThatTheOtherAreasStoppedIgnoring() async {
        watch("aws-na", "aws-eu")
        await poll([virginia, front])
        let us = manager.providers[0], eu = manager.providers[1]
        manager.ignoreIncident("ec2-us-east-1", for: us.id)
        manager.ignoreIncident("cloudfront", for: us.id)

        manager.removeForUndo(us)
        manager.stopIgnoringIncident("cloudfront", for: eu.id)
        manager.undoRemoving(us.id)
        await poll([virginia, front])
        XCTAssertEqual(snapshot("aws-na")?.activeIncidents.map(\.id), ["cloudfront"], "Its own event stays ignored")
        XCTAssertEqual(snapshot("aws-eu")?.activeIncidents.map(\.id), ["cloudfront"])
    }

    func testUndoTakesOverWhatWasIgnoredInAnotherAreaWithoutARecovery() async {
        watch("aws-na", "aws-eu")
        await poll([front])
        let us = manager.providers[0], eu = manager.providers[1]
        manager.removeForUndo(us)
        manager.ignoreIncident("cloudfront", for: eu.id)
        manager.undoRemoving(us.id)
        XCTAssertEqual(snapshot("aws-na")?.ignoredIncidents.map(\.id), ["cloudfront"])
        await poll([front])
        XCTAssertTrue(spy.calls.isEmpty, "The event is still open")
        XCTAssertNil(manager.recentRecovery(for: us.id))
    }

    func testUndoDoesNotIgnoreAgainWhatTheUserStoppedIgnoringSince() async {
        watch("aws-na", "aws-eu")
        await poll([front])
        let us = manager.providers[0], eu = manager.providers[1]
        manager.ignoreIncident("cloudfront", for: us.id)
        manager.removeForUndo(us)
        manager.removeForUndo(eu)
        manager.undoRemoving(us.id)
        manager.stopIgnoringIncident("cloudfront", for: us.id)
        manager.undoRemoving(eu.id)
        await poll([front])
        XCTAssertEqual(snapshot("aws-na")?.activeIncidents.map(\.id), ["cloudfront"])
        XCTAssertEqual(snapshot("aws-eu")?.activeIncidents.map(\.id), ["cloudfront"])
    }

    func testAllOfAWSCannotBeUndoneWhileAnAreaIsWatched() {
        watch("aws")
        let all = manager.providers[0]
        manager.removeForUndo(all)
        let us = Provider(from: entry("aws-na"))
        XCTAssertTrue(manager.addProvider(us))
        XCTAssertTrue(manager.undoableRemovals.isEmpty)
        manager.undoRemoving(all.id)
        XCTAssertEqual(manager.providers.map(\.id), [us.id])
        manager.undoAdding(us)
        manager.undoRemoving(all.id)
        XCTAssertEqual(manager.providers.map(\.id), [all.id])
    }

    func testIgnoringAGlobalEventIgnoresItInEveryArea() async {
        watch("aws-na", "aws-eu")
        await poll([front, virginia])
        manager.ignoreIncident("cloudfront", for: manager.providers[1].id)
        XCTAssertEqual(snapshot("aws-eu")?.overallStatus, .operational)
        XCTAssertEqual(snapshot("aws-na")?.ignoredIncidents.map(\.id), ["cloudfront"])
        XCTAssertEqual(snapshot("aws-na")?.overallStatus, .degradedPerformance)
        manager.stopIgnoringIncident("cloudfront", for: manager.providers[0].id)
        XCTAssertEqual(snapshot("aws-eu")?.overallStatus, .partialOutage)

        manager.ignoreIncident("ec2-us-east-1", for: manager.providers[0].id)
        XCTAssertEqual(snapshot("aws-na")?.ignoredIncidents.map(\.id), ["ec2-us-east-1"])
        XCTAssertTrue(spy.calls.isEmpty)
    }

    // MARK: - All of AWS and its areas

    func testAllOfAWSReplacesItsAreas() async {
        manager.providers = [Provider(from: entry("github"))]
        XCTAssertTrue(manager.addProvider(Provider(from: entry("aws-na"))))
        XCTAssertTrue(manager.addProvider(Provider(from: entry("aws-me"))))
        await poll([virginia, bahrain])
        manager.ignoreIncident("multipleservices-me-south-1", for: manager.providers[2].id)

        XCTAssertTrue(manager.addProvider(Provider(from: entry("aws"))))
        XCTAssertEqual(manager.providers.map(\.catalogEntryId), ["github", "aws"])
        await poll([virginia, bahrain])
        XCTAssertEqual(snapshot("aws")?.activeIncidents.map(\.id), ["ec2-us-east-1"])
        XCTAssertEqual(snapshot("aws")?.ignoredIncidents.map(\.id), ["multipleservices-me-south-1"])
        XCTAssertTrue(spy.calls.isEmpty, "Nothing new happened")

        XCTAssertFalse(manager.addProvider(Provider(from: entry("aws-eu"))), "It is already included")
        XCTAssertEqual(manager.providers.count, 2)
    }

    func testRemovingAllOfAWSCanBringItsAreasBack() async {
        func replace() {
            watch("aws-na", "aws-me")
            manager.providers[0].isMuted = true
            manager.addProvider(Provider(from: entry("aws")))
        }
        replace()
        await poll([front, bahrain])
        manager.ignoreIncident("cloudfront", for: manager.providers[0].id)
        manager.removeAllOfAWS(manager.providers[0])
        XCTAssertEqual(manager.providers.map(\.catalogEntryId), ["aws-na", "aws-me"])
        XCTAssertEqual(manager.providers.map(\.isMuted), [true, false])
        await poll([front, bahrain])
        XCTAssertEqual(snapshot("aws-na")?.ignoredIncidents.map(\.id), ["cloudfront"], "What was ignored meanwhile stays ignored")
        XCTAssertEqual(snapshot("aws-me")?.activeIncidents.map(\.id), ["multipleservices-me-south-1"])

        manager.addProvider(Provider(from: entry("aws")))
        await poll([front, bahrain])
        manager.stopIgnoringIncident("cloudfront", for: manager.providers[0].id)
        manager.toggleMute(for: manager.providers[0])
        manager.removeAllOfAWS(manager.providers[0])
        await poll([front, bahrain])
        XCTAssertEqual(manager.snapshots.map(\.overallStatus), [.partialOutage, .partialOutage], "And what counts again keeps counting")
        XCTAssertEqual(manager.providers.map(\.isMuted), [true, true], "The user muted all of AWS meanwhile")

        replace()
        manager.forgetReplacedAWSAreas()
        manager.removeAllOfAWS(manager.providers[0])
        XCTAssertTrue(manager.providers.isEmpty)
        replace()
        manager.removeProvider(manager.providers[0])
        manager.addProvider(Provider(from: entry("aws")))
        manager.removeAllOfAWS(manager.providers[0])
        XCTAssertTrue(manager.providers.isEmpty, "They were replaced by an entry that is gone")
    }

    func testAllOfAWSIsMutedOnlyWhenEveryAreaWas() {
        for (muted, expected) in [([true, true], true), ([true, false], false)] {
            watch("aws-na", "aws-eu")
            for (index, isMuted) in muted.enumerated() { manager.providers[index].isMuted = isMuted }
            manager.addProvider(Provider(from: entry("aws")))
            XCTAssertEqual(manager.providers.map(\.isMuted), [expected])
        }
    }

    // MARK: - Finding an entry

    func testSearchFindsAWSByNameAndRegion() {
        let ids = { (query: String) in Catalog.bundled.search(query).map(\.id) }
        XCTAssertEqual(ids("aws").first, "aws", "All of AWS comes first")
        XCTAssertEqual(Set(ids("aws").prefix(8)), Set(["aws"] + AWSArea.allCases.map { "aws-\($0.rawValue.lowercased())" }))
        XCTAssertEqual(Set(ids("virginia")), ["aws", "aws-na"])
        XCTAssertEqual(Set(ids("us-gov-w")), ["aws", "aws-gc"])
        XCTAssertTrue(ids("sao paulo").contains("aws-sa"))
        XCTAssertFalse(AWSScope.area(.northAmerica).hasRegion(matching: "us"), "Too short to mean a region")
        XCTAssertFalse(AWSScope.area(.northAmerica).hasRegion(matching: "inia"), "Not the start of a word")
    }

    func testTheSummaryPutsTheMatchedRegionFirst() {
        XCTAssertEqual(AWSScope.everywhere.summary(), "All areas in one entry")
        XCTAssertEqual(AWSScope.area(.govCloud).summary(), "US-East, US-West")
        XCTAssertTrue(AWSScope.area(.northAmerica).summary().hasPrefix("Calgary, "))
        XCTAssertTrue(AWSScope.area(.northAmerica).summary(matching: "virginia").hasPrefix("N. Virginia, Calgary, "))
    }

    func testTheSummarySaysWhatAddingAnEntryChanges() {
        XCTAssertNil(entry("github").awsSummary(monitored: []))
        XCTAssertEqual(entry("aws").awsSummary(monitored: []), "All areas in one entry")
        watch("github", "aws-na")
        XCTAssertEqual(entry("aws").awsSummary(monitored: manager.providers), "All areas in one entry. Replaces AWS North America.")
        watch("aws-na", "aws-eu", "aws-me")
        XCTAssertEqual(entry("aws").awsSummary(monitored: manager.providers), "All areas in one entry. Replaces your 3 AWS areas.")
        XCTAssertEqual(entry("aws-gc").awsSummary(monitored: manager.providers), "US-East, US-West")
        watch("aws")
        XCTAssertEqual(entry("aws-gc").awsSummary(monitored: manager.providers), "Included in Amazon Web Services")
        XCTAssertEqual(entry("aws").awsSummary(monitored: manager.providers), "All areas in one entry. Untick to choose areas.")
    }

    // MARK: - Services

    private let services = Data(("\u{FEFF}" + #"""
    [{"service": "ec2-us-east-1", "service_name": "Amazon Elastic Compute Cloud", "short_name": "EC2", "locale": ["NA"], "region_id": "us-east-1", "region_name": "N. Virginia"},
     {"service": "ecr-us-east-1", "service_name": "Amazon Elastic Container Registry", "short_name": "Amazon ECR", "locale": ["NA"], "region_id": "us-east-1", "region_name": "N. Virginia"},
     {"service": "eks-us-west-2", "service_name": "Amazon Elastic Kubernetes Service", "locale": ["NA"], "region_id": "us-west-2", "region_name": "Oregon"},
     {"service": "s3-me-south-1", "service_name": "Amazon Simple Storage Service", "short_name": "S3", "locale": ["ME"], "region_id": "me-south-1", "region_name": "Bahrain"},
     {"service": "ec2-me-south-1", "service_name": "Amazon Elastic Compute Cloud", "short_name": "EC2", "locale": ["ME"], "region_id": "me-south-1", "region_name": "Bahrain"},
     {"service": "cloudfront", "service_name": "Amazon CloudFront", "locale": ["NA", "ME"], "region_name": null}]
    """#).utf8)

    private func current(_ events: [String: [String: String]]) -> Data {
        let list = events.map { key, services in
            #"{"service": "\#(key)", "impacted_services": {\#(services.map { #""\#($0.key)": {"current": "\#($0.value)", "max": "3"}"# }.joined(separator: ","))}}"#
        }
        return "[\(list.joined(separator: ","))]".data(using: .utf16)!
    }

    private func board(_ id: String) -> AWSServiceBoard {
        let provider = manager.providers.first { $0.catalogEntryId == id }!
        return AWSServiceBoard(scope: provider.awsScope!, snapshot: snapshot(id)!, list: manager.awsServices.list, affected: manager.awsServices.affected)
    }

    private func waitForServices(until isReady: () -> Bool = { true }) async {
        for _ in 0..<500 where manager.awsServices.list == .loading || !isReady() { try? await Task.sleep(nanoseconds: 10_000_000) }
        try? await Task.sleep(nanoseconds: 50_000_000)
    }

    func testServiceNames() throws {
        let list = try AWSService.decodeList(services)
        XCTAssertEqual(Set(list.map(\.title)), ["Elastic Compute Cloud (EC2)", "Elastic Container Registry (ECR)", "Elastic Kubernetes Service (EKS)", "Simple Storage Service (S3)", "CloudFront"])
        XCTAssertEqual(list.first { $0.id == "cloudfront" }?.shortName, "CloudFront")
        XCTAssertEqual(list.first { $0.id == "ecr-us-east-1" }?.shortName, "ECR")
    }

    func testServicesByRegionWithTheirStatus() async {
        StubURLProtocol.register(url: AWSStatus.servicesURL, response: (services, 200))
        StubURLProtocol.register(url: AWSStatus.currentEventsURL, response: (current([
            "ec2-us-east-1": ["ec2-us-east-1": "2", "ecr-us-east-1": "0"],
            "multipleservices-me-south-1": ["s3-me-south-1": "3"],
        ]), 200))
        watch("aws-na", "aws-me")
        await poll([virginia, bahrain, front])
        await waitForServices {
            !manager.awsServices.affected.isEmpty && snapshot("aws-na")?.activeIncidents.first?.name.hasPrefix("CloudFront") == true
        }

        XCTAssertEqual(snapshot("aws-na")?.activeIncidents.map(\.name), ["CloudFront: Increased Error Rates", "EC2 in N. Virginia: Increased Error Rates"],
                       "The first list gives the titles AWS's own names")
        let regions = board("aws-na").regions
        XCTAssertEqual(regions.map(\.name), ["Global", "N. Virginia", "Oregon"], "Worst first")
        XCTAssertEqual(regions.map(\.label), ["Partial Outage", "Degraded · 1 of 2", "Operational"],
                       "An event counts before AWS lists the services it affects")
        XCTAssertEqual(regions[1].rows.map(\.id), ["ec2-us-east-1", "ecr-us-east-1"])

        manager.ignoreIncident("multipleservices-me-south-1", for: manager.providers[1].id)
        let middleEast = board("aws-me").regions
        XCTAssertEqual(middleEast.map(\.name), ["Global", "Bahrain"], "Ignored regions go last")
        XCTAssertEqual(middleEast[1].label, "Ignored · 1 of 2")
        XCTAssertEqual(middleEast[1].rows.first?.status, .partialOutage)
        XCTAssertFalse(middleEast[1].hasIssue)
        XCTAssertTrue(spy.calls.isEmpty)
    }

    // MARK: - The list in the detail view

    /// Services by region, with a level for each affected one.
    private func board(_ regions: [String: Int], affected: [String: String] = [:], ignored: [String: String] = [:]) throws -> AWSServiceBoard {
        let rows = regions.flatMap { region, count in
            (1...count).map { #"{"service": "svc\#($0)-\#(region)", "service_name": "AWS Service \#($0)", "region_id": "\#(region)"}"# }
        } + [#"{"service": "s3-us-east-1", "service_name": "Amazon Simple Storage Service", "short_name": "S3", "region_id": "us-east-1"}"#,
             #"{"service": "backup-us-east-1", "service_name": "AWS Backup for S3", "region_id": "us-east-1"}"#]
        func incidents(_ levels: [String: String], _ event: String) -> [IncidentSnapshot] {
            Set(levels.keys.map { AWSServiceKey($0).region!.code }).map {
                IncidentSnapshot(id: "\(event)-\($0)", name: "X", impact: .degradedPerformance, status: "Degraded", latestUpdate: "", updatedAt: clock)
            }
        }
        func impacts(_ levels: [String: String], _ event: String) -> [String: [String: ComponentStatus]] {
            Dictionary(grouping: levels) { "\(event)-\(AWSServiceKey($0.key).region!.code)" }
                .mapValues { Dictionary(uniqueKeysWithValues: $0.map { ($0.key, AWSStatus.status(ofLevel: $0.value)) }) }
        }
        var snapshot = ProviderSnapshot(id: UUID(), name: "AWS", overallStatus: .operational, components: [], activeIncidents: incidents(affected, "new"), lastUpdated: clock)
        snapshot.ignoredIncidents = incidents(ignored, "old")
        return AWSServiceBoard(scope: .everywhere, snapshot: snapshot, list: .loaded(try AWSService.decodeList(Data("[\(rows.joined(separator: ","))]".utf8))),
                               affected: impacts(affected, "new").merging(impacts(ignored, "old")) { a, _ in a })
    }

    private func open(_ search: AWSServiceSearch, _ board: AWSServiceBoard) -> [String] {
        search.results(in: board).regions.filter(\.isOpen).map(\.region.name)
    }

    func testTheListStartsWithTheIssues() throws {
        let healthy = try board(["us-east-1": 3, "us-west-2": 3])
        var search = AWSServiceSearch()
        XCTAssertFalse(search.showsIssuesOnly(in: healthy))
        XCTAssertEqual(search.results(in: healthy).regions.map(\.region.name), ["N. Virginia", "Oregon"])
        XCTAssertEqual(open(search, healthy), [])

        // An event starts while the page is open.
        let event = try board(["us-east-1": 3, "us-west-2": 3], affected: ["s3-us-east-1": "3"])
        XCTAssertEqual(search.results(in: event).regions.map(\.region.name), ["N. Virginia"])
        XCTAssertEqual(search.results(in: event).regions[0].rows.map(\.id), ["s3-us-east-1"])
        XCTAssertEqual(open(search, event), ["N. Virginia"], "The only region with an issue opens itself")

        search.show(issuesOnly: false)
        XCTAssertEqual(search.results(in: event).regions.count, 2)
        XCTAssertEqual(open(search, event), [])
        search.show(issuesOnly: true)
        XCTAssertTrue(search.results(in: healthy).isEmpty)
    }

    func testManyAffectedServicesInSeveralRegionsStayClosed() throws {
        let one = Dictionary(uniqueKeysWithValues: (1...12).map { ("svc\($0)-us-east-1", "1") })
        let two = one.merging(["svc1-us-west-2": "3"]) { a, _ in a }
        let before = try board(["us-east-1": 12, "us-west-2": 3], affected: one), after = try board(["us-east-1": 12, "us-west-2": 3], affected: two)
        var search = AWSServiceSearch()
        XCTAssertEqual(open(search, before), ["N. Virginia"])
        XCTAssertEqual(open(search, after), [])
        search.keepOpen(before.regionsThatOpen, in: after)
        XCTAssertEqual(open(search, after), ["N. Virginia"], "What the user reads doesn't close")
        search.setOpen(false, region: "us-east-1", in: after)
        XCTAssertEqual(open(search, after), [])
    }

    func testSearchingTheList() throws {
        let board = try board(["us-east-1": 2, "eu-west-1": 2])
        var search = AWSServiceSearch()
        search.search(for: "s3")
        XCTAssertEqual(search.results(in: board).services.map(\.id), ["s3-us-east-1", "backup-us-east-1"], "The service with that name comes first")
        XCTAssertEqual(search.results(in: board).services.map(\.regionName), ["N. Virginia", "N. Virginia"])
        XCTAssertTrue(search.results(in: board).regions.isEmpty)

        search.search(for: "ireland")
        XCTAssertEqual(open(search, board), ["Ireland"], "The only region found opens itself")
        search.setOpen(false, region: "eu-west-1", in: board)
        XCTAssertEqual(open(search, board), [])

        search.search(for: "virginia service 1")
        XCTAssertEqual(search.results(in: board).services.first?.id, "svc1-us-east-1")
        search.search(for: "nothing")
        XCTAssertTrue(search.results(in: board).isEmpty)
        search.search(for: "")
        XCTAssertEqual(open(search, board), [], "A search leaves no region open")
    }

    func testASearchLooksAtEveryServiceUnlessTheUserPickedIssuesOnly() throws {
        let board = try board(["us-east-1": 3, "us-west-2": 3], affected: ["svc2-us-west-2": "1"])
        var search = AWSServiceSearch()
        search.setOpen(false, region: "us-west-2", in: board)
        XCTAssertTrue(search.showsIssuesOnly(in: board))
        search.search(for: "service")
        XCTAssertFalse(search.showsIssuesOnly(in: board))
        XCTAssertEqual(search.results(in: board).services.first?.id, "svc2-us-west-2", "The affected one comes first")
        search.search(for: "s3")
        XCTAssertEqual(search.results(in: board).services.map(\.id), ["s3-us-east-1", "backup-us-east-1"])
        search.search(for: "")
        XCTAssertTrue(search.showsIssuesOnly(in: board), "Clearing it brings the issues back")

        search.show(issuesOnly: true)
        search.search(for: "s3")
        XCTAssertTrue(search.results(in: board).isEmpty)
    }

    func testTheWorstServicesComeFirst() throws {
        let region = try board(["us-east-1": 4], affected: ["svc1-us-east-1": "1", "svc4-us-east-1": "3"], ignored: ["s3-us-east-1": "3"]).regions[0]
        XCTAssertEqual(region.rows.prefix(3).map(\.id), ["svc4-us-east-1", "svc1-us-east-1", "s3-us-east-1"])
    }

    func testARegionWithAnIgnoredAndANewEventCountsTheNewOne() throws {
        let region = try board(["us-east-1": 3], affected: ["svc1-us-east-1": "1"], ignored: ["s3-us-east-1": "3"]).regions[0]
        XCTAssertEqual(region.label, "Degraded · 1 of 5")
        XCTAssertTrue(region.hasIssue)
        XCTAssertEqual(region.rows.prefix(2).map(\.id), ["svc1-us-east-1", "s3-us-east-1"])
        XCTAssertEqual(region.rows.prefix(2).map(\.isIgnored), [false, true])
    }

    func testAMissingServiceListDoesNotChangeTheStatus() async {
        watch("aws-na")
        await poll([virginia])
        await waitForServices()
        XCTAssertEqual(manager.awsServices.list, .failed)
        XCTAssertEqual(snapshot("aws-na")?.overallStatus, .degradedPerformance)
        XCTAssertNil(snapshot("aws-na")?.error)
        XCTAssertTrue(board("aws-na").regions.isEmpty)
    }

    func testServicesAreUnknownUntilAWSSaysWhichOnesAnEventAffects() async {
        StubURLProtocol.register(url: AWSStatus.servicesURL, response: (services, 200))
        StubURLProtocol.register(url: AWSStatus.currentEventsURL, response: (Data(), 503))
        watch("aws-na")
        await poll([virginia])
        await waitForServices()
        let regions = board("aws-na").regions
        XCTAssertEqual(regions.map(\.label), ["Degraded", "Operational", "Operational"])
        XCTAssertEqual(regions[0].rows.map(\.status), [.unknown, .unknown])
        XCTAssertEqual(AWSServiceSearch().results(in: board("aws-na")).regions.map(\.rows.count), [0])

        manager.ignoreIncident("ec2-us-east-1", for: manager.providers[0].id)
        let ignored = board("aws-na").regions.first { $0.isIgnored }
        XCTAssertEqual(ignored?.rows.map(\.status), [.unknown, .unknown], "Ignoring it doesn't make them operational")
    }

    func testAnEventAboutOneServiceHasNoListOfServices() async {
        StubURLProtocol.register(url: AWSStatus.servicesURL, response: (services, 200))
        StubURLProtocol.register(url: AWSStatus.currentEventsURL, response: (Data(#"""
        [{"service": "connect-eu-central-1", "status": "0"},
         {"service": "ec2-us-east-1", "status": "2"},
         {"service": "multipleservices-me-south-1", "status": "3", "impacted_services": {"s3-me-south-1": {"current": "3"}}}]
        """#.utf8), 200))
        watch("aws-na", "aws-me")
        await poll([virginia, bahrain])
        await waitForServices { !manager.awsServices.affected.isEmpty }
        XCTAssertEqual(board("aws-na").regions.first?.label, "Degraded · 1 of 2")
        XCTAssertEqual(board("aws-na").regions.first?.rows.map(\.status), [.degradedPerformance, .operational])
        XCTAssertEqual(board("aws-me").regions.first?.label, "Partial Outage · 1 of 2", "It doesn't hide what other events affect")
    }

    func testSeveralServicesWithoutAListStayUnknown() async {
        StubURLProtocol.register(url: AWSStatus.servicesURL, response: (services, 200))
        StubURLProtocol.register(url: AWSStatus.currentEventsURL, response: (Data(#"""
        [{"service": "multipleservices-me-south-1", "status": "3"}, {"service": "ec2-us-east-1", "status": "2"}]
        """#.utf8), 200))
        watch("aws-me")
        await poll([bahrain])
        await waitForServices { !manager.awsServices.affected.isEmpty }
        XCTAssertEqual(board("aws-me").regions.first?.rows.map(\.status), [.unknown, .unknown])
    }

    func testAnotherShapeOfServiceListFails() {
        XCTAssertThrowsError(try AWSService.decodeList(Data(#"{"services": []}"#.utf8)))
        XCTAssertThrowsError(try AWSCurrentEvent.decodeList(Data(#"[{"service": "x"}]"#.utf8)))
    }
}
