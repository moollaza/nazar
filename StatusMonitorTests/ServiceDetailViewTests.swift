import AppKit
import SwiftUI
import XCTest
@testable import StatusMonitor

@MainActor
final class ServiceDetailViewTests: XCTestCase {
    /// A healthy service opens on All, one with an issue on Issues.
    func testFilterToggleFitsInPanel() throws {
        for status in [ComponentStatus.operational, .degradedPerformance] {
            let snapshot = ProviderSnapshot(
                id: UUID(),
                name: "Example",
                overallStatus: status,
                components: (1...1234).map { ComponentSnapshot(id: "\($0)", name: "API \($0)", status: status) },
                activeIncidents: [],
                lastUpdated: Date(),
                error: nil
            )
            let panel = NSRect(x: 0, y: 0, width: 420, height: 520)
            let host = NSHostingView(rootView: ServiceDetailView(snapshot: snapshot, onBack: {}))
            host.frame = panel
            // SwiftUI creates the AppKit control only inside a window.
            let window = NSWindow(contentRect: panel, styleMask: .borderless, backing: .buffered, defer: false)
            window.contentView = host
            host.layoutSubtreeIfNeeded()

            let toggle = try XCTUnwrap(segmentedControl(in: host), "no segmented control in the detail view")
            let frame = toggle.convert(toggle.bounds, to: host)
            // Given less than its own width, the toggle can run past the panel's
            // edge on macOS 27. Older versions squeeze it instead.
            XCTAssertGreaterThanOrEqual(frame.width, toggle.intrinsicContentSize.width, "\(status): toggle squeezed")
            XCTAssertTrue(panel.contains(frame), "\(status): toggle \(frame) leaves the panel \(panel)")
        }
    }

    func testEachChoiceListsWhatMatchesTheSearch() {
        let all = [("SMS, Europe", ComponentStatus.degradedPerformance), ("SMS, Asia", .operational), ("Voice", .majorOutage), ("Fax", .underMaintenance)]
            .map { ComponentSnapshot(id: $0.0, name: $0.0, status: $0.1) }
        func names(_ filter: StatusFilter, _ search: String) -> [String] { filter.components(all, matching: search).map(\.name) }
        XCTAssertEqual(names(.all, "").count, 4)
        XCTAssertEqual(names(.issuesOnly, ""), ["SMS, Europe", "Voice", "Fax"])
        XCTAssertEqual(names(.all, "sms"), ["SMS, Europe", "SMS, Asia"])
        XCTAssertEqual(names(.issuesOnly, "sms"), ["SMS, Europe"])
        XCTAssertEqual(names(.all, "zzz"), [])
    }

    func testClosedIncidentsOpenAgainOnlyForNews() {
        func levels(_ incidents: [String: ComponentStatus]) -> ActiveIncidentLevels {
            ActiveIncidentLevels(incidents: incidents.map { IncidentSnapshot(id: $0, name: $0, impact: $1, status: "", latestUpdate: nil, updatedAt: nil) })
        }
        let before = levels(["a": .partialOutage, "b": .underMaintenance])
        XCTAssertFalse(before.hasNews(since: before))
        XCTAssertFalse(levels(["a": .degradedPerformance, "b": .underMaintenance]).hasNews(since: before), "It got better")
        XCTAssertFalse(levels(["a": .partialOutage]).hasNews(since: before), "One ended")
        XCTAssertTrue(levels(["a": .majorOutage, "b": .underMaintenance]).hasNews(since: before), "It got worse")
        XCTAssertTrue(levels(["a": .partialOutage, "b": .degradedPerformance]).hasNews(since: before), "Maintenance went wrong")
        XCTAssertTrue(levels(["a": .partialOutage, "c": .degradedPerformance]).hasNews(since: before), "One joined as another ended")
        XCTAssertTrue(levels([:]).hasNews(since: before), "The next incident must not start hidden")
    }

    func testAnotherIncidentUnderAReusedIdIsNews() {
        let start = Date(timeIntervalSince1970: 1_000_000)
        func levels(postsAt minutes: [Double]) -> ActiveIncidentLevels {
            let posts = minutes.map { IncidentUpdateSnapshot(id: "\($0)", status: "", body: "", createdAt: start.addingTimeInterval($0 * 60)) }
            return ActiveIncidentLevels(incidents: [IncidentSnapshot(id: "ec2-us-east-1", name: "", impact: .partialOutage, status: "", latestUpdate: nil,
                                                                     updatedAt: posts.first?.createdAt, updates: posts, idIsReused: true)])
        }
        XCTAssertFalse(levels(postsAt: [5, 0]).hasNews(since: levels(postsAt: [0])), "An update to the same incident")
        XCTAssertTrue(levels(postsAt: [60]).hasNews(since: levels(postsAt: [5, 0])), "A later incident")
    }

    func testFooterSaysWhenThePageWasLastRead() {
        let now = Date()
        let read = now.addingTimeInterval(-150)
        XCTAssertEqual(ServiceDetailView.updatedText(read, lastCheckFailed: false, now: now), "Updated 2 min ago")
        XCTAssertEqual(ServiceDetailView.updatedText(read, lastCheckFailed: true, now: now), "Last updated 2 min ago")
        XCTAssertEqual(ServiceDetailView.updatedText(nil, lastCheckFailed: true, now: now), "Never updated")
    }

    private func segmentedControl(in view: NSView) -> NSSegmentedControl? {
        if let control = view as? NSSegmentedControl { return control }
        for subview in view.subviews {
            if let control = segmentedControl(in: subview) { return control }
        }
        return nil
    }
}

final class AWSPinnedRegionTests: XCTestCase {
    /// Rows 23 points tall, scrolled up by `offset` under a search bar that ends
    /// at 40. The first is the region's own row.
    private func pinned(offset: CGFloat) -> AWSPinnedRegion? {
        AWSPinnedRegion([AWSVisibleRow(regionId: nil, minY: 0, maxY: 40)] + (0...3).map { row in
            let top = 40 + CGFloat(row) * 23 - offset
            return AWSVisibleRow(regionId: "us-east-1", isRegionRow: row == 0, minY: top, maxY: top + 23)
        })
    }

    func testTheRegionStaysInViewWhileItsServicesAreUnderTheSearch() {
        XCTAssertNil(pinned(offset: 0), "Its own row is in view")
        XCTAssertEqual(pinned(offset: 1)?.id, "us-east-1", "From the first point, or it would slide away and jump back")
        XCTAssertEqual(pinned(offset: 23)?.id, "us-east-1")
        XCTAssertEqual(pinned(offset: 60)?.push, 0)
        XCTAssertEqual(pinned(offset: 79)?.push, -10, "The end of the list pushes it up")
        XCTAssertNil(pinned(offset: 92))
        XCTAssertNil(AWSPinnedRegion([]))
    }
}
