import Foundation

enum AppleSystemStatus {
    static func feedURL(for pageURL: String) -> URL? {
        guard let page = URLComponents(string: pageURL),
              page.scheme?.lowercased() == "https",
              page.user == nil, page.password == nil,
              page.port == nil || page.port == 443,
              page.query == nil, page.fragment == nil else { return nil }

        let path: String
        switch (page.host?.lowercased(), page.percentEncodedPath) {
        case ("developer.apple.com", "/system-status"),
             ("developer.apple.com", "/system-status/"):
            path = "https://www.apple.com/support/systemstatus/data/developer/system_status_en_US.js"
        case ("www.apple.com", "/support/systemstatus"),
             ("www.apple.com", "/support/systemstatus/"):
            path = "https://www.apple.com/support/systemstatus/data/system_status_en_US.js"
        default:
            return nil
        }
        return URL(string: path)
    }

    static func snapshot(from data: Data, provider: Provider, now: Date) throws -> ProviderSnapshot {
        let feed = try JSONDecoder().decode(AppleFeed.self, from: jsonData(from: data))
        if feed.drpost == true { throw FeedError.disasterRecovery }
        let services = (feed.services ?? []).compactMap(\.value).filter { !$0.serviceName.isBlank }
        guard !services.isEmpty else { throw FeedError.malformed }

        var components: [ComponentSnapshot] = []
        var pending: [String: PendingIncident] = [:]
        for service in services {
            var status = ComponentStatus.operational
            for event in service.events.compactMap(\.value) where !event.messageId.isBlank {
                guard let impact = event.activeStatus(at: now) else { continue }
                status = max(status, impact)
                guard impact != .operational else { continue }
                var incident = pending[event.messageId] ?? PendingIncident(event: event, impact: impact)
                incident.impact = max(incident.impact, impact)
                incident.listedBy.insert(service.serviceName)
                pending[event.messageId] = incident
            }
            components.append(ComponentSnapshot(id: service.serviceName, name: service.serviceName, status: status))
        }
        let incidents = pending.map { id, incident in
            IncidentSnapshot(
                id: id,
                name: "\(incident.serviceNames): \(incident.event.statusType)",
                impact: incident.impact,
                status: incident.impact == .underMaintenance ? "ongoing" : incident.event.eventStatus,
                latestUpdate: incident.event.message,
                updatedAt: incident.event.postedDate ?? incident.event.startDate,
                componentIds: Array(incident.listedBy)
            )
        }.sorted {
            if $0.impact.severity != $1.impact.severity { return $0.impact.severity > $1.impact.severity }
            if $0.updatedAt != $1.updatedAt { return ($0.updatedAt ?? .distantPast) > ($1.updatedAt ?? .distantPast) }
            return $0.id < $1.id
        }
        return ProviderSnapshot(
            id: provider.id,
            name: provider.name,
            overallStatus: components.map(\.status).max() ?? .unknown,
            components: components,
            activeIncidents: incidents,
            lastUpdated: now,
            error: nil,
            rollup: .incidents
        )
    }

    private static func jsonData(from data: Data) throws -> Data {
        var bytes = data
        if bytes.starts(with: [0xEF, 0xBB, 0xBF]) { bytes = bytes.dropFirst(3) }
        guard var text = String(data: bytes, encoding: .utf8) else { throw FeedError.malformed }
        text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.hasPrefix("jsonCallback(") {
            text.removeFirst("jsonCallback(".count)
            if text.hasSuffix(";") { text.removeLast() }
            guard text.hasSuffix(")") else { throw FeedError.malformed }
            text.removeLast()
        }
        return Data(text.utf8)
    }

    enum FeedError: Error {
        case malformed
        case disasterRecovery
    }

    private struct PendingIncident {
        let event: AppleEvent
        var impact: ComponentStatus
        var listedBy: Set<String> = []

        var serviceNames: String {
            let affected = (event.affectedServices ?? []).filter { !$0.isBlank }
            return (affected.isEmpty ? listedBy.sorted() : affected).joined(separator: ", ")
        }
    }
}

private extension String {
    var isBlank: Bool { trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
}

/// Decodes to nil instead of failing, so one bad record cannot sink the feed.
private struct Lossy<Value: Decodable>: Decodable {
    let value: Value?

    init(from decoder: Decoder) throws {
        value = try? Value(from: decoder)
    }
}

private struct AppleFeed: Decodable {
    /// Apple's "status temporarily unavailable" notice (disaster-recovery post).
    let drpost: Bool?
    let services: [Lossy<AppleService>]?
}

private struct AppleService: Decodable {
    let serviceName: String
    let events: [Lossy<AppleEvent>]
}

private struct AppleEvent: Decodable {
    let messageId: String
    let statusType: String
    let eventStatus: String
    let message: String?
    let affectedServices: [String]?
    let epochStartDate: Double?
    let epochEndDate: Double?
    /// When Apple posted the message, such as "12/18/2026 12:01 PST".
    let datePosted: String?

    var startDate: Date? { Self.date(from: epochStartDate) }
    var postedDate: Date? { datePosted.flatMap(Self.postedFormatter.date(from:)) }

    private static let postedFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "MM/dd/yyyy HH:mm zzz"
        return formatter
    }()

    func activeStatus(at now: Date) -> ComponentStatus? {
        let lifecycle = eventStatus.lowercased()
        if lifecycle == "resolved" || lifecycle == "completed" { return nil }
        guard lifecycle == "ongoing" || lifecycle == "upcoming" else { return .unknown }

        let kind = statusType.lowercased()
        if kind == "maintenance" {
            if lifecycle == "ongoing" { return .underMaintenance }
            if let start = startDate, let end = Self.date(from: epochEndDate), start < end, start <= now, now < end {
                return .underMaintenance
            }
            return nil
        }
        guard lifecycle == "ongoing" else { return nil }
        // Apple can supply placeholder end epochs for ongoing incidents.
        switch kind {
        case "outage": return .majorOutage
        case "issue": return .partialOutage
        case "performance": return .degradedPerformance
        case "available": return .operational
        default: return .unknown
        }
    }

    private static func date(from epoch: Double?) -> Date? {
        guard let epoch, epoch.isFinite, epoch > 0,
              epoch / 1_000 <= Date.distantFuture.timeIntervalSince1970 else { return nil }
        return Date(timeIntervalSince1970: epoch / 1_000)
    }
}
