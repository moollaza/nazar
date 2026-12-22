import SwiftUI
import UserNotifications
import OSLog
#if !MAS
import Sparkle
#endif

private let logger = Logger(subsystem: Bundle.main.bundleIdentifier ?? "StatusMonitor", category: "ui")

@main
struct StatusMonitorApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var appDelegate

    var body: some Scene {
        // Empty scene — we manage all windows ourselves
        Settings {
            EmptyView()
        }
    }
}

/// Start each UI test clean so onboarding and provider state don't leak
/// across tests. -UITestKeepState skips the reset, so a relaunch inside one
/// test can prove what the previous launch saved. -UITestFirstRun leaves
/// onboarding incomplete.
private func resetDefaultsForUITests(arguments args: [String]) {
    guard args.contains("-UITestMode") else { return }
    if !args.contains("-UITestKeepState") {
        UserDefaults.standard.removePersistentDomain(forName: Bundle.main.bundleIdentifier ?? "com.moollapps.StatusMonitor")
    }
    if !args.contains("-UITestFirstRun") {
        UserDefaults.standard.set(true, forKey: "hasCompletedOnboarding")
    }
}

// MARK: - Floating Panel (replaces NSPopover for clean rectangle, no arrow)

class FloatingPanel: NSPanel {
    override var canBecomeKey: Bool { true }

    init(contentRect: NSRect) {
        super.init(
            contentRect: contentRect,
            styleMask: [.nonactivatingPanel, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        isFloatingPanel = true
        level = .popUpMenu
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        isReleasedWhenClosed = false
        hidesOnDeactivate = false

        // Visual effect for native macOS panel look
        let visualEffect = NSVisualEffectView(frame: contentRect)
        visualEffect.material = .popover
        visualEffect.state = .active
        visualEffect.wantsLayer = true
        visualEffect.layer?.cornerRadius = Self.cornerRadius
        visualEffect.layer?.masksToBounds = true
        // The layer mask clips subviews only. The blurred backdrop and the
        // window shadow follow maskImage, so without it a square corner shows
        // behind the rounded one over other windows.
        visualEffect.maskImage = Self.roundedMask(radius: Self.cornerRadius)
        contentView = visualEffect
    }

    private static let cornerRadius: CGFloat = 10

    private static func roundedMask(radius: CGFloat) -> NSImage {
        let edge = radius * 2 + 1
        let image = NSImage(size: NSSize(width: edge, height: edge), flipped: false) { rect in
            NSColor.black.setFill()
            NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius).fill()
            return true
        }
        image.capInsets = NSEdgeInsets(top: radius, left: radius, bottom: radius, right: radius)
        image.resizingMode = .stretch
        return image
    }

    // Close on Escape key
    override func keyDown(with event: NSEvent) {
        if event.keyCode == 53 { // Escape
            close()
        } else {
            super.keyDown(with: event)
        }
    }
}

@MainActor
class AppDelegate: NSObject, NSApplicationDelegate {
    var statusItem: NSStatusItem!
    var panel: FloatingPanel!
    // Built after the UI-test reset: StatusManager reads saved providers in
    // its initializer, so a later reset would leave the previous test's
    // services loaded.
    let statusManager: StatusManager = {
        resetDefaultsForUITests(arguments: ProcessInfo.processInfo.arguments)
        return StatusManager()
    }()
    #if !MAS
    let updater = Updater()
    #endif
    private var eventMonitor: Any?
    private var localEventMonitor: Any?
    private var settingsWindow: NSWindow?

    var isPanelShown: Bool { panel?.isVisible ?? false }

    func applicationDidFinishLaunching(_ notification: Notification) {
        logger.info("App launching")

        // Launch arguments for UI tests. A menu-bar app is hard to drive via
        // XCUITest because the status item lives in a separate process; these
        // hooks let tests land directly on an inspectable window.
        let args = ProcessInfo.processInfo.arguments
        let uiTestMode = args.contains("-UITestMode")

        UserDefaults.standard.register(defaults: ["notificationsEnabled": true])
        // Menu-bar apps use .accessory in production (no Dock icon, no foreground
        // state). That isolation prevents XCUITest from enumerating windows, so
        // we promote to .regular during UI tests — the status item still shows,
        // but the app becomes a regular foreground process the test harness
        // can drive.
        NSApp.setActivationPolicy(uiTestMode ? .regular : .accessory)

        NotificationService.shared.setup()
        // Ask for notification permission once there is something to alert
        // about. A fresh install has no services, so the prompt waits until
        // the first one is added. The system shows the prompt only once;
        // later calls just return the saved answer.
        if !statusManager.providers.isEmpty {
            NotificationService.shared.requestPermission()
        }
        statusManager.onProviderAdded = {
            NotificationService.shared.requestPermission()
        }

        setUpMenuBarItemAndPanel()

        // Keyboard shortcut: Cmd+R to refresh (only when panel is shown)
        localEventMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, self.isPanelShown else { return event }
            if event.modifierFlags.contains(.command) && event.charactersIgnoringModifiers == "r" {
                self.statusManager.refreshNow()
                return nil
            }
            return event
        }

        // Start polling
        statusManager.startPolling()
        // Debug builds stay on the bundled catalog, so local catalog edits
        // show up and tests do not depend on the network.
        #if !DEBUG
        statusManager.catalogStore.startRefreshing()
        #endif

        // Notification tap → open panel and deep-link to service
        NotificationService.shared.onNotificationTapped = { [weak self] providerId in
            if self?.isPanelShown != true {
                self?.togglePanel()
            }
            if let providerId {
                NotificationCenter.default.post(
                    name: .deepLinkToProvider,
                    object: nil,
                    userInfo: ["providerId": providerId]
                )
            }
        }

        #if !MAS
        // Release builds only: Debug and UI-test runs leave the updater
        // stopped, which also disables "Check for Updates…".
        updater.startIfNeeded(arguments: args)

        NotificationService.shared.onUpdateNotificationTapped = { [weak self] in
            self?.updater.checkForUpdates()
        }
        #endif

        // Status changes → update menu bar icon
        statusManager.onWorstStatusChanged = { [weak self] status in
            self?.updateMenuBarIcon(for: status)
            self?.updateTooltip()
        }

        // Update tooltip after every poll cycle (not just worst-status changes)
        statusManager.onPollCycleComplete = { [weak self] in
            guard let self else { return }
            self.updateTooltip()
            if self.isPanelShown { self.statusManager.markRecoveriesSeen() }
            NotificationService.shared.refreshAuthorizationStatusIfStale()
        }

        // First launch → auto-open panel (slight delay so menu bar button window is ready)
        if !UserDefaults.standard.bool(forKey: "hasCompletedOnboarding") {
            logger.info("First launch — opening panel")
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
                self?.togglePanel()
            }
        }

        #if DEBUG
        NotificationCenter.default.addObserver(forName: .simulateStatus, object: nil, queue: .main) { [weak self] notification in
            guard let id = notification.userInfo?["id"] as? UUID,
                  let status = notification.userInfo?["status"] as? ComponentStatus,
                  let self = self else { return }
            Task { @MainActor in
                if let idx = self.statusManager.snapshots.firstIndex(where: { $0.id == id }) {
                    let oldStatus = self.statusManager.snapshots[idx].overallStatus
                    let name = self.statusManager.snapshots[idx].name
                    self.statusManager.snapshots[idx] = ProviderSnapshot(
                        id: id,
                        name: name,
                        overallStatus: status,
                        components: self.statusManager.snapshots[idx].components,
                        activeIncidents: self.statusManager.snapshots[idx].activeIncidents,
                        lastUpdated: Date(),
                        error: nil
                    )
                    self.statusManager.recordRecovery(for: id, from: oldStatus, to: status)
                    if self.isPanelShown { self.statusManager.markRecoveriesSeen() }
                    self.statusManager.recalcWorstStatus()
                    // Fire notification on simulated status change
                    if oldStatus != status {
                        NotificationService.shared.notify(
                            providerId: id,
                            provider: name,
                            from: oldStatus,
                            to: status,
                            incident: nil
                        )
                    }
                    logger.debug("Simulated status: \(status.label)")
                }
            }
        }
        #endif

        logger.info("App launch complete — \(self.statusManager.providers.count) providers")

        // UI tests: auto-open the window they need so we don't have to drive
        // the status bar item via Accessibility APIs (which don't work in CI).
        if args.contains("-UITestOpenSettings") {
            DispatchQueue.main.async { [weak self] in self?.openSettings() }
        }
        if args.contains("-UITestOpenSettingsAt") {
            if let idx = args.firstIndex(of: "-UITestOpenSettingsAt"),
               idx + 1 < args.count,
               let tab = SettingsTab(rawValue: args[idx + 1]) {
                DispatchQueue.main.async { [weak self] in self?.openSettings(tab: tab) }
            }
        }
    }

    /// A menu bar app has no window and no Dock icon. If the menu bar hides
    /// the status item (notch overflow, a menu bar manager, or the macOS
    /// "Allow in Menu Bar" setting), opening the app again from Finder,
    /// Spotlight, or Launchpad is the only way back in. Show the panel.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !isPanelShown {
            togglePanel()
        }
        return false
    }

    /// Creates the menu bar icon and the panel it toggles.
    func setUpMenuBarItemAndPanel() {
        // Menu bar item
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        updateMenuBarIcon(for: .operational)

        // At launch the status item's window is still settling into the menu
        // bar; a panel positioned before it lands opens far below the icon.
        // Follow the icon so the first-run panel ends up under it.
        if let buttonWindow = statusItem.button?.window {
            NotificationCenter.default.addObserver(
                forName: NSWindow.didMoveNotification, object: buttonWindow, queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self, self.isPanelShown else { return }
                    self.positionPanel()
                }
            }
        }

        if let button = statusItem.button {
            button.action = #selector(handleStatusBarClick)
            button.target = self
            button.sendAction(on: [.leftMouseUp, .rightMouseUp])
            button.toolTip = "Nazar — All operational"
        }

        // Floating panel (clean rectangle, no popover arrow)
        let panelSize = NSSize(width: 420, height: 520)
        panel = FloatingPanel(contentRect: NSRect(origin: .zero, size: panelSize))

        let hostingView = NSHostingView(
            rootView: DashboardView(onOpenSettings: { [weak self] tab in
                self?.openSettings(tab: tab)
            })
            .environment(statusManager)
            .environment(statusManager.catalogStore)
        )
        hostingView.frame = NSRect(origin: .zero, size: panelSize)

        // Add hosting view as subview of the visual effect view
        if let visualEffect = panel.contentView as? NSVisualEffectView {
            hostingView.autoresizingMask = [.width, .height]
            visualEffect.addSubview(hostingView)
        }

        // Close panel on outside click
        eventMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] event in
            // A global event has no window, so its location is in screen coordinates.
            MainActor.assumeIsolated { self?.closePanelForOutsideClick(at: event.locationInWindow) }
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        if let monitor = eventMonitor {
            NSEvent.removeMonitor(monitor)
            eventMonitor = nil
        }
        if let monitor = localEventMonitor {
            NSEvent.removeMonitor(monitor)
            localEventMonitor = nil
        }
    }

    // MARK: - Settings Window

    func openSettings(tab: SettingsTab = .services) {
        // The panel floats at pop-up-menu level and only closes on clicks
        // outside the app, so left open it would sit on top of Settings.
        panel?.close()

        // Reuse the existing window regardless of visibility so tab selection
        // and other state persist across close/reopen. With
        // `isReleasedWhenClosed = false` the window lives as long as
        // settingsWindow retains it.
        if let window = settingsWindow {
            SettingsInitialTab.value = tab
            NotificationCenter.default.post(name: .settingsTabRequested, object: nil, userInfo: ["tab": tab])
            window.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }

        SettingsInitialTab.value = tab
        #if MAS
        let checkForUpdates: (() -> Void)? = nil
        #else
        let checkForUpdates: (() -> Void)? = { [weak self] in self?.updater.checkForUpdates() }
        #endif
        let settingsView = SettingsView(onCheckForUpdates: checkForUpdates)
            .environment(statusManager)
            .environment(statusManager.catalogStore)

        let controller = NSHostingController(rootView: settingsView)
        let window = NSWindow(contentViewController: controller)
        window.title = "Nazar Settings"
        window.styleMask = [.titled, .closable, .resizable]
        window.setContentSize(NSSize(width: 680, height: 480))
        window.minSize = NSSize(width: 580, height: 400)
        window.center()
        window.isReleasedWhenClosed = false
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        settingsWindow = window

        logger.info("Settings window opened")
    }

    // MARK: - Menu Bar Icon

    func updateMenuBarIcon(for status: ComponentStatus) {
        statusItem?.button?.image = status.menuBarImage
    }

    private func updateTooltip() {
        let degradedCount = statusManager.snapshots
            .filter { $0.error == nil && $0.overallStatus != .operational }
            .count
        if degradedCount == 0 {
            statusItem.button?.toolTip = "Nazar — All operational"
        } else {
            let s = degradedCount == 1 ? "service" : "services"
            statusItem.button?.toolTip = "Nazar — \(degradedCount) \(s) degraded"
        }
    }

    // MARK: - Panel Positioning & Toggle

    @objc func handleStatusBarClick() {
        guard let event = NSApp.currentEvent else {
            togglePanel()
            return
        }
        if event.type == .rightMouseUp {
            // The outside-click monitor skips the icon, so close the panel here.
            if isPanelShown { panel.close() }
            showContextMenu()
        } else {
            togglePanel()
        }
    }

    @objc func togglePanel() {
        if isPanelShown {
            panel.close()
        } else {
            positionPanel()
            panel.makeKeyAndOrderFront(nil)
            panel.invalidateShadow()
            NSApp.activate(ignoringOtherApps: true)
            statusManager.markRecoveriesSeen()
        }
    }

    /// Closes the panel for a mouse-down outside the app. The menu bar icon
    /// is not "outside": its mouse-down can reach the global monitor before
    /// the icon's own mouse-up action runs, and closing here would let that
    /// action open the panel again.
    func closePanelForOutsideClick(at screenPoint: NSPoint) {
        guard isPanelShown else { return }
        // Unlike NSRect.contains, NSMouseInRect includes the top edge, which is
        // where a pointer pushed against the top of the screen clicks.
        if let iconWindow = statusItem.button?.window, iconWindow.isVisible,
           NSMouseInRect(screenPoint, iconWindow.frame, false) { return }
        panel.close()
    }

    private func positionPanel() {
        let panelSize = panel.frame.size

        // When the status item is hidden, its button has no on-screen frame.
        // Fall back to the top-right corner of the main screen, where the
        // icon would normally be.
        guard let button = statusItem.button,
              let buttonWindow = button.window,
              let buttonScreen = buttonWindow.screen,
              buttonWindow.isVisible else {
            let screenFrame = NSScreen.main?.visibleFrame ?? .zero
            panel.setFrameOrigin(NSPoint(
                x: screenFrame.maxX - panelSize.width - 8,
                y: screenFrame.maxY - panelSize.height - 4
            ))
            return
        }

        let buttonFrame = buttonWindow.convertToScreen(button.convert(button.bounds, to: nil))
        let screenFrame = buttonScreen.visibleFrame

        // Center panel horizontally below the menu bar icon
        var x = buttonFrame.midX - panelSize.width / 2
        let y = buttonFrame.minY - panelSize.height - 4 // 4pt gap below menu bar

        // Clamp to screen edges with 8pt margin
        x = max(screenFrame.minX + 8, min(x, screenFrame.maxX - panelSize.width - 8))

        panel.setFrameOrigin(NSPoint(x: x, y: y))
    }

    // MARK: - Right-Click Menu

    /// Built separately from `showContextMenu` so tests can inspect it without
    /// driving the status bar item.
    func makeContextMenu() -> NSMenu {
        let menu = NSMenu()

        menu.addItem(withTitle: "About Nazar", action: #selector(showAbout), keyEquivalent: "")
        menu.addItem(.separator())
        menu.addItem(withTitle: "Preferences…", action: #selector(openPreferencesAction), keyEquivalent: ",")
        menu.addItem(withTitle: "Send Feedback…", action: #selector(openFeedbackAction), keyEquivalent: "")
        menu.addItem(.separator())
        menu.addItem(withTitle: "Quit Nazar", action: #selector(quitApp), keyEquivalent: "q")

        for item in menu.items {
            item.target = self
        }

        #if !MAS
        // Added after the loop above: this one targets Sparkle's controller,
        // not the app delegate. Title flips to "Update Available…" when a
        // background check has already found something.
        let updateItem = NSMenuItem(
            title: updater.menuItemTitle,
            action: #selector(SPUStandardUpdaterController.checkForUpdates(_:)),
            keyEquivalent: ""
        )
        updateItem.target = updater.controller
        updateItem.isEnabled = updater.canCheckForUpdates
        menu.insertItem(updateItem, at: 1)
        #endif

        return menu
    }

    private func showContextMenu() {
        let menu = makeContextMenu()

        statusItem.menu = menu
        statusItem.button?.performClick(nil)
        DispatchQueue.main.async { [weak self] in
            self?.statusItem.menu = nil
        }
    }

    @objc private func showAbout() {
        NSApp.activate(ignoringOtherApps: true)
        NSApp.orderFrontStandardAboutPanel(options: [
            .applicationName: "Nazar",
            .applicationVersion: Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "1.0",
            .version: Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "1",
            .credits: NSAttributedString(
                string: "Made by MoollApps\nhttps://usenazar.com\nhttps://github.com/moollaza/nazar",
                attributes: [.font: NSFont.systemFont(ofSize: 11), .foregroundColor: NSColor.secondaryLabelColor]
            ),
        ])
    }

    @objc private func openPreferencesAction() {
        openSettings()
    }

    @objc private func openFeedbackAction() {
        openSettings(tab: .feedback)
    }

    @objc private func quitApp() {
        NSApp.terminate(nil)
    }
}
