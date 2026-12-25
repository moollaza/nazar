// Sparkle lives in the DMG (Developer ID) flavor only. The App Store build
// defines MAS and compiles none of this — see Config/MAS.xcconfig.
#if !MAS

import AppKit
import Observation
import Sparkle
import OSLog

private let logger = Logger(subsystem: Bundle.main.bundleIdentifier ?? "StatusMonitor", category: "updater")

/// Owns Sparkle's updater controller and the "gentle reminder" state the
/// status-bar menu, gear menu, and Settings read.
///
/// Nazar runs as `.accessory`, so Sparkle's scheduled update alert would open
/// behind whatever the user is looking at. Instead we let Sparkle show its
/// window only when it already has focus, and otherwise reach the user through
/// a notification plus a changed menu title. When notifications can't appear
/// on screen, Sparkle shows its window anyway (behind other apps) and the menu
/// title still changes.
@MainActor
@Observable
final class Updater: NSObject, SPUStandardUserDriverDelegate {

    /// Created with `startingUpdater: false` so the start decision stays ours
    /// (KTD4) — Debug builds and UI-test runs never schedule a check.
    @ObservationIgnored private(set) lazy var controller = SPUStandardUpdaterController(
        startingUpdater: false,
        updaterDelegate: nil,
        userDriverDelegate: self
    )

    /// Set when a *background* check finds an update, cleared when the user
    /// engages with it. The menu title follows this.
    private(set) var updateAvailableVersion: String?

    /// Posts the "update available" notification. Injected so tests can spy.
    private let notifier: UpdateNotifying

    private var didStart = false

    /// False until the updater starts and while a background check runs, when
    /// Sparkle ignores a manual check. Mirrors Sparkle's key-value-observable
    /// property so SwiftUI sees it change.
    private(set) var canCheckForUpdates = false
    @ObservationIgnored private var canCheckObservation: NSKeyValueObservation?

    init(notifier: UpdateNotifying = NotificationService.shared) {
        self.notifier = notifier
        super.init()
    }

    /// Menu title: reflects a pending background find, otherwise the plain
    /// manual-check label.
    var menuItemTitle: String {
        updateAvailableVersion == nil ? "Check for Updates…" : "Update Available…"
    }

    /// Starts the updater if this build should run it. Sparkle ignores every
    /// check, manual ones included, until the updater starts, so in Debug and
    /// UI-test runs "Check for Updates…" stays disabled. Test the flow with a
    /// Release build (see the plan's local update rehearsal).
    func startIfNeeded(arguments: [String] = ProcessInfo.processInfo.arguments) {
        guard !didStart else { return }
        guard Self.shouldStartUpdater(isDebugBuild: Self.isDebugBuild, arguments: arguments) else {
            logger.info("Updater not started (debug or UI-test run)")
            return
        }
        canCheckObservation = controller.updater.observe(\.canCheckForUpdates, options: [.initial, .new]) { [weak self] _, change in
            // Sparkle runs on the main thread only.
            MainActor.assumeIsolated { self?.canCheckForUpdates = change.newValue ?? false }
        }
        controller.startUpdater()
        didStart = true
        logger.info("Updater started")
    }

    func checkForUpdates() {
        controller.updater.checkForUpdates()
    }

    // MARK: - Start policy (pure, so tests don't need Sparkle state)

    static var isDebugBuild: Bool {
        #if DEBUG
        true
        #else
        false
        #endif
    }

    /// Debug builds would nag the developer on every second launch, and a
    /// Sparkle window during XCUITest blocks the harness — `-UITestMode` also
    /// wipes the defaults domain Sparkle stores its schedule in.
    nonisolated static func shouldStartUpdater(isDebugBuild: Bool, arguments: [String]) -> Bool {
        if isDebugBuild { return false }
        if arguments.contains("-UITestMode") { return false }
        return true
    }

    // MARK: - SPUStandardUserDriverDelegate (gentle reminders)

    nonisolated var supportsGentleScheduledUpdateReminders: Bool { true }

    func standardUserDriverShouldHandleShowingScheduledUpdate(
        _ update: SUAppcastItem,
        andInImmediateFocus immediateFocus: Bool
    ) -> Bool {
        shouldHandleShowingScheduledUpdate(immediateFocus: immediateFocus)
    }

    /// Sparkle only lets a scheduled alert take focus when it can do so
    /// without stealing it. When it can't, we handle the reminder ourselves,
    /// but only if our notification will actually appear. Split from the
    /// delegate call so tests need no Sparkle types.
    func shouldHandleShowingScheduledUpdate(immediateFocus: Bool) -> Bool {
        immediateFocus || !notifier.canShowUpdateNotification
    }

    func standardUserDriverWillHandleShowingUpdate(
        _ handleShowingUpdate: Bool,
        forUpdate update: SUAppcastItem,
        state: SPUUserUpdateState
    ) {
        // The user asked, so Sparkle's window is already in front of them.
        guard !state.userInitiated else { return }
        let version = update.displayVersionString
        // Even when Sparkle shows its window, it may sit behind other apps, so
        // the menu title says so too. It resets once the window gets attention.
        updateAvailableVersion = version
        // Sparkle showing the window means the window has focus or a
        // notification would not appear.
        if !handleShowingUpdate {
            notifier.notifyUpdateAvailable(version: version)
        }
        logger.info("Background check found \(version, privacy: .public)")
    }

    func standardUserDriverDidReceiveUserAttention(forUpdate update: SUAppcastItem) {
        updateAvailableVersion = nil
        notifier.withdrawUpdateNotification(version: update.displayVersionString)
    }

    func standardUserDriverWillFinishUpdateSession() {
        updateAvailableVersion = nil
    }
}

#endif
