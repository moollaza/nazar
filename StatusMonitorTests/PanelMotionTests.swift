import AppKit
import XCTest
@testable import StatusMonitor

@MainActor
final class PanelMotionTests: XCTestCase {
    private let a = UUID(), b = UUID()
    private var pointer = PanelMotion.Pointer()
    private lazy var motion = PanelMotion { [unowned self] in pointer }

    /// Both services work and are in view.
    private func start() {
        motion.follow([a: .operational, b: .operational], waits: true, slides: true)
        motion.visibleRows = [a, b]
    }

    private func waitUntil(_ what: String, _ isTrue: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(10)
        while !isTrue() {
            guard ContinuousClock.now < deadline else { return XCTFail("Timed out: \(what)") }
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    private func holdMainThread(for seconds: TimeInterval) { Thread.sleep(forTimeInterval: seconds) }

    func testAChangedRowWaitsThenSlidesOverTheOthers() async throws {
        start()
        motion.follow([a: .operational, b: .majorOutage], waits: true, slides: true)
        XCTAssertEqual(motion.ranks[b], .operational, "The row moved before its change could show")
        XCTAssertEqual(motion.lifted, [b])

        try await waitUntil("the row moves") { motion.ranks[b] == .majorOutage }
        XCTAssertEqual(motion.lifted, [b], "The row dropped under the others as it started to move")
        try await waitUntil("the row lands") { motion.lifted.isEmpty }
    }

    func testAChangeShowsForAMomentAfterAStall() async throws {
        start()
        motion.follow([a: .operational, b: .majorOutage], waits: true, slides: true)
        try await Task.sleep(for: .milliseconds(10))
        holdMainThread(for: PanelMotion.pause * 2)
        try await Task.sleep(for: .milliseconds(20))
        XCTAssertEqual(motion.ranks[b], .operational, "The row moved before its change could show")
        try await waitUntil("the row moves") { motion.ranks[b] == .majorOutage }
    }

    func testChangesCloseTogetherMoveTogether() async throws {
        start()
        motion.follow([a: .operational, b: .majorOutage], waits: true, slides: true)
        try await Task.sleep(for: .seconds(PanelMotion.pause / 2))
        motion.follow([a: .degradedPerformance, b: .majorOutage], waits: true, slides: true)
        XCTAssertEqual(motion.lifted, [a, b])

        try await waitUntil("a row moves") { motion.ranks[a] != .operational || motion.ranks[b] != .operational }
        XCTAssertEqual(motion.ranks, [a: .degradedPerformance, b: .majorOutage])
    }

    func testRowsMoveAtOnceWhenNothingShouldWait() {
        start()
        motion.follow([a: .operational, b: .majorOutage], waits: true, slides: true)
        motion.follow([a: .operational, b: .majorOutage], waits: false, slides: true)
        XCTAssertEqual(motion.ranks[b], .majorOutage)
        XCTAssertEqual(motion.lifted, [])
    }

    func testARowOutOfViewMovesAtOnce() {
        start()
        motion.visibleRows = [a]
        motion.follow([a: .degradedPerformance, b: .majorOutage], waits: true, slides: true)
        XCTAssertEqual(motion.ranks, [a: .operational, b: .majorOutage])
        XCTAssertEqual(motion.lifted, [a])
    }

    func testARowOutOfViewWaitsForAPointerOverThePanel() async throws {
        start()
        motion.visibleRows = [a]
        pointer = .init(location: .zero, isDown: true)
        motion.follow([a: .operational, b: .majorOutage], waits: true, slides: true)
        try await Task.sleep(for: .seconds(PanelMotion.pause * 2.5))
        XCTAssertEqual(motion.ranks[b], .operational, "The rows in view moved under a click")

        pointer.isDown = false
        try await waitUntil("the row moves after the click") { motion.ranks[b] == .majorOutage }
        XCTAssertEqual(motion.lifted, [], "A row out of view must not slide")
    }

    func testRowsWaitButDontSlideWithoutMotion() async throws {
        start()
        motion.follow([a: .operational, b: .majorOutage], waits: true, slides: false)
        XCTAssertEqual(motion.ranks[b], .operational, "The row moved before its change could show")
        XCTAssertEqual(motion.lifted, [])
        try await waitUntil("the row moves") { motion.ranks[b] == .majorOutage }
        XCTAssertEqual(motion.lifted, [])
    }

    func testNewAndRemovedServicesTakeTheirPlaceAtOnce() {
        start()
        let c = UUID()
        motion.follow([a: .operational, c: .majorOutage], waits: true, slides: true)
        XCTAssertEqual(motion.ranks, [a: .operational, c: .majorOutage])
        XCTAssertEqual(motion.lifted, [])
    }

    func testRowsWaitForTheMouseButton() async throws {
        start()
        pointer.isDown = true
        motion.follow([a: .operational, b: .majorOutage], waits: true, slides: true)
        try await Task.sleep(for: .seconds(PanelMotion.pause * 2.5))
        XCTAssertEqual(motion.ranks[b], .operational)

        pointer.isDown = false
        try await waitUntil("the row moves after the click") { motion.ranks[b] == .majorOutage }
    }

    func testAPointerIsBusyWhileItMovesOverThePanel() {
        typealias Pointer = PanelMotion.Pointer
        let here = Pointer(location: .zero), there = Pointer(location: CGPoint(x: 9, y: 0)), outside = Pointer()
        XCTAssertTrue(there.isBusy(since: here))
        XCTAssertTrue(here.isBusy(since: outside))
        XCTAssertFalse(here.isBusy(since: here))
        XCTAssertFalse(outside.isBusy(since: here))
    }

    func testTheCheckPlaysOncePerRecovery() async throws {
        let first = Date(timeIntervalSince1970: 1)
        motion.playAllClear(for: first, animated: true)
        XCTAssertTrue(motion.isCheckShowing)
        try await waitUntil("the check goes away") { !motion.isCheckShowing }

        motion.playAllClear(for: first, animated: true)
        XCTAssertFalse(motion.isCheckShowing, "Going back to the list played it again")

        let second = Date(timeIntervalSince1970: 2)
        motion.playAllClear(for: second, animated: false)
        motion.playAllClear(for: second, animated: true)
        XCTAssertFalse(motion.isCheckShowing, "It played late, after Reduce Motion had skipped it")
    }

    /// The menu bar icon's symbols differ in height.
    func testThePanelKeepsItsPlaceWhenTheIconChanges() async throws {
        let delegate = AppDelegate()
        delegate.setUpMenuBarItemAndPanel()
        defer {
            if delegate.isPanelShown { delegate.togglePanel() }
            delegate.applicationWillTerminate(Notification(name: NSApplication.willTerminateNotification))
            NSStatusBar.system.removeStatusItem(delegate.statusItem)
        }
        // The icon's window starts off screen and settles into the menu bar.
        var last = NSRect.zero, steadySince = ContinuousClock.now
        try await waitUntil("the icon is in the menu bar") {
            let frame = delegate.statusItem.button?.window?.frame ?? .zero
            if frame != last { (last, steadySince) = (frame, .now) }
            return frame.minY > 0 && frame.height > 0 && steadySince.duration(to: .now) > .milliseconds(500)
        }

        var tops: Set<CGFloat> = []
        for status in [ComponentStatus.operational, .degradedPerformance, .majorOutage, .underMaintenance] {
            delegate.updateMenuBarIcon(for: status)
            delegate.statusItem.button?.window?.layoutIfNeeded()
            try await Task.sleep(for: .milliseconds(100))
            delegate.togglePanel()
            tops.insert(delegate.panel.frame.maxY)
            delegate.togglePanel()
        }
        XCTAssertEqual(tops.count, 1, "The panel's top edge moved: \(tops)")
    }
}
