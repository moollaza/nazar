import Foundation

/// AWS's public status data. Its feed has one item per update, for events in
/// regions that fail apart, so each open event counts on its own.
enum AWSStatus {
    static let feedURL = "https://status.aws.amazon.com/rss/all.rss"
    /// The page for people. Its data comes from the files below.
    static let pageURL = "https://health.aws.amazon.com/health/status"
    /// The files behind health.aws.amazon.com. AWS doesn't document them, so
    /// `scripts/audit-catalog.py` checks their shape.
    static let historyURL = URL(string: "https://history-events-us-east-1-prod.s3.amazonaws.com/historyevents.json")!
    static let servicesURL = URL(string: "https://servicedata-us-east-1-prod.s3.amazonaws.com/services.json")!
    static let currentEventsURL = URL(string: "https://health.aws.amazon.com/public/currentevents")!

    /// An open event with no update for this long is ignored. AWS leaves some
    /// events open for months after the last update.
    /// Events it does resolve get one at least every few days.
    static let quietPeriod: TimeInterval = 14 * 86_400

    /// AWS starts each title with the event's level. The text under it can
    /// mention an outage elsewhere or a part that is resolved, so it isn't read.
    static func status(ofTitle title: String) -> ComponentStatus {
        let title = title.lowercased()
        if title.contains("resolved") || title.contains("operating normally") { return .operational }
        return title.hasPrefix("service disruption") ? .partialOutage : .degradedPerformance
    }

    /// The level AWS's files give an event or a service: "0" resolved,
    /// "1" impact, "2" degradation, "3" disruption.
    static func status(ofLevel level: String) -> ComponentStatus {
        switch level {
        case "0": return .operational
        case "3": return .partialOutage
        default: return .degradedPerformance
        }
    }

    /// "EC2 in N. Virginia: Increased Error Rates", from the title
    /// "Service impact: Increased Error Rates". The status shows the level.
    static func incidentName(_ key: AWSServiceKey, title: String, serviceName: String?) -> String {
        let text = title.replacingOccurrences(of: #"^(service [a-z ]+: *|resolved: *|\[resolved\] *)+"#, with: "",
                                              options: [.regularExpression, .caseInsensitive])
        let service = key.service == "multipleservices" ? "Multiple services"
            : serviceName ?? (key.service.count <= 4 ? key.service.uppercased() : key.service.capitalized)
        return "\(service)\(key.region.map { " in \($0.name)" } ?? ""): \(text.isEmpty ? title : text)"
    }

    /// Some of the files are sent as UTF-16, and one starts with a UTF-8 mark.
    static func json(from data: Data) -> Data {
        if data.starts(with: [0xFE, 0xFF]) || data.starts(with: [0xFF, 0xFE]) {
            return String(data: data, encoding: .utf16).map { Data($0.utf8) } ?? data
        }
        return data.starts(with: [0xEF, 0xBB, 0xBF]) ? Data(data.dropFirst(3)) : data
    }
}

/// The areas on AWS's status page. The raw values are the page's own codes,
/// used as an `aws` catalog entry's `component_ids`.
enum AWSArea: String, CaseIterable {
    case africa = "AF"
    case asiaPacific = "AP"
    case europe = "EU"
    case govCloud = "GC"
    case middleEast = "ME"
    case northAmerica = "NA"
    case southAmerica = "SA"
}

struct AWSRegion: Hashable {
    let code: String

    init(code: String) { self.code = code }

    /// `ec2-us-gov-west-1` → `us-gov-west-1`; `route53` → nil.
    init?(endOf key: String) {
        let parts = key.split(separator: "-")
        guard parts.count >= 4, parts.last?.allSatisfy(\.isNumber) == true else { return nil }
        let length = parts[parts.count - 3] == "gov" ? 4 : 3
        guard parts.count > length else { return nil }
        code = parts.suffix(length).joined(separator: "-")
    }

    var name: String { Self.names[code] ?? code }

    /// The name inside a list that is only about GovCloud.
    var nameInGovCloud: String {
        name.hasPrefix("GovCloud (") ? String(name.dropFirst("GovCloud (".count).dropLast()) : name
    }

    /// Nil for a region in a place AWS had none before.
    var area: AWSArea? {
        if code.hasPrefix("us-gov-") { return .govCloud }
        switch code.prefix(while: { $0 != "-" }) {
        case "us", "ca", "mx": return .northAmerica
        case "eu": return .europe
        case "ap": return .asiaPacific
        case "me", "il": return .middleEast
        case "sa": return .southAmerica
        case "af": return .africa
        default: return nil
        }
    }

    /// AWS's own names, so rows, alerts and search have them before the service
    /// list loads. A newer region shows its code. The audit reads this table.
    static let names = [
        "af-south-1": "Cape Town",
        "ap-east-1": "Hong Kong",
        "ap-east-2": "Taipei",
        "ap-northeast-1": "Tokyo",
        "ap-northeast-2": "Seoul",
        "ap-northeast-3": "Osaka",
        "ap-south-1": "Mumbai",
        "ap-south-2": "Hyderabad",
        "ap-southeast-1": "Singapore",
        "ap-southeast-2": "Sydney",
        "ap-southeast-3": "Jakarta",
        "ap-southeast-4": "Melbourne",
        "ap-southeast-5": "Malaysia",
        "ap-southeast-6": "New Zealand",
        "ap-southeast-7": "Thailand",
        "ca-central-1": "Canada-Central",
        "ca-west-1": "Calgary",
        "eu-central-1": "Frankfurt",
        "eu-central-2": "Zurich",
        "eu-north-1": "Stockholm",
        "eu-south-1": "Milan",
        "eu-south-2": "Spain",
        "eu-west-1": "Ireland",
        "eu-west-2": "London",
        "eu-west-3": "Paris",
        "il-central-1": "Tel Aviv",
        "me-central-1": "UAE",
        "me-south-1": "Bahrain",
        "mx-central-1": "Mexico-Central",
        "sa-east-1": "São Paulo",
        "sa-west-1": "Chile",
        "us-east-1": "N. Virginia",
        "us-east-2": "Ohio",
        "us-gov-east-1": "GovCloud (US-East)",
        "us-gov-west-1": "GovCloud (US-West)",
        "us-west-1": "N. California",
        "us-west-2": "Oregon",
    ]

    /// True when `text` starts the code or a word of the name. "sao" finds
    /// São Paulo.
    func matches(_ text: String) -> Bool {
        let text = Self.fold(text)
        return code.hasPrefix(text)
            || Self.fold(name).range(of: "\\b" + NSRegularExpression.escapedPattern(for: text), options: .regularExpression) != nil
    }

    private static func fold(_ text: String) -> String {
        text.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
    }
}

/// How AWS names an event or a service: `ec2-us-east-1`, or `cloudfront` for a
/// service that isn't in one region.
struct AWSServiceKey: Equatable {
    /// AWS's own key, as in its files.
    let id: String
    let service: String
    let region: AWSRegion?

    /// False when every area but GovCloud lists it: see `AWSScope.includes`.
    var isInOneArea: Bool { region?.area != nil }

    /// Reads an incident id too, which ends in `#1` when an earlier event had
    /// the same key.
    init(_ id: String) {
        let key = id.prefix { $0 != "#" }
        self.id = String(key)
        region = AWSRegion(endOf: String(key))
        service = String(region.map { key.dropLast($0.code.count + 1) } ?? key)
    }
}

/// The part of AWS that an entry covers.
enum AWSScope: Equatable {
    case everywhere
    case area(AWSArea)

    /// Nil when the entry isn't AWS.
    init?(type: ProviderType, baseURL: String, componentIds: [String]?) {
        switch type {
        case .rss where baseURL == AWSStatus.feedURL:
            self = .everywhere
        case .aws:
            guard let ids = componentIds else { self = .everywhere; return }
            guard ids.count == 1, let area = AWSArea(rawValue: ids[0]) else { return nil }
            self = .area(area)
        default:
            return nil
        }
    }

    var isArea: Bool { self != .everywhere }

    /// A service that isn't in one region counts everywhere but GovCloud, as on
    /// AWS's page. So does a region in a place this version doesn't know:
    /// showing it twice is better than not at all.
    func includes(_ region: AWSRegion?) -> Bool {
        guard case .area(let area) = self else { return true }
        guard let itsArea = region?.area else { return area != .govCloud }
        return itsArea == area
    }

    func includes(incidentId: String) -> Bool { includes(AWSServiceKey(incidentId).region) }

    func displayName(of region: AWSRegion) -> String {
        self == .area(.govCloud) ? region.nameInGovCloud : region.name
    }

    /// Every known region the entry covers, by name.
    var regions: [AWSRegion] {
        AWSRegion.names.keys.map(AWSRegion.init(code:)).filter(includes).sorted { $0.name < $1.name }
    }

    /// The covered regions that `query` could mean. Shorter text is in too many
    /// other names.
    private func regions(matching query: String) -> [AWSRegion] {
        query.count < 3 ? [] : regions.filter { $0.matches(query) }
    }

    func hasRegion(matching query: String) -> Bool { !regions(matching: query).isEmpty }

    /// True when `query` could mean this entry though its name doesn't say so.
    func matches(_ query: String) -> Bool { isShortName(query) || hasRegion(matching: query) }

    /// People call Amazon Web Services by its short name.
    func isShortName(_ query: String) -> Bool { self == .everywhere && "aws".hasPrefix(query.lowercased()) }

    /// The line under a catalog entry's name. The regions a search matches go
    /// first, so they aren't cut off.
    func summary(matching query: String = "") -> String {
        guard isArea else { return "All areas in one entry" }
        let hits = regions(matching: query)
        return (hits + regions.filter { !hits.contains($0) }).map(displayName).joined(separator: ", ")
    }

    /// Where the open incidents are, longest wording first for a row that may
    /// not have room. Empty when none is open.
    func places(of incidents: [IncidentSnapshot]) -> [String] {
        let regions = Set(incidents.compactMap { AWSServiceKey($0.id).region })
        let isGlobal = incidents.contains { AWSServiceKey($0.id).region == nil }
        let count = regions.count == 1 ? "1 region" : "\(regions.count) regions"
        let named = regions.count == 1 ? regions.first.map(displayName) ?? count : count
        switch (isGlobal, regions.isEmpty) {
        case (true, true): return ["Global"]
        case (true, false): return ["Global, \(named)", "Global, \(count)", "Global +\(regions.count)"]
        case (false, true): return []
        case (false, false): return [named]
        }
    }
}

/// The history file: events by `<service>-<region>`. An event that affects
/// several services is listed under each of them.
struct AWSHistory: Decodable {
    struct Event: Decodable {
        let arn: String
        let summary: String
        let updates: [Update]

        enum CodingKeys: String, CodingKey {
            case arn, summary
            case updates = "event_log"
        }
    }

    struct Update: Decodable {
        /// See `AWSStatus.status(ofLevel:)`.
        let status: String
        let timestamp: TimeInterval
    }

    private let eventsByKey: [String: [Event]]

    init(from decoder: Decoder) throws {
        eventsByKey = try decoder.singleValueContainer().decode([String: [Event]].self)
    }

    static func decode(_ data: Data) throws -> AWSHistory {
        try JSONDecoder().decode(AWSHistory.self, from: AWSStatus.json(from: data))
    }

    func intervals(in scope: AWSScope, now: Date) -> [IncidentInterval] {
        let events = eventsByKey.filter { scope.includes(incidentId: $0.key) }.values.joined()
        return Dictionary(events.map { ($0.arn, $0) }, uniquingKeysWith: { first, _ in first })
            .values.flatMap { $0.intervals(now: now) }
    }
}

private extension AWSHistory.Event {
    /// One interval for each stretch of updates with no quiet period in it, so
    /// history agrees with what counted at the time.
    func intervals(now: Date) -> [IncidentInterval] {
        var stretches: [[AWSHistory.Update]] = []
        for update in updates.sorted(by: { $0.timestamp < $1.timestamp }) {
            if let last = stretches.last?.last, update.timestamp - last.timestamp <= AWSStatus.quietPeriod {
                stretches[stretches.count - 1].append(update)
            } else {
                stretches.append([update])
            }
        }
        let isResolved = summary.lowercased().contains("[resolved]")
        return stretches.enumerated().compactMap { index, stretch in
            // Closing an event that had gone quiet is not a new problem.
            if index > 0, stretch.allSatisfy({ $0.status == "0" }) { return nil }
            let start = Date(timeIntervalSince1970: stretch[0].timestamp)
            let last = Date(timeIntervalSince1970: stretch[stretch.count - 1].timestamp)
            let quietFrom = last.addingTimeInterval(AWSStatus.quietPeriod)
            // AWS's worst level is a partial outage, which history shows as minor.
            let severity = HistorySeverity.minor
            if isResolved && index == stretches.count - 1 {
                return .ended(start: start, end: last, severity: severity)
            }
            return IncidentInterval(start: start, end: quietFrom > now ? nil : quietFrom, severity: severity)
        }
    }
}
