import Foundation

/// A published history that Nazar fetches apart from a page's status.
enum HistoryFeed: Equatable {
    /// With `componentIds`, only incidents tagged with a followed component
    /// count, as `StatuspageSummary.scoped(to:)` does for live incidents.
    case statuspage(URL, componentIds: [String]?)
    case aws(AWSScope)
    case googleCloud(productIds: [String]?)
    case slack

    var url: URL {
        switch self {
        case .statuspage(let url, _): return url
        case .aws: return AWSStatus.historyURL
        case .googleCloud: return URL(string: "https://status.cloud.google.com/incidents.json")!
        case .slack: return SlackStatus.historyURL
        }
    }

    func intervals(from data: Data, now: Date) throws -> [IncidentInterval] {
        let decoder = JSONDecoder()
        switch self {
        case .statuspage(_, let componentIds):
            var incidents = try decoder.decode(StatuspageIncidentList.self, from: data).incidents
            if let listed = componentIds.map(Set.init) {
                incidents = incidents.filter { $0.components?.contains { $0.isFollowed(by: listed) } == true }
            }
            return incidents.compactMap(IncidentInterval.init(statuspage:))
        case .aws(let scope):
            return try AWSHistory.decode(data).intervals(in: scope, now: now)
        case .googleCloud(let productIds):
            var incidents = try decoder.decode([GoogleCloudIncident].self, from: data)
            if let listed = productIds.map(Set.init) {
                incidents = incidents.filter { $0.affectedProducts.contains { listed.contains($0.id) } }
            }
            return incidents.compactMap(IncidentInterval.init(googleCloud:))
        case .slack:
            return try decoder.decode(SlackHistory.self, from: data).intervals(now: now)
        }
    }
}

/// Schema: https://status.cloud.google.com/incidents.schema.json
struct GoogleCloudIncident: Decodable {
    struct Product: Decodable {
        let id: String
    }

    let begin: String
    /// Missing while the incident is open.
    let end: String?
    /// "SERVICE_INFORMATION", "SERVICE_DISRUPTION" or "SERVICE_OUTAGE".
    let statusImpact: String?
    let affectedProducts: [Product]

    enum CodingKeys: String, CodingKey {
        case begin, end
        case statusImpact = "status_impact"
        case affectedProducts = "affected_products"
    }
}

extension IncidentInterval {
    init?(googleCloud incident: GoogleCloudIncident) {
        guard let start = StatusDate.parse(incident.begin) else { return nil }
        self.init(start: start, end: incident.end.flatMap(StatusDate.parse),
                  severity: incident.statusImpact == "SERVICE_OUTAGE" ? .major : .minor)
    }
}
