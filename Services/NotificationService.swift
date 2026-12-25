import Foundation
import UserNotifications
import AppKit
import OSLog

private let logger = Logger(subsystem: Bundle.main.bundleIdentifier ?? "StatusMonitor", category: "notifications")

/// Thin seam for tests to substitute a spy implementation. Production code
/// wires `NotificationService.shared` into StatusManager; tests inject a spy.
@MainActor
protocol NotificationServicing: AnyObject {
    /// Deliver a status-change notification.
    /// - Parameter recentChangeCount: Total status changes for this provider
    ///   in the last hour (including the current one). Values > 1 append a
    ///   "Nth change in the last hour" note to the body so the user knows
    ///   the service is flapping even though Notification Center only shows
    ///   the latest entry (notifications replace per-provider).
    func notify(providerId: UUID, provider: String, from: ComponentStatus, to: ComponentStatus, incident: String?, recentChangeCount: Int)
}

/// Seam for the Sparkle updater, which only needs the update notification.
/// Declared unconditionally (it holds no Sparkle types) so the App Store
/// build still compiles this file.
@MainActor
protocol UpdateNotifying: AnyObject {
    /// Whether an update notification would show up on screen. When it
    /// wouldn't, the updater lets Sparkle show its own window instead.
    var canShowUpdateNotification: Bool { get }
    /// Announce that a background update check found `version`.
    func notifyUpdateAvailable(version: String)
    /// Pull the announcement back once the user has engaged with the update.
    func withdrawUpdateNotification(version: String)
}

/// Where a notification tap should land. Pure value so the routing decision
/// is testable without constructing a `UNNotificationResponse`.
enum NotificationRoute: Equatable {
    case update
    case provider(UUID?)
}

class NotificationService: NSObject, UNUserNotificationCenterDelegate, NotificationServicing, UpdateNotifying {
    static let shared = NotificationService()

    /// Called when user taps a notification with the provider ID for deep-linking.
    var onNotificationTapped: (@MainActor @Sendable (_ providerId: UUID?) -> Void)?

    /// Called when the user taps an "update available" notification.
    var onUpdateNotificationTapped: (@MainActor @Sendable () -> Void)?

    /// Cached notification settings. Refreshed at launch, after
    /// `requestPermission`, and at most every few minutes while polls run, so
    /// a change in System Settings is picked up without a relaunch. Consulted
    /// before each `notify` so we don't enqueue requests that the system will
    /// silently drop.
    private var authorizationStatus: UNAuthorizationStatus = .notDetermined
    private var alertStyle: UNAlertStyle = .none
    private var lastSettingsRefresh: Date = .distantPast

    /// The init is nonisolated so the `shared` static can initialize without
    /// needing the main actor. Main-actor setup (delegate wiring, initial
    /// permission refresh) happens in `setup()`, which AppDelegate calls
    /// during `applicationDidFinishLaunching` — already on main.
    nonisolated private override init() {
        super.init()
    }

    func setup() {
        UNUserNotificationCenter.current().delegate = self
        refreshAuthorizationStatus()
    }

    /// Called after every provider poll, so it skips the XPC round trip when
    /// the cached settings are recent.
    func refreshAuthorizationStatusIfStale(now: Date = Date()) {
        guard now.timeIntervalSince(lastSettingsRefresh) >= 300 else { return }
        refreshAuthorizationStatus()
    }

    func refreshAuthorizationStatus() {
        lastSettingsRefresh = Date()
        UNUserNotificationCenter.current().getNotificationSettings { [weak self] settings in
            // Callback fires on a UN-internal queue — hop back to main before
            // touching mutable state.
            let status = settings.authorizationStatus
            let style = settings.alertStyle
            Task { @MainActor in
                self?.authorizationStatus = status
                self?.alertStyle = style
            }
        }
    }

    func requestPermission() {
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound, .badge]) { [weak self] granted, error in
            if let error = error {
                logger.error("Notification permission error: \(error.localizedDescription)")
            }
            if !granted {
                logger.warning("User denied notification permission — outage alerts will not be delivered")
            }
            Task { @MainActor in self?.refreshAuthorizationStatus() }
        }
    }

    func notify(providerId: UUID, provider: String, from: ComponentStatus, to: ComponentStatus, incident: String?, recentChangeCount: Int = 1) {
        guard UserDefaults.standard.bool(forKey: "notificationsEnabled") else {
            logger.debug("Notification suppressed (disabled in preferences)")
            return
        }

        // If we know the user denied permission, there's no point queuing the
        // request — log loudly so the dropped transition is still traceable.
        switch authorizationStatus {
        case .denied:
            logger.warning("Not posting notification for \(provider, privacy: .public): authorization denied")
            return
        case .notDetermined:
            // Permission prompt hasn't resolved yet; the add() call will itself
            // no-op. Fall through so the completion handler can log.
            break
        case .authorized, .provisional, .ephemeral:
            break
        @unknown default:
            break
        }

        let request = Self.makeRequest(
            providerId: providerId,
            provider: provider,
            from: from,
            to: to,
            incident: incident,
            recentChangeCount: recentChangeCount
        )

        UNUserNotificationCenter.current().add(request) { error in
            if let error {
                logger.error("Failed to deliver notification for \(provider, privacy: .public): \(error.localizedDescription, privacy: .public)")
            }
        }
    }

    /// Pure builder for the notification request. Extracted so tests can
    /// inspect title / body / sound / identifier / userInfo without needing
    /// to intercept UNUserNotificationCenter.
    ///
    /// Body format:
    /// - Base: "Operational → Degraded"
    /// - With incident: "Operational → Degraded — <incident>"
    /// - Flapping: "Operational → Degraded (3rd change in the last hour)"
    /// - New incident, same status: "Another incident: <incident>"
    /// - Both: "Operational → Degraded — <incident> (3rd change in the last hour)"
    nonisolated static func makeRequest(
        providerId: UUID,
        provider: String,
        from: ComponentStatus,
        to: ComponentStatus,
        incident: String?,
        recentChangeCount: Int = 1
    ) -> UNNotificationRequest {
        let content = UNMutableNotificationContent()
        content.title = "\(provider): \(to.label)"
        content.body = makeBody(from: from, to: to, incident: incident, recentChangeCount: recentChangeCount)

        // Sound: critical for outages, default for other non-green states, silent on recovery.
        if to == .majorOutage {
            content.sound = .defaultCritical
        } else if to.severity > ComponentStatus.operational.severity {
            content.sound = .default
        }

        content.userInfo = ["providerId": providerId.uuidString]

        // Stable identifier per provider so a newer notification REPLACES the
        // prior one for the same service (prevents flap-spam in Notification
        // Center when a service oscillates operational↔︎degraded). Flap
        // awareness is instead surfaced inside the body via recentChangeCount.
        return UNNotificationRequest(
            identifier: "status-\(providerId.uuidString)",
            content: content,
            trigger: nil
        )
    }

    nonisolated static func makeBody(from: ComponentStatus, to: ComponentStatus, incident: String?, recentChangeCount: Int) -> String {
        // Leave ~60 chars for the arrow + labels + flap suffix.
        let trimmedIncident = incident.map { String($0.prefix(140)) }
        // The level the service already had, so there is no change to show.
        if from == to, let trimmedIncident { return "Another incident: \(trimmedIncident)" }
        var body = "\(from.label) → \(to.label)"
        if let trimmedIncident {
            body += " — \(trimmedIncident)"
        }
        if recentChangeCount > 1 {
            body += " (\(ordinal(recentChangeCount)) change in the last hour)"
        }
        return body
    }

    nonisolated private static func ordinal(_ n: Int) -> String {
        switch n {
        case 1: return "1st"
        case 2: return "2nd"
        case 3: return "3rd"
        default: return "\(n)th"
        }
    }

    // MARK: - Update Notifications

    /// Separate category from outage alerts so the tap handler can tell the
    /// two apart, and so users can mute one without the other.
    nonisolated static let updateCategoryIdentifier = "update"

    var canShowUpdateNotification: Bool {
        Self.notificationsAppearOnScreen(authorizationStatus: authorizationStatus, alertStyle: alertStyle)
    }

    /// Provisional authorization and the "None" alert style both deliver to
    /// Notification Center without a banner, which nobody sees in time.
    nonisolated static func notificationsAppearOnScreen(authorizationStatus: UNAuthorizationStatus, alertStyle: UNAlertStyle) -> Bool {
        switch authorizationStatus {
        case .authorized, .ephemeral:
            return alertStyle != .none
        case .denied, .notDetermined, .provisional:
            return false
        @unknown default:
            return false
        }
    }

    func notifyUpdateAvailable(version: String) {
        // Deliberately not gated on `notificationsEnabled`: that preference
        // covers outage alerts. An update the user can't see is an update
        // they never install.
        if authorizationStatus == .denied {
            logger.warning("Not posting update notification: authorization denied")
            return
        }
        UNUserNotificationCenter.current().add(Self.makeUpdateRequest(version: version)) { error in
            if let error {
                logger.error("Failed to deliver update notification: \(error.localizedDescription, privacy: .public)")
            }
        }
    }

    func withdrawUpdateNotification(version: String) {
        UNUserNotificationCenter.current()
            .removeDeliveredNotifications(withIdentifiers: [Self.updateIdentifier(for: version)])
    }

    /// Stable per version, so a second reminder for the same version replaces
    /// the first instead of stacking in Notification Center.
    nonisolated static func updateIdentifier(for version: String) -> String {
        "update-\(version)"
    }

    /// Pure builder, same pattern as `makeRequest`.
    nonisolated static func makeUpdateRequest(version: String) -> UNNotificationRequest {
        let content = UNMutableNotificationContent()
        content.title = "Nazar \(version) is available"
        content.body = "Click to see what's new and install the update."
        content.categoryIdentifier = updateCategoryIdentifier
        return UNNotificationRequest(
            identifier: updateIdentifier(for: version),
            content: content,
            trigger: nil
        )
    }

    /// Pure routing decision for a notification tap.
    nonisolated static func route(categoryIdentifier: String, userInfo: [AnyHashable: Any]) -> NotificationRoute {
        if categoryIdentifier == updateCategoryIdentifier { return .update }
        return .provider((userInfo["providerId"] as? String).flatMap(UUID.init))
    }

    // Show notification even when app is in foreground
    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        completionHandler([.banner, .sound])
    }

    // Open popover when user taps a notification
    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse,
        withCompletionHandler completionHandler: @escaping () -> Void
    ) {
        let content = response.notification.request.content
        let route = Self.route(categoryIdentifier: content.categoryIdentifier, userInfo: content.userInfo)
        Task { @MainActor in
            switch route {
            case .update:
                onUpdateNotificationTapped?()
            case .provider(let providerId):
                onNotificationTapped?(providerId)
            }
        }
        completionHandler()
    }
}
