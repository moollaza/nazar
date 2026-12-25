import XCTest
@testable import StatusMonitor

final class ServiceHistoryTests: XCTestCase {
    private let calendar: Calendar = {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(identifier: "UTC")!
        return c
    }()

    /// Noon on the last of the 28 strip days (Nov 1...Nov 28).
    private let now = ISO8601DateFormatter().date(from: "2026-11-28T12:00:00Z")!
    private let percentWindow: TimeInterval = 28 * 86_400

    private func date(_ s: String) -> Date { ISO8601DateFormatter().date(from: s)! }

    private func history(_ intervals: [IncidentInterval]) -> ServiceHistory {
        ServiceHistory(intervals: intervals, now: now, calendar: calendar)
    }

    private func interval(_ start: String, _ end: String?, _ severity: HistorySeverity) -> IncidentInterval {
        IncidentInterval(start: date(start), end: end.map(date), severity: severity)
    }

    func testAnIssueThatTheHistoryDoesNotHaveYetShowsToday() {
        func history(_ intervals: [IncidentInterval], _ current: HistorySeverity?) -> ServiceHistory {
            ServiceHistory(intervals: intervals, current: current, now: now, calendar: calendar)
        }
        XCTAssertEqual(history([], nil).days.last, .clear)
        let new = history([], .minor)
        XCTAssertEqual(new.days.last, .minor)
        XCTAssertEqual(new.days.dropLast().max(), .clear)
        XCTAssertEqual(new.issueCount, 1, "The count agrees with the bar")
        XCTAssertEqual(history([], .maintenance).issueCount, 0)

        let known = IncidentInterval(start: now.addingTimeInterval(-600), end: nil, severity: .minor)
        XCTAssertEqual(history([known], .major).days.last, .major)
        XCTAssertEqual(history([known], .major).issueCount, 1, "It is the same incident")
    }

    func testEmptyHistoryIsAllClearAndFullyIncidentFree() {
        let h = history([])
        XCTAssertEqual(h.days.count, 28)
        XCTAssertTrue(h.days.allSatisfy { $0 == .clear })
        XCTAssertEqual(h.incidentFree, 1)
        XCTAssertEqual(h.incidentFreeText, "100%")
        XCTAssertEqual(h.issueSummary, "No issues in 28 days")
    }

    func testStripUsesCalendarDaysAndPercentUsesARollingWindow() {
        // The rolling window starts Oct 31 12:00; the strip starts Nov 1 00:00.
        let crossing = interval("2026-10-31T18:00:00Z", "2026-11-01T06:00:00Z", .major)
        let old = interval("2026-10-20T00:00:00Z", "2026-10-21T00:00:00Z", .major)
        let h = history([old, crossing])
        XCTAssertEqual(h.day(for: date("2026-11-01T12:00:00Z")), .major)
        XCTAssertNil(h.day(for: date("2026-10-31T12:00:00Z")), "the day before the strip has no entry")
        XCTAssertEqual(h.incidentFree, 1 - 12 * 3600 / percentWindow, accuracy: 1e-9, "all 12h fall in the rolling window")
        XCTAssertEqual(h.issueCount, 1, "the October incident is outside both windows")
        XCTAssertEqual(h.lastIssue, date("2026-10-31T18:00:00Z"), "the last issue keeps its real start")
    }

    func testOverlappingIncidentsCountTheirTimeOnce() {
        let a = interval("2026-11-10T00:00:00Z", "2026-11-10T04:00:00Z", .minor)
        let b = interval("2026-11-10T02:00:00Z", "2026-11-10T06:00:00Z", .major)
        let h = history([a, b])
        XCTAssertEqual(h.incidentFree, 1 - 6 * 3600 / percentWindow, accuracy: 1e-9)
        XCTAssertEqual(h.issueCount, 2)
        XCTAssertEqual(h.day(for: date("2026-11-10T12:00:00Z")), .major, "the worst incident of the day wins")
    }

    func testOngoingIncidentRunsUntilNow() {
        let h = history([interval("2026-11-28T09:00:00Z", nil, .minor)])
        XCTAssertEqual(h.day(for: now), .minor)
        XCTAssertEqual(h.incidentFree, 1 - 3 * 3600 / percentWindow, accuracy: 1e-9)
        XCTAssertEqual(h.issueSummary, "1 issue in 28 days, last today")
    }

    func testMaintenanceShowsButNeverCountsAgainstIncidentFree() {
        let h = history([interval("2026-11-20T00:00:00Z", "2026-11-20T08:00:00Z", .maintenance)])
        XCTAssertEqual(h.day(for: date("2026-11-20T12:00:00Z")), .maintenance)
        XCTAssertEqual(h.incidentFree, 1)
        XCTAssertEqual(h.issueCount, 0)
        XCTAssertEqual(h.incidentFreeText, "100%")
    }

    func testIncidentOutranksMaintenanceOnTheSameDay() {
        let maint = interval("2026-11-20T00:00:00Z", "2026-11-20T02:00:00Z", .maintenance)
        let minor = interval("2026-11-20T10:00:00Z", "2026-11-20T11:00:00Z", .minor)
        XCTAssertEqual(history([maint, minor]).day(for: date("2026-11-20T12:00:00Z")), .minor)
    }

    func testIssueSummaryCountsDaysFromTheLastIncident() {
        let a = interval("2026-11-05T00:00:00Z", "2026-11-05T01:00:00Z", .minor)
        let b = interval("2026-11-26T08:00:00Z", "2026-11-26T09:00:00Z", .major)
        XCTAssertEqual(history([a, b]).issueSummary, "2 issues in 28 days, last 2 days ago")
    }

    func testShortIncidentNeverShowsAsAHundredPercent() {
        let h = history([interval("2026-11-15T00:00:00Z", "2026-11-15T00:01:00Z", .minor)])
        XCTAssertLessThan(h.incidentFree, 1)
        XCTAssertEqual(h.incidentFreeText, "99.9%")
    }

    func testIncidentFreeRoundsDown() {
        // 0.55% incident time is 99.45% incident-free, shown as 99.4%.
        let start = date("2026-11-12T00:00:00Z")
        let h = history([IncidentInterval(start: start, end: start.addingTimeInterval(percentWindow * 0.0055), severity: .major)])
        XCTAssertEqual(h.incidentFreeText, "99.4%")
    }

    // MARK: - Statuspage mapper

    func testStatuspageFeedMapsImpactAndEndTimes() throws {
        let json = #"""
        {"incidents": [
          {"id": "a", "status": "resolved", "impact": "critical", "created_at": "2026-11-10T00:00:00.000Z",
           "started_at": "2026-11-09T23:50:00.000Z", "resolved_at": "2026-11-10T01:00:00.000Z", "updated_at": "2026-11-10T01:05:00.000Z"},
          {"id": "b", "status": "resolved", "impact": "minor", "created_at": "2026-11-11T00:00:00Z", "updated_at": "2026-11-11T02:00:00Z"},
          {"id": "c", "status": "investigating", "impact": "major", "created_at": "2026-11-28T10:00:00Z", "updated_at": "2026-11-28T10:05:00Z"},
          {"id": "d", "status": "resolved", "impact": "none", "created_at": "2026-11-12T00:00:00Z", "updated_at": "2026-11-12T01:00:00Z"},
          {"id": "e", "status": "completed", "impact": "maintenance", "created_at": "2026-11-01T00:00:00Z",
           "scheduled_for": "2026-11-13T00:00:00Z", "scheduled_until": "2026-11-13T02:00:00Z"},
          {"id": "f", "status": "scheduled", "impact": "maintenance", "created_at": "2026-11-20T00:00:00Z",
           "scheduled_for": "2026-12-01T00:00:00Z", "scheduled_until": "2026-12-01T02:00:00Z"}
        ]}
        """#
        let list = try JSONDecoder().decode(StatuspageIncidentList.self, from: Data(json.utf8))
        let intervals = list.incidents.compactMap(IncidentInterval.init(statuspage:))
        XCTAssertEqual(intervals.count, 4, "impact none and not-yet-started maintenance are dropped")
        XCTAssertEqual(intervals[0], interval("2026-11-09T23:50:00Z", "2026-11-10T01:00:00Z", .major),
                       "started_at wins over created_at, critical counts as major")
        XCTAssertEqual(intervals[1].end, date("2026-11-11T02:00:00Z"), "a resolved incident without resolved_at ends at its last update")
        XCTAssertNil(intervals[2].end, "an open incident has no end")
        XCTAssertEqual(intervals[3], interval("2026-11-13T00:00:00Z", "2026-11-13T02:00:00Z", .maintenance),
                       "maintenance uses its scheduled window")
    }

    // MARK: - Datadog mapper

    func testDatadogHistoryMapsIncidentsAndMaintenance() throws {
        let json = #"""
        {"name": "Example", "components": [],
         "incidents": [
           {"id": "r", "resolved": true, "publishedDate": "2026-11-10T00:00:00.000Z", "resolvedDate": "2026-11-10T02:00:00.000Z",
            "componentsAffected": [{"id": "c1", "name": "API", "status": "major_outage"}]},
           {"id": "u", "resolved": false, "publishedDate": "2026-11-28T08:00:00.000Z",
            "componentsAffected": [{"id": "c2", "name": "Web", "status": "partial_outage"}]},
           {"id": "n", "resolved": true, "publishedDate": "2026-11-15T00:00:00.000Z", "resolvedDate": "2026-11-15T01:00:00.000Z"}
         ],
         "maintenances": [
           {"id": "m", "currentStatus": "completed", "startDate": "2026-11-20T00:00:00.000Z", "completedDate": "2026-11-20T04:00:00.000Z"},
           {"id": "p", "currentStatus": "in_progress", "startDate": "2026-11-27T00:00:00.000Z", "completedDate": "2026-11-27T04:00:00.000Z"},
           {"id": "s", "currentStatus": "scheduled", "startDate": "2026-12-20T00:00:00.000Z", "completedDate": "2026-12-20T04:00:00.000Z"},
           {"id": "x", "currentStatus": "canceled", "startDate": "2026-11-18T00:00:00.000Z", "completedDate": "2026-11-18T04:00:00.000Z"}
         ]}
        """#
        let config = try JSONDecoder().decode(DatadogConfig.self, from: Data(json.utf8))
        XCTAssertEqual(config.historyIntervals, [
            interval("2026-11-10T00:00:00Z", "2026-11-10T02:00:00Z", .major),
            interval("2026-11-28T08:00:00Z", nil, .minor),
            interval("2026-11-15T00:00:00Z", "2026-11-15T01:00:00Z", .minor),
            interval("2026-11-20T00:00:00Z", "2026-11-20T04:00:00Z", .maintenance),
            interval("2026-11-27T00:00:00Z", nil, .maintenance),
        ], "unresolved stays open; no affected component defaults to minor; planned and canceled maintenance never ran")
    }

    // MARK: - Better Stack

    /// One resource's chart, `worst` by day of November and operational otherwise.
    private func chart(_ worst: [Int: String], days: ClosedRange<Int> = 1...28, step: Int = 1) -> String {
        let entries = stride(from: days.lowerBound, through: days.upperBound, by: step).map { day in
            let status = worst[day] ?? "operational"
            let down = ["downtime", "degraded"].contains(status) ? 3600 : 0
            return #"{"day": "2026-11-\#(String(format: "%02d", day))", "status": "\#(status)", "downtime_duration": \#(down), "maintenance_duration": \#(status == "maintenance" ? 1800 : 0)}"#
        }
        return "[\(entries.joined(separator: ","))]"
    }

    private func betterStack(_ charts: [String], state: String = "operational") throws -> [IncidentInterval]? {
        let resources = charts.enumerated().map {
            #"{"id": "\#($0.offset)", "type": "status_page_resource", "attributes": {"public_name": "API", "status": "operational", "status_history": \#($0.element)}}"#
        }
        let json = #"{"data": {"attributes": {"aggregate_state": "\#(state)"}}, "included": [\#(resources.joined(separator: ","))]}"#
        return try JSONDecoder().decode(BetterStackIndex.self, from: Data(json.utf8)).historyIntervals(now: now, calendar: calendar)
    }

    func testBetterStackTakesTheWorstResourceEachDay() throws {
        let intervals = try XCTUnwrap(betterStack([chart([5: "degraded", 9: "maintenance"]), chart([5: "downtime", 6: "downtime", 20: "degraded"])]))
        let h = history(intervals)
        XCTAssertEqual(h.days.enumerated().filter { $0.element != .clear }.map { "\($0.offset + 1) \($0.element)" },
                       ["5 major", "6 major", "9 maintenance", "20 minor"])
        XCTAssertEqual(h.incidentFree, 1 - 3 * 3600 / percentWindow, accuracy: 1e-9, "resources down at once count once")
        XCTAssertEqual(h.issueSummary, "2 issues in 28 days, last 8 days ago", "days in a row are one issue")
    }

    func testBetterStackPageWithUnknownDaysHasNoHistory() throws {
        XCTAssertNil(try betterStack([chart([:], step: 2)]), "one entry covers two days")
        XCTAssertNil(try betterStack([chart([12: "not_monitored"])]))
        XCTAssertNil(try betterStack([chart([:], days: 10...28)]), "a page younger than the strip")
        XCTAssertNil(try betterStack([]))
        XCTAssertNil(try betterStack([#"{"unexpected": true}"#]), "a new shape must not fail the status")
        XCTAssertNotNil(try betterStack([chart([12: "not_monitored"]), chart([:])]), "another resource was monitored")
    }

    func testBetterStackTodayFollowsThePageBeforeItsDayBegins() throws {
        let yesterday = chart([:], days: 1...27)
        XCTAssertEqual(history(try XCTUnwrap(betterStack([yesterday]))).days.last, .clear)
        XCTAssertEqual(history(try XCTUnwrap(betterStack([yesterday], state: "downtime"))).days.last, .major)
    }

    func testBetterStackPageAlreadyOnTomorrowCountsAsToday() throws {
        let ahead = chart([29: "downtime"], days: 1...29)
        XCTAssertEqual(history(try XCTUnwrap(betterStack([ahead], state: "downtime"))).days.last, .major)
    }

    // MARK: - Google Cloud and Slack

    func testGoogleCloudHistoryIsScopedToTheProducts() throws {
        let json = Data(#"""
        [{"id": "a", "begin": "2026-11-20T06:00:00+00:00", "end": "2026-11-20T12:00:00+00:00", "status_impact": "SERVICE_OUTAGE",
          "affected_products": [{"title": "BigQuery", "id": "bq"}]},
         {"id": "b", "begin": "2026-11-28T11:00:00+00:00", "status_impact": "SERVICE_INFORMATION",
          "affected_products": [{"title": "Vertex Gemini API", "id": "vx"}]}]
        """#.utf8)
        let outage = interval("2026-11-20T06:00:00Z", "2026-11-20T12:00:00Z", .major)
        let open = interval("2026-11-28T11:00:00Z", nil, .minor)
        XCTAssertEqual(try HistoryFeed.googleCloud(productIds: nil).intervals(from: json, now: now), [outage, open])
        XCTAssertEqual(try HistoryFeed.googleCloud(productIds: ["vx"]).intervals(from: json, now: now), [open])
    }

    func testSlackHistoryDropsNoticesAndKeepsIssuesPostedAfterTheFact() throws {
        let json = Data(#"""
        [{"id": 1, "type": "notice", "status": "resolved", "date_created": "2026-11-08T14:21:22-08:00", "date_updated": "2026-11-17T11:20:45-08:00"},
         {"id": 2, "type": "incident", "status": "resolved", "date_created": "2026-11-09T08:37:05-08:00", "date_updated": "2026-11-09T08:37:05-08:00"},
         {"id": 3, "type": "outage", "status": "active", "date_created": "2026-11-28T10:00:00Z", "date_updated": "2026-11-28T11:00:00Z"},
         {"id": 4, "type": "maintenance", "status": "scheduled", "date_created": "2026-12-05T10:00:00Z", "date_updated": "2026-11-28T11:00:00Z"}]
        """#.utf8)
        let intervals = try HistoryFeed.slack.intervals(from: json, now: now)
        XCTAssertEqual(intervals, [interval("2026-11-09T16:37:05Z", "2026-11-09T16:38:05Z", .minor), interval("2026-11-28T10:00:00Z", nil, .major)])
        XCTAssertEqual(history(intervals).issueCount, 2)
    }

    func testEveryCatalogServiceWithASeparateHistoryFileFindsIt() {
        func feed(_ id: String) -> HistoryFeed? {
            Catalog.bundled.entries.first { $0.id == id }.flatMap { Provider(from: $0).historyFeed }
        }
        XCTAssertEqual(feed("aws"), .aws(.everywhere))
        XCTAssertEqual(feed("aws-eu"), .aws(.area(.europe)))
        XCTAssertEqual(feed("gcp"), .googleCloud(productIds: nil))
        XCTAssertEqual(feed("slack"), .slack)
        guard case .googleCloud(let products?) = feed("google-cloud-vertex-ai-gemini-api") else { return XCTFail("Vertex AI is not scoped") }
        XCTAssertFalse(products.isEmpty)
        XCTAssertNil(feed("azure"))
    }
}

@MainActor
final class HistoryStoreTests: XCTestCase {
    private let url = URL(string: "https://status.example.com/api/v2/incidents.json")!
    private let provider = Provider(name: "Example", baseURL: "https://status.example.com")
    private let start = Date(timeIntervalSince1970: 1_800_000_000)

    private var session: URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [StubURLProtocol.self]
        return URLSession(configuration: config)
    }

    private func feed(_ id: String) -> Data {
        Data(#"{"incidents": [{"id": "\#(id)", "status": "resolved", "impact": "minor", "created_at": "2026-11-10T00:00:00Z", "resolved_at": "2026-11-10T01:00:00Z"}]}"#.utf8)
    }

    override func tearDown() {
        StubURLProtocol.clearStubs()
        super.tearDown()
    }

    func testFetchesAtMostOnceAnHour() async {
        let store = HistoryStore()
        StubURLProtocol.register(url: url, response: (feed("a"), 200))
        await store.refreshIfNeeded(provider: provider, session: session, now: start) { _ in true }?.value
        XCTAssertEqual(store.intervals[provider.id]?.count, 1)

        let soon = store.refreshIfNeeded(provider: provider, session: session, now: start.addingTimeInterval(1800)) { _ in true }
        XCTAssertNil(soon, "a second fetch within the hour is skipped")
        let later = store.refreshIfNeeded(provider: provider, session: session, now: start.addingTimeInterval(3600)) { _ in true }
        XCTAssertNotNil(later, "after an hour it fetches again")
        await later?.value
    }

    func testFailedFetchKeepsTheLastGoodHistory() async {
        let store = HistoryStore()
        StubURLProtocol.register(url: url, response: (feed("a"), 200))
        await store.refreshIfNeeded(provider: provider, session: session, now: start) { _ in true }?.value
        let good = store.intervals[provider.id]
        XCTAssertNotNil(good)

        StubURLProtocol.register(url: url, response: (Data("oops".utf8), 500))
        await store.refreshIfNeeded(provider: provider, session: session, now: start.addingTimeInterval(3600)) { _ in true }?.value
        XCTAssertEqual(store.intervals[provider.id], good)
    }

    func testHistoryIsDroppedOnceItIsTwoDaysOld() async {
        let store = HistoryStore()
        StubURLProtocol.register(url: url, response: (feed("a"), 200))
        await store.refreshIfNeeded(provider: provider, session: session, now: start) { _ in true }?.value
        StubURLProtocol.register(url: url, response: (Data("oops".utf8), 500))
        await store.refreshIfNeeded(provider: provider, session: session, now: start.addingTimeInterval(HistoryStore.maxAge + 1)) { _ in true }?.value
        let late = start.addingTimeInterval(HistoryStore.maxAge + 1)
        XCTAssertNil(store.history(for: provider.id, now: late), "Days since the last fetch would show as clear")

        // Better Stack and Datadog history comes with the status, so it ages the same way.
        store.record([], for: provider, now: start)
        XCTAssertNotNil(store.history(for: provider.id, now: start.addingTimeInterval(HistoryStore.maxAge)))
        XCTAssertFalse(store.isLoading(provider), "history that got too old is unavailable, not loading")
        XCTAssertNil(store.history(for: provider.id, now: late))
    }

    func testScopedProviderKeepsOnlyIncidentsOnFollowedComponents() async {
        let shared = Data(#"""
        {"incidents": [
          {"id": "ours", "status": "resolved", "impact": "minor", "created_at": "2026-11-10T00:00:00Z",
           "resolved_at": "2026-11-10T01:00:00Z", "components": [{"id": "c1", "group_id": "g1"}]},
          {"id": "other", "status": "resolved", "impact": "major", "created_at": "2026-11-11T00:00:00Z",
           "resolved_at": "2026-11-11T01:00:00Z", "components": [{"id": "c3"}]},
          {"id": "untagged", "status": "resolved", "impact": "major", "created_at": "2026-11-12T00:00:00Z",
           "resolved_at": "2026-11-12T01:00:00Z", "components": []}
        ]}
        """#.utf8)
        StubURLProtocol.register(url: url, response: (shared, 200))
        let scoped = Provider(name: "Ours", baseURL: "https://status.example.com", componentIds: ["g1"])
        let store = HistoryStore()
        await store.refreshIfNeeded(provider: scoped, session: session, now: start) { _ in true }?.value
        XCTAssertEqual(store.intervals[scoped.id]?.map(\.severity), [.minor],
                       "a child of a followed group counts; other products and untagged incidents do not")
    }

    func testMovedFeedDropsHistoryAndFetchesAgain() async {
        let store = HistoryStore()
        StubURLProtocol.register(url: url, response: (feed("a"), 200))
        await store.refreshIfNeeded(provider: provider, session: session, now: start) { _ in true }?.value
        XCTAssertNotNil(store.intervals[provider.id])

        var moved = provider
        moved.baseURL = "https://moved.example"
        let refetch = store.refreshIfNeeded(provider: moved, session: session, now: start.addingTimeInterval(60)) { _ in true }
        XCTAssertNil(store.intervals[provider.id])
        XCTAssertNotNil(refetch, "a new feed does not wait for the hour")
        await refetch?.value
    }

    func testIsLoadingUntilTheFirstFetchEnds() async {
        let store = HistoryStore()
        XCTAssertTrue(store.isLoading(provider))
        StubURLProtocol.register(url: url, response: (Data("oops".utf8), 500))
        await store.refreshIfNeeded(provider: provider, session: session, now: start) { _ in true }?.value
        XCTAssertFalse(store.isLoading(provider), "a failed first fetch is not loading")

        StubURLProtocol.register(url: url, response: (feed("a"), 200))
        await store.refreshIfNeeded(provider: provider, session: session, now: start.addingTimeInterval(3600)) { _ in true }?.value
        XCTAssertFalse(store.isLoading(provider))
        XCTAssertNotNil(store.intervals[provider.id])
    }

    func testMovedFeedIsLoadingAgainAfterAFailure() async {
        let store = HistoryStore()
        StubURLProtocol.register(url: url, response: (Data("oops".utf8), 500))
        await store.refreshIfNeeded(provider: provider, session: session, now: start) { _ in true }?.value

        var moved = provider
        moved.baseURL = "https://moved.example"
        store.sync(moved)
        XCTAssertTrue(store.isLoading(moved))
    }

    func testAServiceWithNoHistoryFeedIsNeverLoading() {
        let rss = Provider(name: "Feed", baseURL: "https://status.example.com/rss", type: .rss)
        XCTAssertFalse(HistoryStore().isLoading(rss))
    }

    func testDropsAResultForARemovedProvider() async {
        let store = HistoryStore()
        StubURLProtocol.register(url: url, response: (feed("a"), 200))
        await store.refreshIfNeeded(provider: provider, session: session, now: start) { _ in false }?.value
        XCTAssertNil(store.intervals[provider.id])
    }
}

final class HistoryDisplayTests: XCTestCase {
    private let history = ServiceHistory(intervals: [], now: Date(timeIntervalSince1970: 1_800_000_000))

    func testShowsNoHistoryOnlyWhenTheStripIsOnAndNothingIsLoading() {
        XCTAssertEqual(HistoryDisplay(history: nil, isLoading: false, showStrip: true, showPercent: false), .unavailable)
        XCTAssertEqual(HistoryDisplay(history: nil, isLoading: true, showStrip: true, showPercent: true), .loading)
        XCTAssertEqual(HistoryDisplay(history: nil, isLoading: false, showStrip: false, showPercent: true), .hidden)
    }

    func testHistoryFollowsTheSettings() {
        XCTAssertEqual(HistoryDisplay(history: history, isLoading: false, showStrip: true, showPercent: true), .strip(history, showPercent: true))
        XCTAssertEqual(HistoryDisplay(history: history, isLoading: false, showStrip: false, showPercent: true), .percent(history))
        XCTAssertEqual(HistoryDisplay(history: history, isLoading: false, showStrip: false, showPercent: false), .hidden)
    }

    func testRowsAreTheSameHeightWithAndWithoutHistory() {
        let height = RowLayout.height(for: .strip(history, showPercent: false))
        XCTAssertEqual(RowLayout.height(for: .unavailable), height)
        XCTAssertEqual(RowLayout.height(for: .loading), height)
        XCTAssertEqual(RowLayout.verticalPadding(for: .unavailable), RowLayout.verticalPadding(for: .strip(history, showPercent: false)))
    }
}
