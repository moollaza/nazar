import Foundation
import AppKit
import OSLog

private let catalogLogger = Logger(subsystem: Bundle.main.bundleIdentifier ?? "StatusMonitor", category: "catalog")

// MARK: - Catalog Entry (read-only reference data)

struct CatalogEntry: Identifiable, Codable, Equatable {
    let id: String          // kebab-case slug, e.g. "github"
    let name: String        // Display name, e.g. "GitHub"
    let baseURL: String     // Status page base URL
    let type: ProviderType  // .statuspage or .rss
    let category: String    // e.g. "Developer Tools"
    let platform: String?   // "atlassian", "incident.io", etc.
    /// Statuspage component ids this entry follows when its page is shared
    /// with other products. Nil follows the whole page.
    var componentIds: [String]? = nil
    /// Bundle ids of this service's Mac apps, for apps whose name does not
    /// match the entry name ("Superhuman" is "Superhuman Mail").
    var appBundleIds: [String]? = nil
    /// The page's id in Status.io's API, for a `statusio` entry.
    var pageId: String? = nil

    /// The part of AWS it covers. Nil when it isn't AWS.
    var awsScope: AWSScope? { AWSScope(type: type, baseURL: baseURL, componentIds: componentIds) }

    /// For an AWS entry, the line under its name: what it covers and what adding
    /// it changes.
    func awsSummary(monitored: [Provider], matching query: String = "") -> String? {
        guard let awsScope else { return nil }
        let provider = Provider(from: self)
        if let all = monitored.first(where: { $0.covers(provider) }) { return "Included in \(all.name)" }
        if awsScope == .everywhere, monitored.contains(where: { $0.awsScope == .everywhere }) {
            return "\(awsScope.summary()). Untick to choose areas."
        }
        let areas = monitored.filter(provider.covers)
        let replaced = areas.count == 1 ? areas[0].name : "your \(areas.count) AWS areas"
        return awsScope.summary(matching: query) + (areas.isEmpty ? "" : ". Replaces \(replaced).")
    }

    /// Has an id, a name and a URL this build can poll.
    var isUsable: Bool {
        !id.isEmpty && !name.isEmpty && Provider(from: self).hasValidURL
    }

    enum CodingKeys: String, CodingKey {
        case id, name, type, category, platform
        case baseURL = "base_url"
        case componentIds = "component_ids"
        case appBundleIds = "app_bundle_ids"
        case pageId = "page_id"
    }
}

// MARK: - Catalog (immutable snapshot)

struct Catalog {
    let entries: [CatalogEntry]
    let categories: [String]

    /// Pre-computed category counts for picker display
    let categoryCounts: [(String, Int)]

    init(entries: [CatalogEntry]) {
        let sorted = entries.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
        let categories = Array(Set(sorted.map(\.category))).sorted()
        var countsByCategory: [String: Int] = [:]
        for entry in sorted { countsByCategory[entry.category, default: 0] += 1 }
        self.entries = sorted
        self.categories = categories
        self.categoryCounts = categories.map { ($0, countsByCategory[$0] ?? 0) }.sorted { $0.1 > $1.1 }
    }

    enum DecodeError: Error {
        case noValidEntries
    }

    /// Decodes a catalog file: the bundled copy, the cache and the hosted
    /// copy all pass through here. The file is a JSON array. An element this
    /// build cannot use (a `type` it does not know, a missing field, a base
    /// URL that is not https) is skipped, so a newer catalog degrades to the
    /// entries an older app understands. The first entry with an id wins, so a
    /// duplicate cannot move a service. A file with no usable entry throws,
    /// so an empty or garbage file never replaces a good catalog.
    static func decode(_ data: Data) throws -> Catalog {
        let elements = try JSONDecoder().decode([LossyEntry].self, from: data)
        var ids: Set<String> = []
        let entries = elements.compactMap(\.entry).filter { $0.isUsable && ids.insert($0.id).inserted }
        guard !entries.isEmpty else { throw DecodeError.noValidEntries }
        let skipped = elements.count - entries.count
        if skipped > 0 {
            catalogLogger.warning("Skipped \(skipped) unusable catalog entries")
        }
        return Catalog(entries: entries)
    }

    private struct LossyEntry: Decodable {
        let entry: CatalogEntry?
        init(from decoder: Decoder) throws {
            entry = try? CatalogEntry(from: decoder)
        }
    }

    nonisolated private static var bundledURL: URL? {
        Bundle.main.url(forResource: "catalog", withExtension: "json")
    }

    /// When the bundled file was written on the machine that built the app. Its
    /// content can be older: checking out a tag writes the file again.
    nonisolated static var bundledDate: Date? {
        bundledURL.flatMap(CatalogStore.modificationDate)
    }

    /// The catalog.json that ships in the app bundle, generated and validated
    /// by `scripts/audit-catalog.py`. A missing or malformed file is a build
    /// regression, not a runtime condition: fail loud in DEBUG, and fall back
    /// to an empty catalog in release so the app still launches.
    static let bundled: Catalog = {
        guard let url = bundledURL,
              let data = try? Data(contentsOf: url),
              let catalog = try? Catalog.decode(data) else {
            catalogLogger.error("Failed to load catalog.json — shipping a broken bundle?")
            assertionFailure("catalog.json missing or malformed — check scripts/audit-catalog.py")
            return Catalog(entries: [])
        }
        catalogLogger.info("Loaded \(catalog.entries.count) bundled catalog entries")
        return catalog
    }()

    func entries(in category: String) -> [CatalogEntry] {
        entries.filter { $0.category == category }
    }

    func search(_ query: String) -> [CatalogEntry] {
        guard !query.isEmpty else { return entries }
        let q = query.lowercased()
        // Score: 0 = name starts with query, 1 = name word starts with query,
        // 2 = name contains query, 3 = URL or an AWS region contains query
        var scored: [(entry: CatalogEntry, score: Int)] = []
        for entry in entries {
            let name = entry.name.lowercased()
            if name.hasPrefix(q) || entry.awsScope?.isShortName(q) == true {
                scored.append((entry, 0))
            } else if name.components(separatedBy: .whitespaces).contains(where: { $0.hasPrefix(q) }) {
                scored.append((entry, 1))
            } else if name.contains(q) {
                scored.append((entry, 2))
            } else if entry.baseURL.lowercased().contains(q) || entry.awsScope?.hasRegion(matching: q) == true {
                scored.append((entry, 3))
            }
        }
        return scored
            .sorted { $0.score == $1.score
                ? $0.entry.name.localizedCaseInsensitiveCompare($1.entry.name) == .orderedAscending
                : $0.score < $1.score }
            .map(\.entry)
    }

    /// Returns catalog entries that match installed applications.
    func suggestFromInstalledApps() -> [CatalogEntry] {
        var appNames: Set<String> = []
        for dir in ["/Applications", NSHomeDirectory() + "/Applications"] {
            guard let contents = try? FileManager.default.contentsOfDirectory(atPath: dir) else { continue }
            for item in contents where item.hasSuffix(".app") {
                appNames.insert(String(item.dropLast(".app".count)))
            }
        }
        return suggestions(forAppNames: appNames) { bundleId in
            NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleId) != nil
        }
    }

    /// Returns catalog entries for these app names (without ".app") and
    /// installed bundle ids.
    ///
    /// An entry matches when one of its `appBundleIds` is installed, when an
    /// app name equals the entry name, or when an app name extends it ("GitHub
    /// Desktop" matches GitHub). A catalog name that extends the app name is a
    /// different product, often from a different company, so it never matches
    /// by name: the "Sync" app is not "Sync for YNAB", and "Obsidian" is not
    /// "Obsidian Security". Give such an entry `appBundleIds` instead.
    func suggestions(forAppNames rawNames: Set<String>, isInstalled: (String) -> Bool) -> [CatalogEntry] {
        var appNames: Set<String> = []
        for raw in rawNames {
            let name = raw.lowercased()
            appNames.insert(name)
            appNames.insert(name
                .replacingOccurrences(of: " desktop", with: "")
                .replacingOccurrences(of: ".us", with: ""))
        }
        appNames = appNames.filter { $0.count >= 4 }

        return entries.filter { entry in
            if entry.appBundleIds?.contains(where: isInstalled) == true { return true }
            let entryName = entry.name.lowercased()
            guard entryName.count >= 4 else { return false }
            return appNames.contains { appName in
                appName == entryName
                    || appName.hasPrefix(entryName + " ")
                    || appName.hasPrefix(entryName + "-")
            }
        }
    }
}

// MARK: - Provider Configuration

struct Provider: Identifiable, Codable, Equatable {
    let id: UUID
    var name: String
    var baseURL: String
    var type: ProviderType
    var pollIntervalSeconds: Int
    var isEnabled: Bool
    var catalogEntryId: String?  // matches CatalogEntry.id if created from catalog
    var isMuted: Bool
    /// Component ids to follow on a shared page. `StatusManager` reads them
    /// from the catalog on load and when the catalog changes. The saved copy
    /// keeps the scope when the catalog no longer lists the service.
    var componentIds: [String]?
    /// The page's id in Status.io's API. Read from the catalog like `componentIds`.
    var pageId: String?
    /// Incidents the user chose to ignore. They don't count toward status or
    /// notify, and an entry is dropped once its incident ends.
    var incidentIgnores: [IncidentIgnore] = []
    /// Quiet incidents the user chose to count, dropped once they end.
    var countedQuietIncidents: [CountedQuietIncident] = []

    enum CodingKeys: String, CodingKey {
        case id, name, baseURL, type, pollIntervalSeconds, isEnabled, catalogEntryId, isMuted, componentIds, pageId, incidentIgnores, countedQuietIncidents
    }

    init(name: String, baseURL: String, type: ProviderType = .statuspage, pollIntervalSeconds: Int = 60, isEnabled: Bool = true, catalogEntryId: String? = nil, isMuted: Bool = false, componentIds: [String]? = nil, pageId: String? = nil) {
        self.id = UUID()
        self.name = name
        self.baseURL = baseURL.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        self.type = type
        self.pollIntervalSeconds = max(30, pollIntervalSeconds)
        self.isEnabled = isEnabled
        self.catalogEntryId = catalogEntryId
        self.isMuted = isMuted
        self.componentIds = componentIds
        self.pageId = pageId
    }

    init(from entry: CatalogEntry) {
        self.init(name: entry.name, baseURL: entry.baseURL, type: entry.type, catalogEntryId: entry.id, componentIds: entry.componentIds, pageId: entry.pageId)
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(UUID.self, forKey: .id)
        name = try container.decode(String.self, forKey: .name)
        baseURL = try container.decode(String.self, forKey: .baseURL)
        type = try container.decode(ProviderType.self, forKey: .type)
        pollIntervalSeconds = try container.decode(Int.self, forKey: .pollIntervalSeconds)
        isEnabled = try container.decode(Bool.self, forKey: .isEnabled)
        catalogEntryId = try container.decodeIfPresent(String.self, forKey: .catalogEntryId)
        isMuted = try container.decodeIfPresent(Bool.self, forKey: .isMuted) ?? false
        componentIds = try container.decodeIfPresent([String].self, forKey: .componentIds)
        pageId = try container.decodeIfPresent(String.self, forKey: .pageId)
        incidentIgnores = try container.decodeIfPresent([IncidentIgnore].self, forKey: .incidentIgnores) ?? []
        countedQuietIncidents = try container.decodeIfPresent([CountedQuietIncident].self, forKey: .countedQuietIncidents) ?? []
    }

    /// True when both poll the same page for the same components.
    func watchesSameFeed(as other: Provider) -> Bool {
        baseURL == other.baseURL && componentIds.map { Set($0) } == other.componentIds.map { Set($0) }
    }

    /// True when `other` reads the same feed the same way, so one's result
    /// is valid for the other.
    func pollsSameFeed(as other: Provider) -> Bool {
        type == other.type && pageId == other.pageId && watchesSameFeed(as: other)
    }

    /// The part of AWS it covers. Nil when it isn't AWS.
    var awsScope: AWSScope? { AWSScope(type: type, baseURL: baseURL, componentIds: componentIds) }

    /// Keeps what the user chose in the entries this one replaces.
    mutating func takeOver(_ others: [Provider]) {
        isMuted = isMuted || others.allSatisfy(\.isMuted)
        for other in others {
            incidentIgnores += other.incidentIgnores.filter { new in !incidentIgnores.contains { $0.id == new.id } }
            countedQuietIncidents += other.countedQuietIncidents.filter { new in !countedQuietIncidents.contains { $0.id == new.id } }
        }
    }

    var isAWSArea: Bool { awsScope?.isArea == true }

    /// True when this watches all of AWS and `other` is one of its areas.
    func covers(_ other: Provider) -> Bool { awsScope == .everywhere && other.isAWSArea }

    var hasValidURL: Bool {
        guard let url = URL(string: baseURL),
              let scheme = url.scheme?.lowercased(),
              scheme == "https",
              let host = url.host,
              !host.isEmpty else {
            return false
        }
        switch type {
        case .apple: return AppleSystemStatus.feedURL(for: baseURL) != nil
        case .slack: return SlackStatus.isStatusPage(baseURL)
        case .statusio: return pageId.flatMap(StatusIO.statusURL(pageId:)) != nil
        case .aws: return awsScope != nil
        case .statuspage, .rss, .betterstack, .instatus, .datadog, .pagerduty, .checkly, .livck: return true
        }
    }

    var apiURL: URL? {
        guard hasValidURL else { return nil }
        switch type {
        case .statuspage:
            return URL(string: "\(baseURL)/api/v2/summary.json")
        case .rss:
            return URL(string: baseURL)
        case .betterstack:
            return URL(string: "\(baseURL)/index.json")
        case .instatus:
            return URL(string: "\(baseURL)/summary.json")
        case .datadog:
            return URL(string: "\(baseURL)/config.json")
        case .pagerduty:
            return URL(string: "\(baseURL)/api/impacted_services")
        case .checkly:
            return URL(string: "\(baseURL)/api/v1/summary.json")
        case .livck:
            return URL(string: "\(baseURL)/status.json")
        case .apple:
            return AppleSystemStatus.feedURL(for: baseURL)
        case .slack:
            return SlackStatus.currentURL
        case .statusio:
            return pageId.flatMap(StatusIO.statusURL(pageId:))
        case .aws:
            return URL(string: AWSStatus.feedURL)
        }
    }

    /// Incident history, for the providers that publish it apart from their
    /// status endpoint. Datadog's and Better Stack's status already carries it.
    var historyFeed: HistoryFeed? {
        guard hasValidURL, let url = URL(string: baseURL) else { return nil }
        if let awsScope { return .aws(awsScope) }
        switch type {
        case .statuspage: return .statuspage(url.appendingPathComponent("api/v2/incidents.json"), componentIds: componentIds)
        case .slack: return .slack
        case .rss where url.host == "status.cloud.google.com": return .googleCloud(productIds: componentIds)
        case .rss, .betterstack, .instatus, .datadog, .pagerduty, .checkly, .livck, .apple, .statusio, .aws: return nil
        }
    }

    /// A page inside this status page, such as `incidents/<id>`.
    func page(_ path: String) -> URL? {
        guard hasValidURL else { return nil }
        return URL(string: baseURL)?.appending(path: path)
    }

    /// URL suitable for opening in the user's browser (NSWorkspace.open). Nil
    /// when the baseURL is not a valid https URL — prevents `file://`,
    /// `javascript:`, `x-apple.*` and other schemes from reaching NSWorkspace.
    var externalURL: URL? {
        guard hasValidURL else { return nil }
        return URL(string: awsScope == nil ? baseURL : AWSStatus.pageURL)
    }
}

enum ProviderType: String, Codable, CaseIterable {
    case statuspage   // Atlassian Statuspage JSON API
    case betterstack  // Better Stack status page JSON:API (index.json)
    case instatus     // Instatus status page JSON (summary.json)
    case datadog      // Datadog status page JSON (config.json)
    case pagerduty    // PagerDuty status page JSON (/api/impacted_services and siblings)
    case checkly      // Checkly status page JSON (/api/v1/summary.json and components.json)
    case livck        // LIVCK status page JSON (/status.json)
    case rss          // Generic RSS/Atom feed
    case apple        // Apple System Status JSON feeds (fixed endpoints)
    case slack        // Slack status API (fixed endpoint)
    case statusio     // Status.io public API, by the catalog entry's page_id
    case aws          // One area of AWS, by the catalog entry's component_ids (fixed endpoints)

    /// Apple's, Slack's and AWS's feeds are fixed endpoints, and a Status.io page's URL
    /// doesn't say its API id, so users cannot point one at a custom URL.
    var acceptsCustomURL: Bool {
        switch self {
        case .statuspage, .rss, .betterstack, .instatus, .datadog, .pagerduty, .checkly, .livck: return true
        case .apple, .slack, .statusio, .aws: return false
        }
    }

    /// Name shown in the UI. The raw values are saved in user settings and the catalog, so they can't change.
    var displayName: String {
        switch self {
        case .statuspage: return "Statuspage or incident.io"
        case .betterstack: return "Better Stack"
        case .instatus: return "Instatus"
        case .datadog: return "Datadog"
        case .pagerduty: return "PagerDuty"
        case .checkly: return "Checkly"
        case .livck: return "LIVCK"
        case .rss: return "RSS or Atom feed"
        case .apple: return "Apple System Status"
        case .slack: return "Slack"
        case .statusio: return "Status.io"
        case .aws: return "AWS Health Dashboard"
        }
    }
}

// MARK: - Atlassian Statuspage API Response

struct StatuspageSummary: Codable {
    let page: StatuspagePage
    let status: StatuspageOverall
    let components: [StatuspageComponent]
    let incidents: [StatuspageIncident]?
    let scheduledMaintenances: [StatuspageIncident]?

    enum CodingKeys: String, CodingKey {
        case page, status, components, incidents
        case scheduledMaintenances = "scheduled_maintenances"
    }
}

struct StatuspagePage: Codable {
    let name: String
    let url: String
    let updatedAt: String?

    enum CodingKeys: String, CodingKey {
        case name, url
        case updatedAt = "updated_at"
    }
}

struct StatuspageOverall: Codable {
    let indicator: String      // "none", "minor", "major", "critical"
    let description: String
}

struct StatuspageComponent: Codable, Identifiable {
    let id: String
    let name: String
    let status: String
    let description: String?
    let updatedAt: String?
    let group: Bool?
    let groupId: String?

    enum CodingKeys: String, CodingKey {
        case id, name, status, description
        case updatedAt = "updated_at"
        case group
        case groupId = "group_id"
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(String.self, forKey: .id)
        name = try container.decode(String.self, forKey: .name)
        status = try container.decode(String.self, forKey: .status)
        description = try container.decodeIfPresent(String.self, forKey: .description)
        updatedAt = try container.decodeIfPresent(String.self, forKey: .updatedAt)
        group = try container.decodeIfPresent(Bool.self, forKey: .group)
        groupId = try container.decodeIfPresent(String.self, forKey: .groupId)
    }
}

struct StatuspageIncident: Codable, Identifiable {
    let id: String
    let name: String
    let status: String
    let impact: String
    let createdAt: String?
    let updatedAt: String
    let incidentUpdates: [StatuspageIncidentUpdate]?
    let components: [StatuspageComponentRef]?

    /// True for an id from Atlassian or incident.io, which give each incident
    /// and maintenance a page at `/incidents/<id>`. Pages that only copy their
    /// JSON use other ids, and that address can be a 404 there.
    var hasPage: Bool { id.wholeMatch(of: #/[a-z0-9]{12}|[A-Z0-9]{26}/#) != nil }

    enum CodingKeys: String, CodingKey {
        case id, name, status, impact, components
        case createdAt = "created_at"
        case updatedAt = "updated_at"
        case incidentUpdates = "incident_updates"
    }
}

extension StatuspageSummary {
    /// The part of a shared page that covers one product: the listed
    /// components, the children of listed groups, and the incidents and
    /// maintenances tagged with them. Untagged incidents are dropped, since
    /// on a shared page they are mostly about other products. The page-wide
    /// indicator covers every product, so the scoped indicator is the worst
    /// impact among the kept incidents. Nil when no listed component is on
    /// the page.
    func scoped(to ids: [String]) -> StatuspageSummary? {
        let listed = Set(ids)
        let followed = Set(components
            .filter { $0.group != true && $0.isFollowed(by: listed) }
            .map(\.id))
        guard !followed.isEmpty else { return nil }

        let isTagged: (StatuspageIncident) -> Bool = { incident in
            incident.components?.contains { $0.isFollowed(by: listed) } == true
        }
        let keptIncidents = incidents?.filter(isTagged)
        let impacts = ["none", "minor", "major", "critical"]
        let worst = (keptIncidents ?? []).compactMap { impacts.firstIndex(of: $0.impact) }.max() ?? 0

        return StatuspageSummary(
            page: page,
            status: StatuspageOverall(indicator: impacts[worst], description: ""),
            // Groups stay so child components keep their group name.
            components: components.filter { $0.group == true || followed.contains($0.id) },
            incidents: keptIncidents,
            scheduledMaintenances: scheduledMaintenances?.filter(isTagged)
        )
    }
}

/// An affected component as listed on an incident.
struct StatuspageComponentRef: Codable {
    let id: String
    let groupId: String?

    enum CodingKeys: String, CodingKey {
        case id
        case groupId = "group_id"
    }
}

/// A component that a scoped entry follows when its own id or its group's
/// id is listed.
protocol StatuspageComponentMember {
    var id: String { get }
    var groupId: String? { get }
}

extension StatuspageComponentMember {
    func isFollowed(by listed: Set<String>) -> Bool {
        listed.contains(id) || groupId.map(listed.contains) == true
    }
}

extension StatuspageComponent: StatuspageComponentMember {}
extension StatuspageComponentRef: StatuspageComponentMember {}

struct StatuspageIncidentUpdate: Codable {
    let id: String?          // optional: some incident.io pages send updates without one
    let status: String
    let body: String?        // optional — incident.io variants sometimes omit body
    let createdAt: String?   // optional — some responses omit created_at on silently-created updates

    enum CodingKeys: String, CodingKey {
        case id, status, body
        case createdAt = "created_at"
    }
}

// MARK: - Better Stack Status Page API Response
//
// Better Stack status pages expose a JSON:API document at `{base_url}/index.json`:
// https://betterstack.com/docs/uptime/status-pages/subscribing-to-status-updates/subscribing-to-api/
//
// Shape:
//   {
//     "data": { "attributes": { "aggregate_state": "operational" } },
//     "included": [
//       { "id": "…", "type": "status_page_resource",
//         "attributes": { "public_name": "API", "status": "operational",
//                         "status_page_section_id": 163 } },
//       { "id": "…", "type": "status_page_section", "attributes": { "name": "Core" } },
//       { "id": "…", "type": "status_report",
//         "attributes": { "title": "…", "report_type": "incident",
//                         "aggregate_state": "investigating" },
//         "relationships": { "status_updates": { "data": [ { "id": "…" } ] } } },
//       { "id": "…", "type": "status_update",
//         "attributes": { "message": "…", "published_at": "2026-01-01T00:00:00Z" } }
//     ]
//   }
//
// `included` is heterogeneous (discriminated by `type`), so every payload field is
// optional and only the ones matching a resource's `type` are populated.

struct BetterStackIndex: Codable {
    let data: BetterStackPage
    let included: [BetterStackIncluded]?
}

struct BetterStackPage: Codable {
    let attributes: BetterStackPageAttributes
}

struct BetterStackPageAttributes: Codable {
    let aggregateState: String     // "operational", "degraded", "downtime", "maintenance", …

    enum CodingKeys: String, CodingKey {
        case aggregateState = "aggregate_state"
    }
}

struct BetterStackIncluded: Codable {
    let id: String
    let type: String               // "status_page_resource", "status_page_section", "status_report", "status_update"
    let attributes: BetterStackAttributes?
    let relationships: BetterStackRelationships?
}

/// Payload fields for every `included` type, all optional since the shape is
/// discriminated by `type` (JSON:API polymorphism).
struct BetterStackAttributes: Codable {
    // status_page_resource
    let publicName: String?        // display name of the monitored resource
    let status: String?            // "operational", "degraded", "downtime", "maintenance", "not_monitored"
    let statusPageSectionId: BetterStackReferenceID?
    let statusHistory: BetterStackHistory?
    // status_page_section
    let name: String?              // section display name
    // status_update
    let message: String?
    let publishedAt: String?
    // status_report
    let title: String?
    let reportType: String?        // "incident", "maintenance", …
    let reportAggregateState: String?  // "resolved" means the report is closed
    let affectedResources: [BetterStackAffectedResource]?

    enum CodingKeys: String, CodingKey {
        case name, status, message, title
        case publicName = "public_name"
        case statusPageSectionId = "status_page_section_id"
        case statusHistory = "status_history"
        case publishedAt = "published_at"
        case reportType = "report_type"
        case reportAggregateState = "aggregate_state"
        case affectedResources = "affected_resources"
    }
}

/// A resource's chart, one entry per day. Empty when it can't be read, so a
/// change there can't fail the page's current status.
struct BetterStackHistory: Codable {
    struct Day: Codable {
        let day: String
        let status: String
        let downtimeDuration: Double?
        let maintenanceDuration: Double?

        enum CodingKeys: String, CodingKey {
            case day, status
            case downtimeDuration = "downtime_duration"
            case maintenanceDuration = "maintenance_duration"
        }
    }

    let days: [Day]

    init(from decoder: Decoder) throws {
        days = (try? decoder.singleValueContainer().decode([Day].self)) ?? []
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(days)
    }
}

struct BetterStackAffectedResource: Codable {
    let resourceId: BetterStackReferenceID?
    let status: String?

    enum CodingKeys: String, CodingKey {
        case status
        case resourceId = "status_page_resource_id"
    }
}

/// Better Stack refers to a section or resource by number or string, while
/// that item's own `id` is a string. Either form is read, so a type change
/// can't fail the whole page.
struct BetterStackReferenceID: Codable {
    let value: String

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if let number = try? container.decode(Int.self) {
            value = String(number)
        } else {
            value = try container.decode(String.self)
        }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(value)
    }
}

struct BetterStackRelationships: Codable {
    let statusUpdates: BetterStackStatusUpdateRefs?

    enum CodingKeys: String, CodingKey {
        case statusUpdates = "status_updates"
    }
}

struct BetterStackStatusUpdateRefs: Codable {
    let data: [BetterStackRef]?
}

struct BetterStackRef: Codable {
    let id: String
}

// MARK: - Normalized Status Model (internal)

enum ComponentStatus: String, Codable, Comparable, CaseIterable {
    case operational
    case degradedPerformance = "degraded_performance"
    case partialOutage = "partial_outage"
    case majorOutage = "major_outage"
    case underMaintenance = "under_maintenance"
    case unknown

    var severity: Int {
        switch self {
        case .operational: return 0
        case .unknown: return 1            // elevated so unrecognised/errored state surfaces instead of masquerading as healthy
        case .degradedPerformance: return 2
        case .underMaintenance: return 2
        case .partialOutage: return 3
        case .majorOutage: return 4
        }
    }

    static func < (lhs: ComponentStatus, rhs: ComponentStatus) -> Bool {
        lhs.severity < rhs.severity
    }

    /// No worse than `known`. Maintenance and degraded rank the same, but a
    /// component that is degraded after maintenance is a new problem.
    func isCovered(by known: ComponentStatus) -> Bool {
        severity <= known.severity && !(self == .degradedPerformance && known == .underMaintenance)
    }

    var label: String {
        switch self {
        case .operational: return "Operational"
        case .degradedPerformance: return "Degraded"
        case .partialOutage: return "Partial Outage"
        case .majorOutage: return "Major Outage"
        case .underMaintenance: return "Maintenance"
        case .unknown: return "Unknown"
        }
    }

    /// Status dot and icon color. In light mode the system green, yellow,
    /// orange and gray fall below the 3:1 a state indicator needs on the
    /// window background (1.5:1 for yellow), so light mode uses darker
    /// Tailwind shades instead.
    var color: NSColor {
        switch self {
        case .operational: return NSColor.adaptive(light: 0x15803D, dark: .systemGreen)
        case .degradedPerformance: return NSColor.adaptive(light: 0xB45309, dark: .systemYellow)
        case .underMaintenance: return NSColor.adaptive(light: 0x2563EB, dark: .systemBlue)
        case .partialOutage: return NSColor.adaptive(light: 0xEA580C, dark: .systemOrange)
        case .majorOutage: return .systemRed
        case .unknown: return NSColor.adaptive(light: 0x6B7280, dark: .systemGray)
        }
    }


    /// High-contrast color safe for use as text foreground (meets WCAG 4.5:1 on light/dark backgrounds)
    var textColor: NSColor {
        switch self {
        case .operational: return NSColor(name: nil) { appearance in
            appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
                ? .systemGreen
                : NSColor(red: 0.08, green: 0.40, blue: 0.15, alpha: 1) // dark green #166534
        }
        case .underMaintenance: return NSColor.adaptive(light: 0x1E40AF, dark: NSColor(srgbRed: 0.58, green: 0.77, blue: 0.99, alpha: 1)) // blue-800 / blue-300 #93c5fd
        case .degradedPerformance: return NSColor(name: nil) { appearance in
            appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
                ? .systemYellow
                : NSColor(red: 0.52, green: 0.35, blue: 0.0, alpha: 1) // dark amber #855A00
        }
        case .partialOutage: return NSColor(name: nil) { appearance in
            appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
                ? .systemOrange
                : NSColor(red: 0.60, green: 0.22, blue: 0.02, alpha: 1) // dark orange #9a3412
        }
        case .majorOutage: return NSColor(name: nil) { appearance in
            appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
                ? NSColor(red: 0.99, green: 0.65, blue: 0.65, alpha: 1) // red-300 #fca5a5; systemRed is 3.7:1 on #323232
                : NSColor(red: 0.60, green: 0.04, blue: 0.04, alpha: 1) // dark red #991b1b
        }
        case .unknown: return .secondaryText
        }
    }

    /// Badge text and background, one pair per appearance: 800-shade on
    /// 100-shade in light mode, 300-shade on 900-shade in dark mode.
    /// StatusBadge reads these; they are the only place the pairs live.
    var badgeColors: (text: NSColor, background: NSColor) {
        func rgb(_ r: CGFloat, _ g: CGFloat, _ b: CGFloat) -> NSColor {
            NSColor(srgbRed: r, green: g, blue: b, alpha: 1)
        }
        switch self {
        case .majorOutage:
            return (NSColor.adaptive(light: rgb(0.60, 0.04, 0.04), dark: rgb(0.988, 0.647, 0.647)), // #991b1b, #fca5a5
                    NSColor.adaptive(light: rgb(0.996, 0.89, 0.89), dark: rgb(0.45, 0.06, 0.06))) // #fee2e2, #7f1d1d
        case .partialOutage:
            return (NSColor.adaptive(light: rgb(0.60, 0.22, 0.02), dark: rgb(0.99, 0.73, 0.47)), // #9a3412, #fdba74
                    NSColor.adaptive(light: rgb(1.0, 0.93, 0.84), dark: rgb(0.49, 0.15, 0.01))) // #ffedd5, #7c2d12
        case .degradedPerformance:
            return (NSColor.adaptive(light: rgb(0.57, 0.29, 0.01), dark: rgb(0.99, 0.82, 0.36)), // #92400e, #fcd34d
                    NSColor.adaptive(light: rgb(0.996, 0.95, 0.78), dark: rgb(0.47, 0.22, 0.01))) // #fef3c7, #78350f
        case .underMaintenance:
            return (NSColor.adaptive(light: rgb(0.12, 0.25, 0.69), dark: rgb(0.58, 0.77, 0.99)), // #1e40af, #93c5fd
                    NSColor.adaptive(light: rgb(0.86, 0.92, 1.0), dark: rgb(0.12, 0.23, 0.54))) // #dbeafe, #1e3a8a
        case .unknown:
            return (NSColor.adaptive(light: rgb(0.22, 0.25, 0.32), dark: rgb(0.61, 0.64, 0.69)), // #374151, #9ca3af
                    NSColor.adaptive(light: rgb(0.95, 0.96, 0.96), dark: rgb(0.19, 0.22, 0.26))) // #f3f4f6, #1f2937
        case .operational:
            return (NSColor.adaptive(light: rgb(0.08, 0.40, 0.15), dark: rgb(0.52, 0.90, 0.60)), // #166534, #86efac
                    NSColor.adaptive(light: rgb(0.86, 0.99, 0.91), dark: rgb(0.08, 0.33, 0.14))) // #dcfce7, #14532d
        }
    }

    /// Menu bar icon. Operational is a template image, so it follows the
    /// menu bar like other status items. Other states draw in `color`:
    /// `contentTintColor` tints only template images, so a non-template
    /// symbol would draw in its default black. The tint fills the symbol's
    /// own shape at draw time, which keeps glyph cutouts (the x in
    /// `xmark.circle.fill`) and resolves `color` for the menu bar's appearance.
    var menuBarImage: NSImage? {
        guard let symbol = menuBarSymbol else { return nil }
        guard self != .operational else {
            symbol.isTemplate = true
            return symbol
        }
        let color = color
        let image = NSImage(size: symbol.size, flipped: false) { rect in
            symbol.draw(in: rect)
            color.set()
            rect.fill(using: .sourceAtop)
            return true
        }
        image.accessibilityDescription = label
        return image
    }

    /// SF Symbol for this status in the menu bar and the panel.
    var symbolName: String {
        switch self {
        case .operational: return "checkmark.circle.fill"
        case .degradedPerformance, .partialOutage: return "exclamationmark.triangle.fill"
        case .underMaintenance: return "wrench.fill"
        case .majorOutage: return "xmark.circle.fill"
        case .unknown: return "questionmark.circle.fill"
        }
    }

    /// The untinted symbol behind `menuBarImage`.
    var menuBarSymbol: NSImage? {
        NSImage(systemSymbolName: symbolName, accessibilityDescription: label)?
            .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 14, weight: .medium))
    }

    init(fromStatuspage raw: String) {
        self = ComponentStatus(rawValue: raw) ?? .unknown
    }

    init(fromIndicator raw: String) {
        switch raw {
        case "none": self = .operational
        case "minor": self = .degradedPerformance
        case "major": self = .partialOutage
        case "critical": self = .majorOutage
        case "maintenance": self = .underMaintenance
        default: self = .unknown
        }
    }

    /// Maps Instatus vocabulary to Nazar's component model. Instatus uses
    /// SCREAMINGCASE for both page status and incident impact, sharing most
    /// values between the two.
    init(fromInstatus raw: String) {
        switch raw.uppercased() {
        case "UP", "OPERATIONAL": self = .operational
        case "DEGRADEDPERFORMANCE": self = .degradedPerformance
        case "PARTIALOUTAGE", "MINOROUTAGE", "HASISSUES": self = .partialOutage
        case "MAJOROUTAGE": self = .majorOutage
        case "UNDERMAINTENANCE", "MAINTENANCE": self = .underMaintenance
        default: self = .unknown
        }
    }

    /// Maps Datadog status-page component vocabulary to Nazar's model.
    /// Datadog publishes no page-level rollup, so these component values are
    /// the only status signal the page carries.
    init(fromDatadog raw: String) {
        switch raw.lowercased().replacingOccurrences(of: "_", with: "") {
        case "operational", "up": self = .operational
        case "degraded", "degradedperformance": self = .degradedPerformance
        case "partialoutage", "minoroutage": self = .partialOutage
        case "down", "outage", "majoroutage", "fulloutage": self = .majorOutage
        case "maintenance", "undermaintenance": self = .underMaintenance
        default: self = .unknown
        }
    }

    /// Maps the last segment of a PagerDuty post-enum key (for example
    /// `incident/impacts/partial_outage`) to Nazar's model. The enum ids
    /// differ on every page, but these keys are fixed by PagerDuty.
    init(fromPagerDuty key: String) {
        switch PagerDutyPostEnum.state(fromKey: key) {
        case "operational": self = .operational
        case "partial_outage": self = .partialOutage
        case "outage": self = .majorOutage
        case "maintenance": self = .underMaintenance
        default: self = .unknown
        }
    }

    /// Maps Better Stack status vocabulary (aggregate_state and resource status)
    /// to Nazar's component model. Unrecognised values surface as `.unknown`
    /// rather than masquerading as healthy.
    init(fromBetterStack raw: String) {
        switch raw {
        case "operational": self = .operational
        case "degraded": self = .degradedPerformance
        case "downtime": self = .majorOutage
        case "maintenance", "under_maintenance": self = .underMaintenance
        default: self = .unknown
        }
    }
}

// MARK: - Instatus API Response

// Instatus status pages expose JSON at `{base_url}/summary.json`. The payload
// is small: overall page status, plus active incidents and maintenances only
// when some are open. There is no component list here — that lives at
// `/components.json`, a second request this parser does not make.
//
// Note the page status can lag: a page reporting "UP" may still carry an
// active incident with DEGRADEDPERFORMANCE impact, so the parser takes the
// worst of the two rather than trusting `page.status` alone.
struct InstatusSummary: Codable {
    let page: InstatusPage
    let activeIncidents: [InstatusIncident]?
    let activeMaintenances: [InstatusMaintenance]?
}

struct InstatusPage: Codable {
    let name: String
    let url: String?
    let status: String
}

struct InstatusIncident: Codable {
    let id: String
    let name: String
    let started: String?
    let status: String?
    let impact: String?
    let url: String?
    let updatedAt: String?
    let lastUpdate: InstatusUpdate?
}

struct InstatusMaintenance: Codable {
    let id: String
    let name: String
    let start: String?
    let status: String?
    let duration: Int?
    let url: String?
    let updatedAt: String?
    let lastUpdate: InstatusUpdate?
}

/// The newest message posted on an incident or maintenance.
struct InstatusUpdate: Codable {
    let message: String?
    let createdAt: String?
}

// MARK: - Datadog Status Page Response

// Datadog-hosted status pages serve a client-rendered shell; the page data it
// renders from lives at `{base_url}/config.json`. The payload carries the whole
// page, not just a summary: every component, the full incident history, and
// scheduled maintenances. It also embeds base64 `data:` blobs for the favicon
// and logo, which is why these types decode only the fields the app uses —
// the blobs are skipped rather than held in memory.
//
// Unlike Atlassian there is no `status.indicator` rollup, so the overall
// status has to be derived from `components[].status`. Unlike Instatus the
// incident array is *history*, not active incidents: entries carry `resolved`
// and must be filtered on it.
struct DatadogConfig: Codable {
    let name: String
    let components: [DatadogComponent]
    let incidents: [DatadogIncident]?
    let maintenances: [DatadogMaintenance]?

    /// The components in page order, with each group replaced by its members.
    var flattenedComponents: [(component: DatadogComponent, group: String?)] {
        DatadogComponent.inPageOrder(components).flatMap { top in
            top.components.map { members in
                DatadogComponent.inPageOrder(members).map { ($0, top.name) }
            } ?? [(top, nil)]
        }
    }
}

struct DatadogComponent: Codable {
    let id: String
    let name: String
    /// Missing on a group, whose members carry the status.
    let status: String?
    let position: Int?
    let type: String?
    /// A group's members.
    let components: [DatadogComponent]?

    static func inPageOrder(_ components: [DatadogComponent]) -> [DatadogComponent] {
        components.sorted { ($0.position ?? Int.max) < ($1.position ?? Int.max) }
    }
}

struct DatadogIncident: Codable {
    let id: String
    let title: String?
    let description: String?
    let currentStatus: String?
    let resolved: Bool?
    let publishedDate: String?
    let resolvedDate: String?
    let lastModifiedAt: String?
    let componentsAffected: [DatadogComponent]?
    let timeline: [DatadogTimelineEntry]?
}

/// `maintenances` is history too, but unlike incidents its entries carry no
/// `resolved` flag: `currentStatus` goes scheduled, in_progress, completed,
/// or ends as canceled.
struct DatadogMaintenance: Codable {
    let id: String
    let title: String?
    let scheduledDescription: String?
    let currentStatus: String?
    let startDate: String?
    /// The planned end until the maintenance completes.
    let completedDate: String?
    let publishedDate: String?
    let lastModifiedAt: String?
    let componentsAffected: [DatadogComponent]?
    let timeline: [DatadogTimelineEntry]?

    var isInProgress: Bool { currentStatus?.lowercased() == "in_progress" }
    var isCompleted: Bool { currentStatus?.lowercased() == "completed" }
}

/// One posted update on an incident or maintenance. Datadog returns these
/// newest-first, so `timeline.first` is the latest update.
struct DatadogTimelineEntry: Codable {
    let id: String
    let status: String?
    let description: String?
    let createdAt: String?
    let startedAt: String?
}

// MARK: - PagerDuty Status Page Response

// PagerDuty-hosted status pages are a client-rendered app. Its data comes from
// four public endpoints under `{base_url}/api/`, and a poll needs all four:
//
// - `impacted_services`: the services with an open impact, and the impact's
//   severity id. A healthy page returns an empty list. This is the status.
// - `post_enums`: maps each severity and status id to a fixed key such as
//   `incident/impacts/outage`. The ids differ on every page.
// - `services`: the service names.
// - `posts?is_featured=true`: open incidents and scheduled or in-progress
//   maintenances, with their updates.
//
// The page's embedded `globalStatusHeadline` is static text the page owner
// typed, not a status, so it is not read.
struct PagerDutyPage {
    let impacted: PagerDutyImpactedServices
    let enums: PagerDutyPostEnums
    let services: PagerDutyServices
    let posts: PagerDutyPosts

    init(impacted: Data, enums: Data, services: Data, posts: Data) throws {
        let decoder = JSONDecoder()
        self.impacted = try decoder.decode(PagerDutyImpactedServices.self, from: impacted)
        self.enums = try decoder.decode(PagerDutyPostEnums.self, from: enums)
        self.services = try decoder.decode(PagerDutyServices.self, from: services)
        self.posts = try decoder.decode(PagerDutyPosts.self, from: posts)
    }
}

struct PagerDutyImpactedServices: Codable {
    let impactedServices: [PagerDutyImpactedService]

    enum CodingKeys: String, CodingKey {
        case impactedServices = "impacted_services"
    }
}

struct PagerDutyImpactedService: Codable {
    let serviceId: String
    let impactSeverityId: String

    enum CodingKeys: String, CodingKey {
        case serviceId = "service_id"
        case impactSeverityId = "impact_severity_id"
    }
}

struct PagerDutyPostEnums: Codable {
    let postEnums: [PagerDutyPostEnum]

    enum CodingKeys: String, CodingKey {
        case postEnums = "post_enums"
    }
}

struct PagerDutyPostEnum: Codable {
    let id: String
    let name: String
    let layoutSettings: LayoutSettings?

    struct LayoutSettings: Codable {
        let key: String?
    }

    /// The last segment of the key: `in_progress` for `maintenance/status/in_progress`.
    var state: String? { layoutSettings?.key.map(Self.state(fromKey:)) }

    static func state(fromKey key: String) -> String {
        key.split(separator: "/").last.map(String.init) ?? key
    }

    enum CodingKeys: String, CodingKey {
        case id, name
        case layoutSettings = "layout_settings"
    }
}

struct PagerDutyServices: Codable {
    let services: [PagerDutyService]
}

struct PagerDutyService: Codable {
    let id: String
    let name: String
    let displayName: String?
    /// Missing means active.
    let isActive: Bool?

    enum CodingKeys: String, CodingKey {
        case id, name
        case displayName = "display_name"
        case isActive = "is_active"
    }
}

struct PagerDutyPosts: Codable {
    let posts: [PagerDutyPost]
}

struct PagerDutyPost: Codable {
    let id: String
    let title: String?
    let postType: String?
    let lastUpdateAt: Int64?
    let latestUpdate: PagerDutyPostUpdate?
    /// Oldest first.
    let updates: [PagerDutyPostUpdate]?

    var isMaintenance: Bool { postType == "maintenance" }

    enum CodingKeys: String, CodingKey {
        case id, title, updates
        case postType = "post_type"
        case lastUpdateAt = "last_update_at"
        case latestUpdate = "latest_update"
    }
}

struct PagerDutyPostUpdate: Codable {
    let id: String
    let message: String?
    /// Milliseconds since the Unix epoch.
    let reportedAt: Int64?
    let statusId: String?
    let impacts: [PagerDutyImpact]?

    enum CodingKeys: String, CodingKey {
        case id, message, impacts
        case reportedAt = "reported_at"
        case statusId = "status_id"
    }
}

struct PagerDutyImpact: Codable {
    let serviceId: String
    let severityId: String

    enum CodingKeys: String, CodingKey {
        case serviceId = "service_id"
        case severityId = "severity_id"
    }
}

/// Why the last check of a status page failed.
enum PollError: Error, Equatable {
    case invalidURL
    case nonHTTP
    case http(Int)
    case tooLarge(Int)
    case network(URLError.Code)
    case formatNotRecognized
    case feedNotParsed
    case followedComponentsMissing
    case temporarilyUnavailable
    case unreadable

    var message: String {
        switch self {
        case .invalidURL: return "Invalid URL — must be https:// with a valid host"
        case .nonHTTP: return "Non-HTTP response"
        case .http(let code): return Self.message(forHTTP: code)
        case .tooLarge(let bytes): return "Response too large (\(bytes / 1_000_000) MB)"
        case .network(let code): return Self.message(forNetwork: code)
        case .formatNotRecognized: return "Status format not recognized"
        case .feedNotParsed: return "Could not parse RSS feed"
        case .followedComponentsMissing: return "Followed components not found on status page"
        case .temporarilyUnavailable: return "Apple status is temporarily unavailable"
        case .unreadable: return "Unable to read status page"
        }
    }

    /// True when the Mac itself has no connection.
    var isOffline: Bool {
        switch self {
        case .network(.notConnectedToInternet), .network(.dataNotAllowed): return true
        default: return false
        }
    }

    /// True when the failure points at the catalog entry (a moved or changed
    /// page) rather than the connection or a temporary fault. An unknown host
    /// also happens offline, so it counts only while another service works.
    func suggestsWrongEntry(othersWorking: Bool) -> Bool {
        switch self {
        case .http(let code): return code == 404 || code == 410 || (300...399).contains(code)
        case .network(.cannotFindHost), .network(.dnsLookupFailed): return othersWorking
        case .formatNotRecognized, .feedNotParsed, .followedComponentsMissing: return true
        case .invalidURL, .nonHTTP, .tooLarge, .network, .temporarilyUnavailable, .unreadable: return false
        }
    }

    private static func message(forHTTP code: Int) -> String {
        switch code {
        case 401, 403: return "Access denied (\(code))"
        case 404: return "Status page not found (404) — URL may have changed"
        case 429: return "Rate limited (429)"
        case 500...599: return "Status page unavailable (\(code))"
        case 300...399: return "Unexpected redirect (\(code))"
        default: return "HTTP \(code)"
        }
    }

    private static func message(forNetwork code: URLError.Code) -> String {
        switch code {
        case .notConnectedToInternet: return "No internet connection"
        case .timedOut: return "Request timed out"
        case .cannotFindHost, .dnsLookupFailed: return "Cannot find host"
        case .cannotConnectToHost: return "Cannot connect to host"
        case .secureConnectionFailed, .serverCertificateUntrusted:
            return "Secure connection failed"
        default: return "Network error"
        }
    }
}

struct ProviderSnapshot: Identifiable {
    let id: UUID                        // matches Provider.id
    let name: String
    var overallStatus: ComponentStatus
    var components: [ComponentSnapshot]
    var activeIncidents: [IncidentSnapshot]
    /// When the page was last read. Nil until a check succeeds.
    var lastUpdated: Date?
    var error: PollError?
    /// Incidents the user ignored and quiet ones, kept out of `activeIncidents`
    /// and status.
    var ignoredIncidents: [IncidentSnapshot] = []
    /// Which of `ignoredIncidents` are there for being quiet, not by the user's
    /// choice.
    private(set) var autoIgnoredIds: Set<String> = []
    /// Which of `ignoredIncidents` have an update the user hasn't seen.
    private(set) var newUpdateIds: Set<String> = []
    /// How incidents set overall status once some are ignored.
    var rollup: IncidentRollup = .componentsAndIncidents
    /// Statuses the page reports outside its component list: for a component it
    /// doesn't name, or for the page as a whole. They count toward overall
    /// status but have no row to show.
    var unlistedComponents: [ComponentSnapshot] = []
    /// True when the page covers regions that fail apart (AWS): a new incident
    /// notifies even when overall status doesn't change.
    var alertsOnNewIncidents = false

    /// The incidents whose arrival notifies on its own.
    var countedIncidents: [IncidentSnapshot] {
        alertsOnNewIncidents ? activeIncidents : []
    }

    mutating func markUpdatesSeen(_ incidentIds: Set<String>) {
        newUpdateIds.subtract(incidentIds)
    }

    /// How many of the ignored incidents the user chose to ignore.
    var userIgnoredCount: Int { ignoredIncidents.count - autoIgnoredIds.count }

    var hasActiveIncidents: Bool { !activeIncidents.isEmpty }

    /// The status to show. The last known one is out of date once a check fails.
    var shownStatus: ComponentStatus { error == nil ? overallStatus : .unknown }

    var shownStatusLabel: String { error == nil ? overallStatus.label : "Unavailable" }

    /// False until the page is read, and once two checks in a row fail: the
    /// first failure keeps the last reading.
    var hasReading: Bool { error == nil || overallStatus != .unknown }

    /// The last check's error, when no earlier components or active incidents
    /// remain to show.
    var unreadableError: PollError? {
        components.isEmpty && activeIncidents.isEmpty ? error : nil
    }

    /// The snapshot to show for a parsed page, whose `activeIncidents` is every
    /// open incident and, from a feed, the ended ones: those are dropped, the
    /// ignored ones move to `ignoredIncidents`, and overall status comes from
    /// what is left. A page's own rollup can't be used, because it counts the
    /// ignored incidents too. A quiet incident is ignored unless `countedQuiet`
    /// has it.
    func applying(_ ignores: [IncidentIgnore], countedQuiet: [CountedQuietIncident] = []) -> ProviderSnapshot {
        var result = self
        var active: [IncidentSnapshot] = []
        var inEffect: [IncidentIgnore] = []
        let holding = self.holding(ignores)
        for incident in activeIncidents where !incident.hasEnded {
            if let ignore = holding.first(where: { $0.matches(incident) }) {
                result.ignoredIncidents.append(incident)
                if ignore.hasUnseenUpdate(incident) { result.newUpdateIds.insert(incident.id) }
                inEffect.append(ignore)
            } else if incident.isQuiet, !countedQuiet.contains(where: { $0.matches(incident) }) {
                result.ignoredIncidents.append(incident)
                result.autoIgnoredIds.insert(incident.id)
            } else {
                active.append(incident)
            }
        }
        // The first one opens expanded and names the alert. Ties keep the page's order.
        result.activeIncidents = active.sorted { $0.impact > $1.impact }
        guard !result.ignoredIncidents.isEmpty else { return result }
        let componentMax = (components + unlistedComponents)
            .filter { !isExplained($0, by: result.ignoredIncidents, inEffect, notBy: active) }
            .map(\.status).max() ?? .operational
        let incidentMax = active.map(\.impact).max() ?? .operational
        switch rollup {
        case .componentsAndIncidents: result.overallStatus = min(max(componentMax, incidentMax), overallStatus)
        case .components(let countsNewIncidents):
            let new = active.filter { incident in !inEffect.contains { $0.alreadyKnew(incident.id, incident.impact) } }
            let newMax = countsNewIncidents ? new.map(\.impact).max() ?? .operational : .operational
            result.overallStatus = min(max(componentMax, newMax), overallStatus)
        case .incidents: result.overallStatus = min(incidentMax, overallStatus)
        }
        return result
    }

    /// True when only ignored incidents account for the component's status:
    /// one of them lists it, or it was already this bad when the user ignored
    /// an incident that lists none. It keeps counting while an active incident
    /// lists it, or may be the cause and doesn't count itself.
    private func isExplained(_ component: ComponentSnapshot, by ignored: [IncidentSnapshot], _ inEffect: [IncidentIgnore], notBy active: [IncidentSnapshot]) -> Bool {
        if active.contains(where: { $0.componentIds.contains(component.id) }) { return false }
        if ignored.contains(where: { $0.componentIds.contains(component.id) }) { return true }
        if rollup == .components(countsNewIncidents: false), active.contains(where: { $0.couldExplain(component) }) { return false }
        return inEffect.contains { $0.accountsFor(component) }
    }

    /// The ignores that still hold: their incident is open and no worse than it
    /// was. Where an incident that isn't ignored lists the same component, the
    /// component's status says nothing about the ignored one.
    fileprivate func holding(_ ignores: [IncidentIgnore]) -> [IncidentIgnore] {
        let others = activeIncidents.filter { incident in !incident.hasEnded && !ignores.contains { $0.matches(incident) } }
        let shared = Set(others.flatMap(\.componentIds))
        return ignores.filter { ignore in
            guard let incident = activeIncidents.first(where: ignore.matches) else { return false }
            return !ignore.isExceeded(by: incident, listing: (components + unlistedComponents).filter { incident.componentIds.contains($0.id) && !shared.contains($0.id) })
        }
    }

    /// The ignores once the user adds one for `incident`. What the page shows
    /// for any of them by now is accepted for all of them.
    func ignoring(_ incident: IncidentSnapshot, with ignores: [IncidentIgnore]) -> [IncidentIgnore] {
        var result = holding(ignores.filter { $0.id != incident.id }) + [IncidentIgnore(incident, in: self)]
        let ids = result.reduce(into: Set()) { $0.formUnion($1.accountedFor(in: self)) }
        for index in result.indices {
            result[index].accept(ids, in: self)
            result[index].refresh(incident)
        }
        return result
    }

    /// The ignores to keep after a poll.
    func keeping(_ ignores: [IncidentIgnore]) -> [IncidentIgnore] {
        holding(ignores).compactMap { $0.updated(for: self) }
    }
}

/// One incident the user chose to ignore, and what else was wrong at the time.
/// A problem that is new or worse still shows, and so does this incident once
/// it gets worse.
struct IncidentIgnore: Codable, Equatable {
    let id: String
    let impact: ComponentStatus
    /// How bad each component that ignored incidents account for was when the
    /// user last pressed Ignore. Checked for the ones this incident lists, then
    /// or later.
    private(set) var accepted: [String: ComponentStatus]
    /// The components the incident has listed since it was ignored. Some pages
    /// stop listing one once it recovers.
    private var listed: Set<String>
    /// When the incident's latest update was posted.
    private(set) var postedAt: Date?
    /// Other trouble the page already had, by component or incident id:
    /// - when this incident lists no components (common on incident.io pages),
    ///   the ones in trouble that no other incident listed
    /// - the page's own status, when nothing it lists explains it
    /// - on a page whose incidents don't count, the other open ones
    private(set) var known: [String: ComponentStatus]
    /// The latest update the user has seen. Nil in an ignore saved before this
    /// was recorded, until the next poll.
    private var seen: IncidentUpdateMark?

    init(_ incident: IncidentSnapshot, in page: ProviderSnapshot) {
        id = incident.id
        impact = incident.impact
        accepted = [:]
        listed = Set(incident.componentIds)
        postedAt = incident.updatedAt
        seen = IncidentUpdateMark(incident)
        let claimed = Set(page.activeIncidents.flatMap(\.componentIds))
        var trouble = (page.components + page.unlistedComponents)
            .filter { $0.isPage ? incident.isSameKind(as: $0) : incident.couldExplain($0) && !claimed.contains($0.id) }
            .map { ($0.id, $0.status) }
        if page.rollup == .components(countsNewIncidents: true) {
            trouble += page.activeIncidents.filter { $0.id != incident.id && $0.listsComponents }.map { ($0.id, $0.impact) }
        }
        known = Dictionary(trouble.filter { $0.1 != .operational }, uniquingKeysWith: max)
        accept(accountedFor(in: page), in: page)
    }

    fileprivate func accountedFor(in page: ProviderSnapshot) -> Set<String> {
        Set(known.keys).union(page.activeIncidents.first(where: matches)?.componentIds ?? [])
    }

    fileprivate mutating func accept(_ ids: Set<String>, in page: ProviderSnapshot) {
        for component in page.components + page.unlistedComponents
        where ids.contains(component.id) && !component.status.isCovered(by: acceptedLevel(of: component)) {
            accepted[component.id] = component.status
        }
    }

    private func acceptedLevel(of component: ComponentSnapshot) -> ComponentStatus {
        accepted[component.id] ?? .operational
    }

    /// Lowers a known incident to the level it has now that it is ignored too.
    fileprivate mutating func refresh(_ incident: IncidentSnapshot) {
        if alreadyKnew(incident.id, incident.impact) { known[incident.id] = incident.impact }
    }

    func matches(_ incident: IncidentSnapshot) -> Bool {
        incident.id == id && (!incident.idIsReused || incident.hasPost(at: postedAt))
    }

    func hasUnseenUpdate(_ incident: IncidentSnapshot) -> Bool {
        seen.map { $0 != IncidentUpdateMark(incident) } ?? false
    }

    mutating func markSeen(_ incident: IncidentSnapshot) {
        seen = IncidentUpdateMark(incident)
    }

    /// True once the incident is worse than when it was ignored. Its impact and
    /// its components are compared apart, because pages set them apart: a
    /// critical incident can list components that are only degraded.
    func isExceeded(by incident: IncidentSnapshot, listing components: [ComponentSnapshot]) -> Bool {
        if incident.impactIsItsOwn, !incident.impact.isCovered(by: impact) { return true }
        return components.contains { component in
            !component.status.isCovered(by: acceptedLevel(of: component))
                && !(component.status == .underMaintenance && impact == .underMaintenance)
        }
    }

    func alreadyKnew(_ id: String, _ status: ComponentStatus) -> Bool {
        known[id].map { status.isCovered(by: $0) } ?? false
    }

    /// A page's own status can trail its incidents, so it is also accounted for
    /// when it is no worse than this one.
    func accountsFor(_ component: ComponentSnapshot) -> Bool {
        alreadyKnew(component.id, component.status) || (component.isPage && component.status.isCovered(by: impact))
    }

    /// The ignore to keep after a poll, or nil when its incident is gone. What
    /// has recovered is no longer known, so it counts if it breaks again,
    /// unless this incident has listed it.
    func updated(for page: ProviderSnapshot) -> IncidentIgnore? {
        guard let incident = page.activeIncidents.first(where: matches) else { return nil }
        let components = page.components + page.unlistedComponents
        var inTrouble = Set(components.filter { $0.status != .operational }.map(\.id))
        inTrouble.formUnion(page.activeIncidents.map(\.id))
        var result = self
        result.postedAt = incident.updatedAt
        if seen == nil { result.markSeen(incident) }
        result.known = known.filter { inTrouble.contains($0.key) }
        result.listed.formUnion(incident.componentIds)
        result.accepted = accepted.filter { inTrouble.contains($0.key) || result.listed.contains($0.key) }
        return result
    }
}

/// Identifies an incident's latest update. It has the text as well as the time,
/// because some feeds rewrite an item without changing its date.
private struct IncidentUpdateMark: Codable, Equatable {
    let postedAt: Date?
    let text: String?

    init(_ incident: IncidentSnapshot) {
        postedAt = incident.latestUpdateDate
        text = incident.updates.first?.body ?? incident.latestUpdate
    }
}

/// How a page's incidents add up to its status.
enum IncidentRollup: Equatable {
    /// The worst component or incident counts.
    case componentsAndIncidents
    /// Only components count. Incidents are listed, but a page can keep one open
    /// after everything it affected has recovered. `countsNewIncidents` when the
    /// page doesn't say that outright: an incident posted while another is
    /// ignored then counts, in case it is why the page is in trouble.
    case components(countsNewIncidents: Bool)
    /// Only incidents count. Component statuses are worked out from them.
    case incidents
}

struct ComponentSnapshot: Identifiable {
    let id: String
    let name: String
    let status: ComponentStatus

    /// The page's own status, for an unlisted component.
    static func page(_ status: ComponentStatus) -> ComponentSnapshot {
        ComponentSnapshot(id: "page", name: "page", status: status)
    }

    var isPage: Bool { id == "page" }
}

/// A quiet incident the user chose to count.
struct CountedQuietIncident: Codable, Equatable {
    let id: String
    /// When its latest update was posted, because a later incident can have the
    /// same id.
    private let postedAt: Date?

    init(_ incident: IncidentSnapshot) {
        id = incident.id
        postedAt = incident.updatedAt
    }

    func matches(_ incident: IncidentSnapshot) -> Bool {
        incident.id == id && (!incident.idIsReused || incident.hasPost(at: postedAt))
    }
}

struct IncidentSnapshot: Identifiable {
    let id: String
    let name: String
    let impact: ComponentStatus
    let status: String
    let latestUpdate: String?
    let updatedAt: Date?
    let updates: [IncidentUpdateSnapshot]
    /// Components the page lists as affected now.
    let componentIds: [String]
    /// False when the page doesn't say which components the incident affects.
    let listsComponents: Bool
    /// True for an RSS item whose incident is over (`rssIncidents` decides).
    /// Feeds keep those, while status pages list only open incidents.
    let hasEnded: Bool
    /// True for an open incident with no update for so long that it is ignored
    /// until it gets one, or until the user chooses to count it.
    let isQuiet: Bool
    /// True when a later incident can have the same id (AWS names only the
    /// service and region).
    let idIsReused: Bool
    /// False when the page doesn't rate the incident, so `impact` is the page's
    /// own status, which moves with everything else on it, or a guess from the
    /// incident's text.
    let impactIsItsOwn: Bool
    /// The incident's own page. Nil where the status page is not known to have one.
    let url: URL?

    init(id: String, name: String, impact: ComponentStatus, status: String, latestUpdate: String?, updatedAt: Date?, updates: [IncidentUpdateSnapshot] = [], componentIds: [String] = [], listsComponents: Bool? = nil, hasEnded: Bool = false, isQuiet: Bool = false, idIsReused: Bool = false, impactIsItsOwn: Bool = true, url: URL? = nil) {
        self.id = id
        self.name = name
        self.impact = impact
        self.status = status.readableStatus
        self.latestUpdate = latestUpdate
        self.updatedAt = updatedAt
        self.updates = updates
        self.componentIds = componentIds
        self.listsComponents = listsComponents ?? !componentIds.isEmpty
        self.hasEnded = hasEnded
        self.isQuiet = isQuiet
        self.idIsReused = idIsReused
        self.impactIsItsOwn = impactIsItsOwn
        self.url = url
    }

    /// True when this is `earlier` seen again. An id can be reused, so a later
    /// incident under it doesn't have the earlier one's last post.
    func continues(_ earlier: IncidentSnapshot) -> Bool {
        id == earlier.id && (!idIsReused || hasPost(at: earlier.updatedAt))
    }

    /// When the latest update was posted, or when the page last changed the
    /// incident if it lists no updates.
    var latestUpdateDate: Date? { updates.first?.createdAt ?? updatedAt }

    func hasPost(at date: Date?) -> Bool {
        updatedAt == date || updates.contains { $0.createdAt == date }
    }

    /// True for a component in trouble that this incident doesn't list because
    /// it lists none.
    func couldExplain(_ component: ComponentSnapshot) -> Bool {
        !listsComponents && component.status != .operational && isSameKind(as: component)
    }

    /// Maintenance explains only maintenance.
    func isSameKind(as component: ComponentSnapshot) -> Bool {
        (component.status == .underMaintenance) == (impact == .underMaintenance)
    }
}

struct IncidentUpdateSnapshot: Identifiable {
    let id: String
    let status: String
    let body: String
    let createdAt: Date?

    init(id: String, status: String, body: String, createdAt: Date?) {
        self.id = id
        self.status = status.readableStatus
        self.body = body
        self.createdAt = createdAt
    }
}

private extension String {
    /// Pages send statuses such as "in_progress".
    var readableStatus: String { replacingOccurrences(of: "_", with: " ") }
}

extension NSColor {
    /// `light` (an sRGB hex value) in light mode, `dark` in dark mode.
    static func adaptive(light hex: Int, dark: NSColor) -> NSColor {
        let light = NSColor(srgbRed: CGFloat((hex >> 16) & 0xFF) / 255,
                            green: CGFloat((hex >> 8) & 0xFF) / 255,
                            blue: CGFloat(hex & 0xFF) / 255, alpha: 1)
        return NSColor(name: nil) { appearance in
            appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? dark : light
        }
    }

    /// `light` in light mode, `dark` in dark mode.
    static func adaptive(light: NSColor, dark: NSColor) -> NSColor {
        NSColor(name: nil) { appearance in
            appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? dark : light
        }
    }

    /// Quiet text. The system secondary label is near 4:1 on a light window,
    /// under the 4.5:1 text minimum. With Increase Contrast on, the
    /// system color is the stronger one.
    static let secondaryText = NSColor(name: nil) { appearance in
        switch appearance.bestMatch(from: [.aqua, .darkAqua, .accessibilityHighContrastAqua, .accessibilityHighContrastDarkAqua]) {
        case .accessibilityHighContrastAqua, .accessibilityHighContrastDarkAqua: return .secondaryLabelColor
        case .darkAqua: return NSColor(srgbRed: 0.65, green: 0.65, blue: 0.67, alpha: 1)
        default: return NSColor(srgbRed: 0.36, green: 0.37, blue: 0.39, alpha: 1)
        }
    }

    /// Link text. The system link blue renders near 4:1 on the white panel,
    /// under the 4.5:1 text minimum, so light mode uses blue-700.
    static let accessibleLink = adaptive(light: 0x1D4ED8, dark: .linkColor)
}

// MARK: - Date parsing

/// ISO8601 timestamps as status pages publish them, with or without
/// fractional seconds.
enum StatusDate {
    private static let iso8601: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()

    private static let iso8601NoFraction: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        return f
    }()

    private static let http: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
        return f
    }()

    /// An HTTP header date: "Tue, 22 Dec 2026 18:55:10 GMT".
    static func parseHTTP(_ string: String) -> Date? { http.date(from: string) }

    static func parse(_ string: String) -> Date? {
        if let date = iso8601.date(from: string) ?? iso8601NoFraction.date(from: string) {
            return date
        }
        // ISO8601DateFormatter only accepts exactly three fractional digits.
        // Datadog timestamps carry anywhere from two to six ("...:19.244657Z"),
        // so pad or truncate to three and try once more.
        guard let normalized = normalizingFractionalSeconds(string) else { return nil }
        return iso8601.date(from: normalized)
    }

    /// Rewrites the fractional-seconds field of an ISO8601 string to exactly
    /// three digits. Returns nil when the string carries no fractional part.
    private static func normalizingFractionalSeconds(_ string: String) -> String? {
        guard let dot = string.firstIndex(of: ".") else { return nil }
        let afterDot = string.index(after: dot)
        guard let endOffset = string[afterDot...].firstIndex(where: { !$0.isNumber }) else { return nil }
        let digits = string[afterDot..<endOffset]
        guard !digits.isEmpty else { return nil }
        let padded = digits.count >= 3
            ? String(digits.prefix(3))
            : String(digits) + String(repeating: "0", count: 3 - digits.count)
        return String(string[..<afterDot]) + padded + String(string[endOffset...])
    }
}
