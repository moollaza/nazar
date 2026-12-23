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

    private func segmentedControl(in view: NSView) -> NSSegmentedControl? {
        if let control = view as? NSSegmentedControl { return control }
        for subview in view.subviews {
            if let control = segmentedControl(in: subview) { return control }
        }
        return nil
    }
}
