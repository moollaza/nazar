import AppKit
import SwiftUI
import XCTest
@testable import StatusMonitor

@MainActor
final class ServiceDetailViewTests: XCTestCase {
    /// A healthy service opens on All, one with an issue on Issues Only.
    func testFilterToggleFitsInPanel() throws {
        for status in [ComponentStatus.operational, .degradedPerformance] {
            let snapshot = ProviderSnapshot(
                id: UUID(),
                name: "Example",
                overallStatus: status,
                components: [ComponentSnapshot(id: "api", name: "API", status: status)],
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
