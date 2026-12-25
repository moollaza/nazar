import Foundation

/// Checkly status pages (checklyhq.com). `/api/v1/summary.json` has the page
/// status and what is open; `/api/v1/components.json` has each component's
/// status, on pages made with the current editor.
enum ChecklyStatus {
    static func snapshot(summary: Data, components: Data?, provider: Provider, now: Date) throws -> ProviderSnapshot {
        let page = try JSONDecoder().decode(ChecklySummary.self, from: summary)
        let components = try components.map {
            try JSONDecoder().decode([ChecklyComponent].self, from: $0).flatMap { $0.leaves(in: nil) }
        } ?? []
        let componentMax = components.map(\.status).max() ?? .operational
        let pageStatus = ComponentStatus(fromChecklyStatus: page.page.status)

        let incidents = (page.activeIncidents ?? []).map { incident in
            let affected = Set((incident.affectedServices ?? []).map(\.id))
            let affectedMax = components.filter { affected.contains($0.id) }.map(\.status).max()
            let severity = incident.severity.map(ComponentStatus.init(fromChecklySeverity:))
            return incident.snapshot(
                impact: severity ?? affectedMax ?? max(componentMax, pageStatus),
                componentIds: Array(affected),
                impactIsItsOwn: severity != nil
            )
        }
        let maintenances = (page.activeMaintenances ?? [])
            .filter { $0.status?.uppercased() != "SCHEDULED" }
            .map { $0.snapshot(impact: .underMaintenance, componentIds: ($0.affectedServices ?? []).map(\.id), impactIsItsOwn: true) }

        let open = incidents + maintenances
        let listedMax = max(componentMax, open.map(\.impact).max() ?? .operational)
        // HAS_ISSUES doesn't say how bad, so it counts only when nothing listed does.
        let isExplained = page.page.status.uppercased() == "HAS_ISSUES" && listedMax > .unknown
        let unlisted = isExplained ? [] : [ComponentSnapshot.page(pageStatus)]

        return ProviderSnapshot(
            id: provider.id,
            name: provider.name,
            overallStatus: isExplained ? listedMax : max(listedMax, pageStatus),
            components: components,
            activeIncidents: open,
            lastUpdated: now,
            error: nil,
            unlistedComponents: unlisted
        )
    }
}

extension ComponentStatus {
    init(fromChecklyStatus raw: String) {
        switch raw.uppercased() {
        case "OPERATIONAL": self = .operational
        case "DEGRADED_PERFORMANCE": self = .degradedPerformance
        case "PARTIAL_OUTAGE", "HAS_ISSUES": self = .partialOutage
        case "MAJOR_OUTAGE": self = .majorOutage
        case "UNDER_MAINTENANCE": self = .underMaintenance
        default: self = .unknown
        }
    }

    init(fromChecklySeverity raw: String) {
        switch raw.uppercased() {
        case "MINOR": self = .degradedPerformance
        case "MEDIUM": self = .partialOutage
        case "MAJOR", "CRITICAL": self = .majorOutage
        default: self = .unknown
        }
    }
}

private struct ChecklySummary: Decodable {
    struct Page: Decodable {
        let status: String
    }

    let page: Page
    let activeIncidents: [ChecklyEvent]?
    let activeMaintenances: [ChecklyEvent]?
}

/// An incident or a maintenance window.
private struct ChecklyEvent: Decodable {
    struct Service: Decodable {
        let id: String
    }

    let id: String
    let name: String?
    let status: String?
    let severity: String?
    let startedAt: String?
    let updatedAt: String?
    let affectedServices: [Service]?

    func snapshot(impact: ComponentStatus, componentIds: [String], impactIsItsOwn: Bool) -> IncidentSnapshot {
        IncidentSnapshot(
            id: id,
            name: name ?? "Incident",
            impact: impact,
            status: (status ?? "").replacingOccurrences(of: "_", with: " ").capitalized,
            latestUpdate: nil,
            updatedAt: (updatedAt ?? startedAt).flatMap(StatusDate.parse),
            componentIds: componentIds,
            impactIsItsOwn: impactIsItsOwn
        )
    }
}

private struct ChecklyComponent: Decodable {
    let id: String
    let name: String
    let status: String
    let children: [ChecklyComponent]?

    /// The services in this group, named "API (EU)", or the component itself.
    func leaves(in group: String?) -> [ComponentSnapshot] {
        if let children, !children.isEmpty { return children.flatMap { $0.leaves(in: name) } }
        return [ComponentSnapshot(
            id: id,
            name: group.map { "\(name) (\($0))" } ?? name,
            status: ComponentStatus(fromChecklyStatus: status)
        )]
    }
}
