import AppKit
import SwiftUI
import XCTest
@testable import StatusMonitor

@MainActor
final class ServiceDetailViewTests: XCTestCase {
    /// The All / Issues Only toggle must get at least its own width. Squeezed
    /// below it, AppKit can draw the control past its frame, off the panel's
    /// right edge, so the width check is what catches that bug.
    func testFilterToggleFitsInPanel() throws {
        let snapshot = ProviderSnapshot(
            id: UUID(),
            name: "Example",
            overallStatus: .degradedPerformance,
            components: [
                ComponentSnapshot(id: "api", name: "API", status: .degradedPerformance),
                ComponentSnapshot(id: "web", name: "Website", status: .operational),
            ],
            activeIncidents: [],
            lastUpdated: Date(),
            error: nil
        )
        let host = NSHostingView(rootView: ServiceDetailView(snapshot: snapshot, onBack: {})
            .frame(width: 420, height: 520))
        host.frame = NSRect(x: 0, y: 0, width: 420, height: 520)
        // Layout needs the host in a window.
        let window = NSWindow(contentRect: host.frame, styleMask: .borderless, backing: .buffered, defer: false)
        window.contentView = host
        host.layoutSubtreeIfNeeded()

        let toggle = try XCTUnwrap(segmentedControl(in: host), "no segmented control in the detail view")
        let frame = toggle.convert(toggle.bounds, to: host)
        XCTAssertGreaterThanOrEqual(frame.width, toggle.intrinsicContentSize.width, "toggle squeezed below its own width")
        XCTAssertTrue(host.bounds.contains(frame), "toggle frame \(frame) leaves the panel \(host.bounds)")
    }

    private func segmentedControl(in view: NSView) -> NSSegmentedControl? {
        if let control = view as? NSSegmentedControl { return control }
        for subview in view.subviews {
            if let control = segmentedControl(in: subview) { return control }
        }
        return nil
    }
}
