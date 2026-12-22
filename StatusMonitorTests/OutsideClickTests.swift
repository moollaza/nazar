import XCTest
@testable import StatusMonitor

/// Clicks on the menu bar icon belong to the icon's own toggle, so the
/// outside-click handler must leave the panel alone for them. Otherwise a
/// click closes the panel on mouse-down and the icon reopens it on mouse-up.
@MainActor
final class OutsideClickTests: XCTestCase {

    private var delegate: AppDelegate!
    private var iconFrame: NSRect { delegate.statusItem.button?.window?.frame ?? .zero }

    override func setUp() async throws {
        // A delegate with its own icon and panel. The host app's delegate sits
        // behind SwiftUI's adaptor and is not reachable from tests.
        delegate = AppDelegate()
        delegate.setUpMenuBarItemAndPanel()
        delegate.togglePanel()
        XCTAssertTrue(delegate.isPanelShown)

        // The icon's window has no height until macOS places it in the menu bar.
        let deadline = ContinuousClock.now + .seconds(5)
        while iconFrame.height == 0, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertGreaterThan(iconFrame.height, 0, "The menu bar icon was never placed")
    }

    override func tearDown() async throws {
        if delegate.isPanelShown { delegate.togglePanel() }
        delegate.applicationWillTerminate(Notification(name: NSApplication.willTerminateNotification))
        NSStatusBar.system.removeStatusItem(delegate.statusItem)
        delegate = nil
    }

    func testClickOnTheMenuBarIconDoesNotCloseThePanel() {
        delegate.closePanelForOutsideClick(at: NSPoint(x: iconFrame.midX, y: iconFrame.midY))

        XCTAssertTrue(delegate.isPanelShown)
    }

    func testClickOnTheTopEdgeOfTheMenuBarIconDoesNotCloseThePanel() {
        delegate.closePanelForOutsideClick(at: NSPoint(x: iconFrame.midX, y: iconFrame.maxY))

        XCTAssertTrue(delegate.isPanelShown)
    }

    func testClickJustBelowTheMenuBarIconClosesThePanel() {
        delegate.closePanelForOutsideClick(at: NSPoint(x: iconFrame.midX, y: iconFrame.minY - 1))

        XCTAssertFalse(delegate.isPanelShown)
    }
}
