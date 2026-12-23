import Foundation

/// Slack's status API (docs.slack.dev/reference/slack-status-api). Version
/// 2.0.0 lists every open issue; the default version lists only one.
enum SlackStatus {
    static let currentURL = URL(string: "https://slack-status.com/api/v2.0.0/current")!
    static let historyURL = URL(string: "https://slack-status.com/api/v2.0.0/history")!

    /// The services Slack's API documents. Issues can name others, which
    /// are added after these.
    static let services = [
        "Login/SSO", "Messaging", "Notifications", "Search", "Workspace/Org Administration",
        "Canvases", "Connectivity", "Files", "Huddles", "Apps/Integrations/APIs", "Workflows"
    ]

    static func isStatusPage(_ pageURL: String) -> Bool {
        guard let page = URLComponents(string: pageURL),
              page.scheme?.lowercased() == "https",
              page.host?.lowercased() == "slack-status.com",
              page.user == nil, page.password == nil,
              page.port == nil || page.port == 443,
              page.query == nil, page.fragment == nil else { return false }
        return page.percentEncodedPath == "" || page.percentEncodedPath == "/"
    }

    static func snapshot(from data: Data, provider: Provider, now: Date) throws -> ProviderSnapshot {
        let current = try JSONDecoder().decode(SlackCurrent.self, from: data)

        var serviceStatus = Dictionary(uniqueKeysWithValues: services.map { ($0, ComponentStatus.operational) })
        var extraServices: [String] = []
        var incidents: [IncidentSnapshot] = []
        for issue in current.activeIncidents {
            guard let impact = issue.impact(at: now) else { continue }
            for service in issue.services ?? [] {
                if serviceStatus[service] == nil { extraServices.append(service) }
                serviceStatus[service] = max(serviceStatus[service] ?? .operational, impact)
            }
            let notes = (issue.notes ?? []).sorted { ($0.date ?? .distantPast) > ($1.date ?? .distantPast) }
            let updates = notes.enumerated().map { index, note in
                IncidentUpdateSnapshot(
                    id: "\(issue.id.value)-\(notes.count - index)",
                    status: issue.statusLabel,
                    body: StatusManager.plainText(fromHTML: note.body ?? ""),
                    createdAt: note.date
                )
            }
            incidents.append(IncidentSnapshot(
                id: issue.id.value,
                name: issue.title ?? "Slack issue",
                impact: impact,
                status: issue.statusLabel,
                latestUpdate: updates.first?.body,
                updatedAt: issue.dateUpdated.flatMap(StatusDate.parse),
                updates: updates,
                componentIds: issue.services ?? []
            ))
        }
        incidents.sort {
            if $0.impact.severity != $1.impact.severity { return $0.impact.severity > $1.impact.severity }
            return ($0.updatedAt ?? .distantPast) > ($1.updatedAt ?? .distantPast)
        }

        let components = (services + extraServices).map { name in
            ComponentSnapshot(id: name, name: name, status: serviceStatus[name] ?? .operational)
        }
        return ProviderSnapshot(
            id: provider.id,
            name: provider.name,
            overallStatus: incidents.map(\.impact).max() ?? .operational,
            components: components,
            activeIncidents: incidents,
            lastUpdated: now,
            error: nil,
            rollup: .incidents
        )
    }
}

/// `/history`, the most recent issues.
struct SlackHistory: Decodable {
    private let issues: [SlackIssue]

    init(from decoder: Decoder) throws {
        issues = try decoder.singleValueContainer().decode([SlackIssue].self)
    }

    func intervals(now: Date) -> [IncidentInterval] {
        issues.compactMap { $0.interval(now: now) }
    }
}

private struct SlackCurrent: Decodable {
    let status: String
    let activeIncidents: [SlackIssue]

    enum CodingKeys: String, CodingKey {
        case status
        case activeIncidents = "active_incidents"
    }
}

private struct SlackIssue: Decodable {
    let id: SlackID
    let title: String?
    let type: String?
    let status: String?
    let dateCreated: String?
    let dateUpdated: String?
    let services: [String]?
    let notes: [SlackNote]?

    enum CodingKeys: String, CodingKey {
        case id, title, type, status, services, notes
        case dateCreated = "date_created"
        case dateUpdated = "date_updated"
    }

    /// Nil when the issue is over or not yet started. Severities follow the
    /// colours of Slack's own legend: a notice is informational (blue), an
    /// incident is yellow, an outage red.
    func impact(at now: Date) -> ComponentStatus? {
        switch status?.lowercased() {
        case "active":
            switch type?.lowercased() {
            case "outage": return .majorOutage
            case "incident": return .degradedPerformance
            case "notice": return .operational
            default: return .unknown
            }
        case "scheduled":
            // `date_created` is when the maintenance begins.
            guard let start = dateCreated.flatMap(StatusDate.parse), start <= now else { return nil }
            return .underMaintenance
        case "resolved", "completed", "cancelled":
            return nil
        default:
            return .unknown
        }
    }

    /// Nil for a notice, which is informational, and for an issue that never began.
    func interval(now: Date) -> IncidentInterval? {
        guard let start = dateCreated.flatMap(StatusDate.parse), start <= now else { return nil }
        let severity: HistorySeverity
        switch type?.lowercased() {
        case "outage": severity = .major
        case "notice": return nil
        case "maintenance": severity = .maintenance
        default: severity = .minor
        }
        switch status?.lowercased() {
        case "resolved", "completed":
            return .ended(start: start, end: dateUpdated.flatMap(StatusDate.parse) ?? start, severity: severity)
        case "cancelled": return nil
        case "scheduled": return IncidentInterval(start: start, end: nil, severity: .maintenance)
        default: return IncidentInterval(start: start, end: nil, severity: severity)
        }
    }

    var statusLabel: String {
        status?.lowercased() == "scheduled" ? "Maintenance" : (status ?? "").capitalized
    }
}

private struct SlackNote: Decodable {
    let dateCreated: String?
    let body: String?

    var date: Date? { dateCreated.flatMap(StatusDate.parse) }

    enum CodingKeys: String, CodingKey {
        case body
        case dateCreated = "date_created"
    }
}

/// The docs show ids as strings; the live API sends numbers.
private struct SlackID: Decodable {
    let value: String

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if let number = try? container.decode(Int.self) {
            value = String(number)
        } else {
            value = try container.decode(String.self)
        }
    }
}
