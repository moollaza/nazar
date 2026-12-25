import XCTest
@testable import StatusMonitor

@MainActor
final class StatusManagerTests: XCTestCase {

    private var manager: StatusManager!

    override func setUp() {
        super.setUp()
        manager = StatusManager()
        // Clear any loaded state; we test recalcWorstStatus in isolation
        manager.snapshots = []
        manager.providers = []
    }

    // MARK: - Helpers

    private func makeSnapshot(
        id: UUID = UUID(),
        name: String = "Test",
        status: ComponentStatus,
        error: PollError? = nil
    ) -> ProviderSnapshot {
        ProviderSnapshot(
            id: id,
            name: name,
            overallStatus: status,
            components: [],
            activeIncidents: [],
            lastUpdated: Date(),
            error: error
        )
    }

    // MARK: - recalcWorstStatus

    func testWorstStatusEmpty() {
        manager.snapshots = []
        manager.recalcWorstStatus()
        XCTAssertEqual(manager.worstStatus, .operational)
    }

    func testWorstStatusAllOperational() {
        manager.snapshots = [
            makeSnapshot(status: .operational),
            makeSnapshot(status: .operational),
        ]
        manager.recalcWorstStatus()
        XCTAssertEqual(manager.worstStatus, .operational)
    }

    func testWorstStatusOneDegraded() {
        manager.snapshots = [
            makeSnapshot(status: .operational),
            makeSnapshot(status: .degradedPerformance),
        ]
        manager.recalcWorstStatus()
        XCTAssertEqual(manager.worstStatus, .degradedPerformance)
    }

    func testWorstStatusMajorOutage() {
        manager.snapshots = [
            makeSnapshot(status: .operational),
            makeSnapshot(status: .degradedPerformance),
            makeSnapshot(status: .majorOutage),
        ]
        manager.recalcWorstStatus()
        XCTAssertEqual(manager.worstStatus, .majorOutage)
    }

    func testWorstStatusPreservesLastGoodAcrossError() {
        // When a poll fails mid-incident, the snapshot retains its last-good
        // overallStatus with error != nil. worstStatus must still include it
        // so the menu bar doesn't revert to green during a transient failure.
        manager.snapshots = [
            makeSnapshot(status: .operational),
            makeSnapshot(status: .majorOutage, error: .network(.unknown)),
        ]
        manager.recalcWorstStatus()
        XCTAssertEqual(manager.worstStatus, .majorOutage,
                       "Error snapshots carry their last-good status and must contribute to worstStatus")
    }

    func testWorstStatusAllErrors() {
        manager.snapshots = [
            makeSnapshot(status: .majorOutage, error: .http(500)),
            makeSnapshot(status: .partialOutage, error: .http(503)),
        ]
        manager.recalcWorstStatus()
        XCTAssertEqual(manager.worstStatus, .majorOutage,
                       "Error snapshots retain their last-good status; max wins")
    }

    func testWorstStatusMixedWithErrors() {
        manager.snapshots = [
            makeSnapshot(status: .operational),
            makeSnapshot(status: .degradedPerformance),
            makeSnapshot(status: .majorOutage, error: .network(.unknown)),
        ]
        manager.recalcWorstStatus()
        XCTAssertEqual(manager.worstStatus, .majorOutage,
                       "Error snapshots contribute to worst status; outage beats degraded")
    }

    func testWorstStatusUnknownSurfaces() {
        // .unknown now elevates above .operational so monitoring-degraded
        // state is visible instead of masquerading as healthy.
        manager.snapshots = [
            makeSnapshot(status: .unknown),
            makeSnapshot(status: .operational),
        ]
        manager.recalcWorstStatus()
        XCTAssertEqual(manager.worstStatus, .unknown,
                       "Unknown must surface above operational")
    }

    func testWorstStatusUnknownBeatenByRealProblem() {
        manager.snapshots = [
            makeSnapshot(status: .unknown),
            makeSnapshot(status: .degradedPerformance),
        ]
        manager.recalcWorstStatus()
        XCTAssertEqual(manager.worstStatus, .degradedPerformance,
                       "A real degraded signal must override an unknown one")
    }

    func testUnreachableCountCountsErrorSnapshots() {
        manager.snapshots = [
            makeSnapshot(status: .operational),
            makeSnapshot(status: .majorOutage, error: .network(.unknown)),
            makeSnapshot(status: .operational, error: .network(.timedOut)),
        ]
        XCTAssertEqual(manager.unreachableCount, 2)
    }

    func testFailedCheckShowsUnavailableWhateverTheLastStatus() {
        let failed = makeSnapshot(status: .operational, error: .network(.timedOut))
        XCTAssertEqual(failed.shownStatus, .unknown)
        XCTAssertEqual(failed.shownStatusLabel, "Unavailable")
        XCTAssertEqual(makeSnapshot(status: .majorOutage).shownStatusLabel, "Major Outage")
    }

    // MARK: - Summary line

    /// One service of the summary cases below.
    private struct Watched {
        let status: ComponentStatus
        var muted = false
        var error: PollError?
    }

    private func watch(_ services: [Watched]) {
        manager.providers = services.indices.map {
            Provider(name: "Service \($0)", baseURL: "https://\($0).example.com", isMuted: services[$0].muted)
        }
        manager.snapshots = zip(manager.providers, services).map {
            makeSnapshot(id: $0.id, name: $0.name, status: $1.status, error: $1.error)
        }
        manager.recalcWorstStatus()
    }

    func testSummaryWording() {
        let fine = Watched(status: .operational)
        let outage = Watched(status: .partialOutage)
        let works = Watched(status: .underMaintenance)
        let down = Watched(status: .operational, error: .network(.timedOut))
        let offline = Watched(status: .operational, error: .network(.notConnectedToInternet))
        func muted(_ service: Watched) -> Watched { Watched(status: service.status, muted: true, error: service.error) }

        let cases: [(services: [Watched], mark: StatusSummary.Mark, text: String)] = [
            ([fine, muted(fine)], .dot(.operational), "All operational"),
            ([fine, outage], .dot(.partialOutage), "1 issue"),
            ([fine, Watched(status: .unknown)], .dot(.unknown), "1 issue"),
            ([fine, down], .dot(.unknown), "1 unreachable"),
            ([fine, outage, down], .dot(.partialOutage), "2 issues (1 unreachable)"),
            ([fine, muted(outage)], .muted, "1 muted issue"),
            ([muted(outage)], .muted, "1 muted issue"),
            ([fine, muted(outage), muted(down)], .muted, "2 muted issues"),
            ([fine, outage, muted(Watched(status: .majorOutage))], .dot(.partialOutage), "2 issues (1 muted)"),
            ([fine, outage, down, muted(outage)], .dot(.partialOutage), "3 issues (1 muted, 1 unreachable)"),
            ([fine, down, muted(outage)], .dot(.unknown), "2 issues (1 muted, 1 unreachable)"),
            ([fine, works], .dot(.underMaintenance), "1 in maintenance"),
            ([fine, muted(works)], .muted, "1 muted in maintenance"),
            ([fine, works, muted(works)], .dot(.underMaintenance), "2 in maintenance (1 muted)"),
            ([fine, works, muted(outage)], .dot(.underMaintenance), "1 in maintenance, 1 muted issue"),
            ([fine, works, down], .dot(.underMaintenance), "1 in maintenance, 1 unreachable"),
            ([fine, muted(outage), muted(works)], .muted, "1 muted issue"),
            ([fine, outage, works, muted(works)], .dot(.partialOutage), "1 issue"),
            ([down, muted(down)], .dot(.unknown), "2 unreachable"),
            ([offline, muted(offline)], .offline, "Offline"),
        ]
        for (services, mark, text) in cases {
            watch(services)
            XCTAssertEqual(manager.statusSummary?.text, text)
            XCTAssertEqual(manager.statusSummary?.mark, mark, text)
        }
    }

    func testShortSummaryDropsTheNotes() {
        let works = Watched(status: .underMaintenance), down = Watched(status: .operational, error: .network(.timedOut))
        watch([works, Watched(status: .underMaintenance, muted: true), down, Watched(status: .majorOutage, muted: true), Watched(status: .operational)])
        XCTAssertEqual(manager.statusSummary?.text, "2 in maintenance (1 muted), 2 issues (1 muted, 1 unreachable)")
        XCTAssertEqual(manager.statusSummary?.shortText, "2 in maintenance, 2 issues")
    }

    func testAnIssueOutranksMaintenanceInAnyOrder() {
        for issue in [ComponentStatus.degradedPerformance, .unknown] {
            let services = [Watched(status: issue), Watched(status: .underMaintenance)]
            for order in [services, services.reversed()] {
                watch(order)
                XCTAssertEqual(manager.worstStatus, issue)
                XCTAssertEqual(manager.statusSummary?.mark, .dot(issue))
                XCTAssertEqual(manager.statusSummary?.text, "1 issue")
            }
        }
    }

    func testTooltipFollowsMuteAndRemove() {
        let manager = StatusManager(defaults: UserDefaults(suiteName: "tooltip-\(UUID().uuidString)")!)
        self.manager = manager
        manager.providers = []
        XCTAssertEqual(manager.menuBarTooltip, "Nazar", "Nothing has been checked yet")

        watch([Watched(status: .majorOutage), Watched(status: .partialOutage), Watched(status: .partialOutage)])
        var tooltips: [String] = []
        manager.onStatusRecalculated = { [unowned manager] in tooltips.append(manager.menuBarTooltip) }
        // The worst status stays a major outage throughout.
        manager.toggleMute(for: manager.providers[1])
        manager.toggleMute(for: manager.providers[1])
        manager.removeProvider(manager.providers[2])
        XCTAssertEqual(tooltips, ["Nazar — 3 issues (1 muted)", "Nazar — 3 issues", "Nazar — 2 issues"])
    }

    // MARK: - Refresh coalescing

    func testPollAllCoalescesWhenAlreadyRefreshing() {
        // Simulate an in-flight refresh. A second call must no-op rather than
        // spawn an overlapping task group.
        manager.isRefreshing = true
        manager.pollAll()
        XCTAssertTrue(manager.isRefreshing,
                      "Second pollAll must not reset the flag nor start a new cycle")
    }

    // MARK: - Muted providers

    func testWorstStatusExcludesMutedProviders() {
        let mutedId = UUID()
        let normalId = UUID()

        manager.providers = [
            Provider(name: "Muted", baseURL: "https://a.com", isMuted: true),
        ]
        // Override the provider id to match snapshot — we need to create with known id
        // Since Provider generates its own UUID, we set up providers with isMuted
        // and use matching ids in snapshots
        let mutedProvider = manager.providers[0]

        manager.snapshots = [
            makeSnapshot(id: mutedProvider.id, status: .majorOutage),
            makeSnapshot(id: normalId, status: .operational),
        ]
        manager.recalcWorstStatus()
        XCTAssertEqual(manager.worstStatus, .operational,
                       "Muted provider's major outage should be excluded")
    }

    // MARK: - onWorstStatusChanged callback

    func testOnWorstStatusChangedCallback() {
        var callbackStatuses: [ComponentStatus] = []
        manager.onWorstStatusChanged = { status in
            callbackStatuses.append(status)
        }

        // Set initial state to operational
        manager.worstStatus = .operational
        manager.snapshots = [makeSnapshot(status: .majorOutage)]
        manager.recalcWorstStatus()

        XCTAssertEqual(callbackStatuses, [.majorOutage],
                       "Callback should fire when status changes")
    }

    func testOnWorstStatusChangedDoesNotFireWhenUnchanged() {
        var callCount = 0
        manager.onWorstStatusChanged = { _ in
            callCount += 1
        }

        manager.worstStatus = .operational
        manager.snapshots = [makeSnapshot(status: .operational)]
        manager.recalcWorstStatus()

        XCTAssertEqual(callCount, 0,
                       "Callback should not fire when status stays the same")
    }
}

final class PollErrorTests: XCTestCase {
    func testMovedOrChangedPageSuggestsWrongEntry() {
        let errors: [PollError] = [.http(404), .http(410), .http(301), .formatNotRecognized, .feedNotParsed, .followedComponentsMissing]
        for error in errors {
            XCTAssertTrue(error.suggestsWrongEntry(othersWorking: false), error.message)
        }
    }

    func testConnectionAndTemporaryFailuresDoNot() {
        let errors: [PollError] = [
            .network(.notConnectedToInternet), .network(.timedOut), .network(.cannotConnectToHost),
            .network(.secureConnectionFailed), .http(403), .http(429), .http(500), .http(503),
            .temporarilyUnavailable, .unreadable,
        ]
        for error in errors {
            XCTAssertFalse(error.suggestsWrongEntry(othersWorking: true), error.message)
        }
    }

    func testOnlyAMissingConnectionIsOffline() {
        for code in [URLError.Code.notConnectedToInternet, .dataNotAllowed] {
            XCTAssertTrue(PollError.network(code).isOffline)
        }
        for error in [PollError.http(503), .network(.networkConnectionLost), .network(.timedOut), .network(.cannotFindHost), .formatNotRecognized] {
            XCTAssertFalse(error.isOffline, error.message)
        }
    }

    func testUnknownHostCountsOnlyWhileAnotherServiceWorks() {
        XCTAssertTrue(PollError.network(.cannotFindHost).suggestsWrongEntry(othersWorking: true))
        XCTAssertFalse(PollError.network(.cannotFindHost).suggestsWrongEntry(othersWorking: false))
    }
}

final class ServiceProblemTests: XCTestCase {
    private func query(_ url: URL) -> [String: String] {
        let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        return Dictionary(uniqueKeysWithValues: items.map { ($0.name, $0.value ?? "") })
    }

    func testPrefillsServiceAndStatusPage() {
        let url = ServiceProblem.url(name: "Weights & Biases", statusURL: URL(string: "https://status.example.com/a?b=c&d=e"))
        let query = query(url)
        XCTAssertTrue(url.absoluteString.hasPrefix("https://github.com/moollaza/nazar/issues/new?"))
        XCTAssertEqual(query["template"], "service_problem.yml")
        XCTAssertEqual(query["title"], "[Catalog]: Weights & Biases")
        XCTAssertEqual(query["service-name"], "Weights & Biases")
        XCTAssertEqual(query["status-url"], "https://status.example.com/a?b=c&d=e")
    }

    func testLeavesServiceFieldsOutWhenUnknown() {
        let query = query(ServiceProblem.url())
        XCTAssertEqual(query["template"], "service_problem.yml")
        XCTAssertNil(query["title"])
        XCTAssertNil(query["service-name"])
        XCTAssertNil(query["status-url"])
    }
}
