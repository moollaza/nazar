import Foundation

/// Status.io's public API (kb.status.io/developers/public-status-api). Every
/// page is read from one host by its page id.
enum StatusIO {
    static func statusURL(pageId: String) -> URL? {
        guard pageId.count == 24, pageId.allSatisfy({ $0.isASCII && $0.isHexDigit }) else { return nil }
        return URL(string: "https://api.status.io/1.0/status/\(pageId)")
    }

    static func snapshot(from data: Data, provider: Provider, now: Date) throws -> ProviderSnapshot {
        let page = try JSONDecoder().decode(StatusIOResponse.self, from: data).result
        let components = page.status.map {
            ComponentSnapshot(id: $0.id, name: $0.name, status: ComponentStatus(fromStatusIO: $0.statusCode))
        }
        let pageStatus = ComponentStatus(fromStatusIO: page.statusOverall.statusCode)
        let componentMax = components.map(\.status).max() ?? .operational

        func url(_ kind: String, _ event: StatusIOEvent) -> URL? {
            provider.pageId.flatMap { provider.page("pages/\(kind)/\($0)/\(event.id)") }
        }
        // A resolved incident stays in the list while the page still shows it.
        let incidents = (page.incidents ?? []).filter { !$0.isResolved }.map { incident in
            let affected = Set(incident.componentIds)
            let affectedMax = components.filter { affected.contains($0.id) }.map(\.status).max()
            return incident.snapshot(
                impact: incident.latest.map { ComponentStatus(fromStatusIO: $0.status) } ?? affectedMax ?? pageStatus,
                impactIsItsOwn: incident.latest != nil,
                url: url("incident", incident),
                stateLabel: \.incidentState
            )
        }
        // `upcoming` maintenance hasn't started, so only `active` counts.
        let maintenances = (page.maintenance?.active ?? []).map {
            $0.snapshot(impact: .underMaintenance, impactIsItsOwn: true, url: url("maintenance", $0), stateLabel: \.maintenanceState)
        }

        let open = incidents + maintenances
        let listedMax = max(componentMax, open.map(\.impact).max() ?? .operational)
        return ProviderSnapshot(
            id: provider.id,
            name: provider.name,
            overallStatus: max(listedMax, pageStatus),
            components: components,
            activeIncidents: open,
            lastUpdated: now,
            error: nil,
            unlistedComponents: pageStatus > listedMax ? [.page(pageStatus)] : []
        )
    }
}

extension ComponentStatus {
    /// The codes in kb.status.io/developers/status-codes.
    init(fromStatusIO code: Int) {
        switch code {
        case 100: self = .operational
        case 200: self = .underMaintenance
        case 300: self = .degradedPerformance
        case 400: self = .partialOutage
        case 500, 600: self = .majorOutage // 600 is a security event, which Status.io ranks worst.
        default: self = .unknown
        }
    }
}

private struct StatusIOResponse: Decodable {
    let result: StatusIOPage
}

private struct StatusIOPage: Decodable {
    struct Overall: Decodable {
        let statusCode: Int

        enum CodingKeys: String, CodingKey {
            case statusCode = "status_code"
        }
    }

    struct Component: Decodable {
        let id: String
        let name: String
        let statusCode: Int

        enum CodingKeys: String, CodingKey {
            case id, name
            case statusCode = "status_code"
        }
    }

    struct Maintenance: Decodable {
        let active: [StatusIOEvent]?
    }

    let statusOverall: Overall
    let status: [Component]
    let incidents: [StatusIOEvent]?
    let maintenance: Maintenance?

    enum CodingKeys: String, CodingKey {
        case status, incidents, maintenance
        case statusOverall = "status_overall"
    }
}

/// An incident or a maintenance window.
private struct StatusIOEvent: Decodable {
    struct Message: Decodable {
        let details: String?
        let state: Int
        let status: Int
        let datetime: String?

        var date: Date? { datetime.flatMap(StatusDate.parse) }

        var incidentState: String {
            switch state {
            case 100: return "Investigating"
            case 200: return "Identified"
            case 300: return "Monitoring"
            case 400: return "Resolved"
            default: return ""
            }
        }

        var maintenanceState: String {
            switch state {
            case 100: return "Scheduled"
            case 200: return "In Progress"
            case 300: return "Completed"
            default: return ""
            }
        }
    }

    struct Affected: Decodable {
        let id: String

        enum CodingKeys: String, CodingKey {
            case id = "_id"
        }
    }

    let id: String
    let name: String
    let datetimeOpen: String?
    let messages: [Message]?
    let componentsAffected: [Affected]?

    enum CodingKeys: String, CodingKey {
        case name, messages
        case id = "_id"
        case datetimeOpen = "datetime_open"
        case componentsAffected = "components_affected"
    }

    var newestFirst: [Message] {
        (messages ?? []).sorted { ($0.date ?? .distantPast) > ($1.date ?? .distantPast) }
    }

    var latest: Message? { newestFirst.first }

    var isResolved: Bool { latest?.state == 400 }

    var componentIds: [String] { (componentsAffected ?? []).map(\.id) }

    func snapshot(impact: ComponentStatus, impactIsItsOwn: Bool, url: URL?, stateLabel: (Message) -> String) -> IncidentSnapshot {
        let messages = newestFirst
        let updates = messages.enumerated().map { index, message in
            IncidentUpdateSnapshot(
                // Counted from the oldest, so it stays put when one is added.
                id: "\(id)-\(messages.count - index)",
                status: stateLabel(message),
                body: message.details ?? "",
                createdAt: message.date
            )
        }
        return IncidentSnapshot(
            id: id,
            name: name,
            impact: impact,
            status: updates.first?.status ?? "",
            latestUpdate: updates.first?.body,
            updatedAt: updates.first?.createdAt ?? datetimeOpen.flatMap(StatusDate.parse),
            updates: updates,
            componentIds: componentIds,
            impactIsItsOwn: impactIsItsOwn,
            url: url
        )
    }
}
