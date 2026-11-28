import XCTest
@testable import StatusMonitor

/// Clicks on the menu bar icon belong to the icon's own toggle, so the
/// outside-click handler must leave the panel alone for them. Otherwise a
/// click closes the panel on mouse-down and the icon reopens it on mouse-up.
@MainActor
final class OutsideClickTests: XCTestCase {

    private var delegate: AppDelegate!
    private var icon: NSRect!

    override func setUp() async throws {
        // A delegate with its own icon and panel. The host app's delegate sits
        // behind SwiftUI's adaptor and is not reachable from tests.
        delegate = AppDelegate()
        delegate.setUpMenuBarItemAndPanel()
        icon = try XCTUnwrap(delegate.statusButtonScreenFrame, "The menu bar icon should be on screen")
        delegate.togglePanel()
        XCTAssertTrue(delegate.isPanelShown)
    }

    override func tearDown() async throws {
        if delegate.isPanelShown { delegate.togglePanel() }
        delegate.applicationWillTerminate(Notification(name: NSApplication.willTerminateNotification))
        NSStatusBar.system.removeStatusItem(delegate.statusItem)
        delegate = nil
    }

    func testClickOnTheMenuBarIconDoesNotCloseThePanel() {
        delegate.closePanelForOutsideClick(at: NSPoint(x: icon.midX, y: icon.midY))

        XCTAssertTrue(delegate.isPanelShown)
    }

    func testClickJustBelowTheMenuBarIconClosesThePanel() {
        delegate.closePanelForOutsideClick(at: NSPoint(x: icon.midX, y: icon.minY - 1))

        XCTAssertFalse(delegate.isPanelShown)
    }
}
