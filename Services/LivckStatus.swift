import Foundation

/// LIVCK status pages (livck.cloud). `/status.json` has the page status, each
/// component and what is open. Its `notices` are announcements that never
/// change a status, so they are left out.
enum LivckStatus {
    static func snapshot(from data: Data, provider: Provider, now: Date) throws -> ProviderSnapshot {
        let page = try JSONDecoder().decode(LivckPage.self, from: data)
        let components = page.leaves
        let pageStatus = ComponentStatus(fromLivck: page.status.indicator)

        let incidents = page.incidents.filter { $0.status != "resolved" }.map { incident in
            let severity = incident.severity.map(ComponentStatus.init(fromIndicator:)).flatMap { $0 == .unknown ? nil : $0 }
            return incident.snapshot(impact: severity ?? pageStatus, impactIsItsOwn: severity != nil)
        }
        // Maintenance is listed from its announcement, before it starts.
        let maintenances = page.maintenances.filter { $0.status == "in_progress" }.map {
            $0.snapshot(impact: .underMaintenance, impactIsItsOwn: true)
        }

        let open = incidents + maintenances
        let listedMax = (components.map(\.status) + open.map(\.impact)).max() ?? .operational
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
    /// The values of a component's `effective_status` in LIVCK's API.
    init(fromLivck raw: String) {
        switch raw {
        case "operational": self = .operational
        case "degraded": self = .degradedPerformance
        case "partial_outage": self = .partialOutage
        case "major_outage": self = .majorOutage
        case "under_maintenance": self = .underMaintenance
        default: self = .unknown
        }
    }
}

private struct LivckPage: Decodable {
    struct Status: Decodable {
        let indicator: String
    }

    struct Component: Decodable {
        let id: String
        let name: String
        let status: String
        let groupId: String?

        enum CodingKeys: String, CodingKey {
            case id, name, status
            case groupId = "group_id"
        }
    }

    let status: Status
    let components: [Component]
    let incidents: [LivckEvent]
    let maintenances: [LivckEvent]

    enum CodingKeys: String, CodingKey {
        case status, components, incidents, maintenances
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        status = try container.decode(Status.self, forKey: .status)
        components = try container.decode([Component].self, forKey: .components)
        incidents = Self.events(in: container, .incidents)
        maintenances = Self.events(in: container, .maintenances)
    }

    /// The entries that can be read. The page and component statuses carry an
    /// outage on their own, so one odd entry must not fail the whole check.
    private static func events(in container: KeyedDecodingContainer<CodingKeys>, _ key: CodingKeys) -> [LivckEvent] {
        ((try? container.decode([LossyEvent].self, forKey: key)) ?? []).compactMap(\.event)
    }

    private struct LossyEvent: Decodable {
        let event: LivckEvent?

        init(from decoder: Decoder) throws {
            event = try? LivckEvent(from: decoder)
        }
    }

    /// The services, named "API (EU)" when they are in a group. A group's own
    /// status only repeats its services, so it counts only when it lists none.
    var leaves: [ComponentSnapshot] {
        let parents = Set(components.compactMap(\.groupId))
        let names = Dictionary(components.map { ($0.id, $0.name) }, uniquingKeysWith: { first, _ in first })
        return components.filter { !parents.contains($0.id) }.map { component in
            let group = component.groupId.flatMap { names[$0] }.flatMap { $0 == component.name ? nil : $0 }
            return ComponentSnapshot(
                id: component.id,
                name: group.map { "\(component.name) (\($0))" } ?? component.name,
                status: ComponentStatus(fromLivck: component.status)
            )
        }
    }
}

/// An incident or a maintenance window.
private struct LivckEvent: Decodable {
    let id: String
    let name: String?
    let status: String?
    let severity: String?
    let startedAt: String?
    let updatedAt: String?

    enum CodingKeys: String, CodingKey {
        case id, name, status, severity
        case startedAt = "started_at"
        case updatedAt = "updated_at"
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        func text(_ key: CodingKeys) -> String? { try? container.decode(String.self, forKey: key) }
        id = try container.decode(String.self, forKey: .id)
        name = text(.name)
        status = text(.status)
        severity = text(.severity)
        startedAt = text(.startedAt)
        updatedAt = text(.updatedAt)
    }

    func snapshot(impact: ComponentStatus, impactIsItsOwn: Bool) -> IncidentSnapshot {
        IncidentSnapshot(
            id: id,
            name: name ?? "Incident",
            impact: impact,
            status: (status ?? "").replacingOccurrences(of: "_", with: " ").capitalized,
            latestUpdate: nil,
            updatedAt: (updatedAt ?? startedAt).flatMap(StatusDate.parse),
            impactIsItsOwn: impactIsItsOwn
        )
    }
}
