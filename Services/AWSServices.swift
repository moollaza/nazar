import Foundation
import os

private let logger = Logger(subsystem: Bundle.main.bundleIdentifier ?? "StatusMonitor", category: "aws")

/// One AWS service in one region, or a service that isn't in one region.
struct AWSService: Identifiable, Equatable {
    /// AWS's key: `ec2-us-east-1`, `cloudfront`.
    let id: String
    let region: AWSRegion?
    /// "Elastic Compute Cloud (EC2)".
    let title: String
    /// "EC2", or the title when AWS has no shorter name.
    let shortName: String
    /// Everything a search can match, in lower case.
    let searchText: String

    /// Short names that AWS's file leaves out, by key.
    private static let missingShortNames = ["eks": "EKS", "elasticfilesystem": "EFS", "ses": "SES", "kms": "KMS"]

    init(key: String, name: String, shortName: String?, regionCode: String?) {
        func bare(_ text: String) -> String {
            text.replacingOccurrences(of: "^(Amazon|AWS) ", with: "", options: .regularExpression)
                .trimmingCharacters(in: .whitespaces)
        }
        id = key
        region = regionCode.map(AWSRegion.init(code:))
        let name = bare(name)
        let short = bare(shortName ?? Self.missingShortNames[AWSServiceKey(key).service] ?? "")
        let isAcronym = !short.isEmpty && short == short.uppercased() && !name.contains(short)
        title = isAcronym ? "\(name) (\(short))" : name
        self.shortName = isAcronym ? short : name
        searchText = "\(name) \(short) \(key)".lowercased()
    }

    /// The file behind the service list on health.aws.amazon.com.
    static func decodeList(_ data: Data) throws -> [AWSService] {
        struct Row: Decodable {
            let service: String
            let name: String
            let shortName: String?
            let regionCode: String?

            enum CodingKeys: String, CodingKey {
                case service
                case name = "service_name"
                case shortName = "short_name"
                case regionCode = "region_id"
            }
        }
        return try JSONDecoder().decode([Row].self, from: AWSStatus.json(from: data))
            .map { AWSService(key: $0.service, name: $0.name, shortName: $0.shortName, regionCode: $0.regionCode) }
            .sorted { ($0.title.lowercased(), $0.region?.name ?? "") < ($1.title.lowercased(), $1.region?.name ?? "") }
    }
}

/// An event on health.aws.amazon.com, with the services it affects.
struct AWSCurrentEvent: Decodable {
    /// The event's key, which its posts in the feed have too.
    let key: String
    /// The status of each affected service, by service key. Nil when AWS says
    /// that several are affected and doesn't list them.
    let services: [String: ComponentStatus]?

    enum CodingKeys: String, CodingKey {
        case key = "service"
        case level = "status"
        case services = "impacted_services"
    }

    private struct Impact: Decodable {
        let current: String
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        key = try container.decode(String.self, forKey: .key)
        if let impacts = try container.decodeIfPresent([String: Impact].self, forKey: .services) {
            services = impacts.mapValues { AWSStatus.status(ofLevel: $0.current) }
        } else {
            // An event about one service has no list: its key is the service.
            let level = try container.decode(String.self, forKey: .level)
            services = AWSServiceKey(key).service == "multipleservices" ? nil : [key: AWSStatus.status(ofLevel: level)]
        }
    }

    static func decodeList(_ data: Data) throws -> [AWSCurrentEvent] {
        try JSONDecoder().decode([AWSCurrentEvent].self, from: AWSStatus.json(from: data))
    }
}

/// Which services AWS has and which ones its open events affect. Shared by
/// every AWS entry. The feed decides what is open and what notifies: these
/// files only fill the list in the detail view and name services in titles, so
/// a failure here never changes a status.
@Observable
@MainActor
final class AWSServiceStore {
    enum ServiceList: Equatable {
        case loading
        case loaded([AWSService])
        case failed
    }

    static let listInterval: TimeInterval = 86_400
    static let retryInterval: TimeInterval = 300
    static let eventsInterval: TimeInterval = 30
    nonisolated static let maxResponseBytes = 10_000_000

    private(set) var list: ServiceList = .loading
    /// The services each open event affects, by event key.
    private(set) var affected: [String: [String: ComponentStatus]] = [:]
    /// Short service names by key, for titles.
    @ObservationIgnored private(set) var shortNames: [String: String] = [:]

    @ObservationIgnored private var listETag: String?
    @ObservationIgnored private var listDue = Date.distantPast
    @ObservationIgnored private var eventsReadAt = Date.distantPast
    @ObservationIgnored private var listTask: Task<Bool, Never>?
    @ObservationIgnored private var eventsTask: Task<Void, Never>?

    /// Loads the service list when it is due. The task's value is true when
    /// that brought in the first list, so titles can be written again.
    func refreshList(session: URLSession, now: Date) -> Task<Bool, Never>? {
        if let listTask { return listTask }
        guard now >= listDue else { return nil }
        listDue = now.addingTimeInterval(Self.retryInterval)
        let task = Task { [weak self, listETag] in
            let result = await Self.fetch(AWSStatus.servicesURL, etag: listETag, session: session)
            let services: [AWSService]?
            if case .body(let data, _) = result { services = await Self.decodeList(data) } else { services = nil }
            guard let self else { return false }
            self.listTask = nil
            if case .unchanged = result {
                self.listDue = now.addingTimeInterval(Self.listInterval)
                return false
            }
            guard case .body(_, let etag) = result, let services, !services.isEmpty else {
                if case .loading = self.list { self.list = .failed }
                return false
            }
            let isFirst = self.shortNames.isEmpty
            self.list = .loaded(services)
            self.shortNames = Dictionary(services.map { ($0.id, $0.shortName) }, uniquingKeysWith: { first, _ in first })
            self.listETag = etag
            self.listDue = now.addingTimeInterval(Self.listInterval)
            return isFirst
        }
        listTask = task
        return task
    }

    /// Reads which services the open events affect. `keys` are the events the
    /// feed says are open: with none there is nothing to read, and one that
    /// isn't known yet is worth reading again at once.
    func refreshEvents(for keys: Set<String>, session: URLSession, now: Date) {
        guard eventsTask == nil, !keys.isEmpty,
              now.timeIntervalSince(eventsReadAt) >= Self.eventsInterval || !keys.isSubset(of: affected.keys) else { return }
        eventsTask = Task { [weak self] in
            let result = await Self.fetch(AWSStatus.currentEventsURL, etag: nil, session: session)
            let events: [String: [String: ComponentStatus]]?
            if case .body(let data, _) = result { events = await Self.decodeEvents(data) } else { events = nil }
            guard let self else { return }
            self.eventsTask = nil
            guard let events else { return }
            self.affected = events
            self.eventsReadAt = now
        }
    }

    private enum FetchResult {
        case body(Data, etag: String?)
        case unchanged
        case failed
    }

    /// Off the main actor: the list has about 6,000 rows.
    private nonisolated static func decodeList(_ data: Data) async -> [AWSService]? {
        do {
            return try AWSService.decodeList(data)
        } catch {
            logger.error("AWS service list has a new shape: \(String(describing: error))")
            return nil
        }
    }

    private nonisolated static func decodeEvents(_ data: Data) async -> [String: [String: ComponentStatus]]? {
        do {
            let events = try AWSCurrentEvent.decodeList(data)
            return Dictionary(events.compactMap { event in event.services.map { (event.key, $0) } }, uniquingKeysWith: { $0.merging($1, uniquingKeysWith: max) })
        } catch {
            logger.error("AWS current events have a new shape: \(String(describing: error))")
            return nil
        }
    }

    private nonisolated static func fetch(_ url: URL, etag: String?, session: URLSession) async -> FetchResult {
        var request = URLRequest(url: url)
        if let etag { request.setValue(etag, forHTTPHeaderField: "If-None-Match") }
        do {
            let (data, response) = try await session.data(for: request)
            let http = response as? HTTPURLResponse
            if http?.statusCode == 304 { return .unchanged }
            guard let http, (200...299).contains(http.statusCode), data.count <= maxResponseBytes else {
                logger.warning("AWS fetch of \(url.lastPathComponent) failed: HTTP \(http?.statusCode ?? -1), \(data.count) bytes")
                return .failed
            }
            return .body(data, etag: http.value(forHTTPHeaderField: "ETag"))
        } catch {
            logger.warning("AWS fetch of \(url.lastPathComponent) failed: \(error.localizedDescription)")
            return .failed
        }
    }
}

/// What the detail view of an AWS entry lists: its services by region, each
/// with the status its open events give it.
struct AWSServiceBoard {
    struct Row: Identifiable {
        let service: AWSService
        /// What AWS says now, ignored or not. Unknown while its region has an
        /// open event and the services it affects aren't known.
        let status: ComponentStatus
        /// True when only ignored events affect it.
        let isIgnored: Bool

        var id: String { service.id }
        var isAffected: Bool { status != .operational && status != .unknown && !isIgnored }
        /// Affected services first and the worst on top, then unknown ones,
        /// ignored ones, and the rest.
        fileprivate var order: Int {
            if isAffected { return -status.severity }
            return status == .unknown ? 1 : isIgnored ? 2 : 3
        }
    }

    struct Region: Identifiable {
        /// Nil for the services that aren't in one region.
        let region: AWSRegion?
        let name: String
        /// In `Row.order`, then by name.
        let rows: [Row]
        /// The worst of its open events and services, without ignored ones.
        let status: ComponentStatus
        /// True when only ignored events affect it.
        let isIgnored: Bool

        var id: String { region?.code ?? "global" }
        var hasIssue: Bool { status != .operational }
        var affectedCount: Int { rows.filter(\.isAffected).count }
        var ignoredCount: Int { rows.filter(\.isIgnored).count }

        /// "Degraded · 7 of 238".
        var label: String {
            let count = isIgnored ? ignoredCount : affectedCount
            let text = isIgnored ? "Ignored" : status.label
            return count == 0 ? text : "\(text) · \(count) of \(rows.count)"
        }

        func matches(_ word: String) -> Bool {
            region?.matches(word) ?? name.lowercased().hasPrefix(word.lowercased())
        }
    }

    /// Regions with an issue first, worst first, and ignored ones last.
    let regions: [Region]
    let list: AWSServiceStore.ServiceList
    let ignoredIncidentCount: Int
    let hasOpenIncident: Bool

    var hasIssue: Bool { regions.contains(where: \.hasIssue) }

    /// Regions whose affected services show without a click: the only one with
    /// an issue, or all of them when the list stays short.
    var regionsThatOpen: Set<String> {
        let affected = regions.filter(\.hasIssue)
        guard affected.count == 1 || affected.reduce(0, { $0 + $1.affectedCount }) <= 10 else { return [] }
        return Set(affected.map(\.id))
    }

    init(scope: AWSScope, snapshot: ProviderSnapshot, list: AWSServiceStore.ServiceList, affected: [String: [String: ComponentStatus]]) {
        self.list = list
        ignoredIncidentCount = snapshot.ignoredIncidents.count
        hasOpenIncident = !snapshot.activeIncidents.isEmpty
        guard case .loaded(let services) = list else {
            regions = []
            return
        }
        func statuses(of incidents: [IncidentSnapshot]) -> [String: ComponentStatus] {
            incidents.reduce(into: [:]) { $0.merge(affected[AWSServiceKey($1.id).id] ?? [:], uniquingKeysWith: max) }
        }
        let counted = statuses(of: snapshot.activeIncidents), ignored = statuses(of: snapshot.ignoredIncidents)
        let openIn = Dictionary(grouping: snapshot.activeIncidents) { AWSServiceKey($0.id).region }
        let ignoredIn = Dictionary(grouping: snapshot.ignoredIncidents) { AWSServiceKey($0.id).region }

        regions = Dictionary(grouping: services.filter { scope.includes($0.region) }, by: \.region).map { region, services in
            let isListed = ((openIn[region] ?? []) + (ignoredIn[region] ?? [])).allSatisfy { affected[AWSServiceKey($0.id).id] != nil }
            let rows = services.map { service in
                if let now = counted[service.id], now != .operational { return Row(service: service, status: now, isIgnored: false) }
                if let hidden = ignored[service.id], hidden != .operational { return Row(service: service, status: hidden, isIgnored: true) }
                return Row(service: service, status: isListed ? .operational : .unknown, isIgnored: false)
            }
            let status = max(rows.filter(\.isAffected).map(\.status).max() ?? .operational,
                             openIn[region]?.map(\.impact).max() ?? .operational)
            return Region(
                region: region,
                name: region.map(scope.displayName) ?? "Global",
                rows: rows.enumerated().sorted { ($0.element.order, $0.offset) < ($1.element.order, $1.offset) }.map(\.element),
                status: status,
                isIgnored: status == .operational && (ignoredIn[region] != nil || rows.contains(where: \.isIgnored))
            )
        }.sorted { a, b in
            if a.isIgnored != b.isIgnored { return b.isIgnored }
            if a.status != b.status { return a.status > b.status }
            if (a.region == nil) != (b.region == nil) { return a.region == nil }
            return a.name < b.name
        }
    }
}

/// What the user typed, picked and opened in the list of services.
struct AWSServiceSearch {
    struct Results {
        struct Region: Identifiable {
            let region: AWSServiceBoard.Region
            let rows: [AWSServiceBoard.Row]
            let isOpen: Bool

            var id: String { region.id }
        }

        struct Service: Identifiable {
            let row: AWSServiceBoard.Row
            let regionName: String

            var id: String { row.id }
        }

        let regions: [Region]
        /// Matches in regions that the search doesn't name.
        let services: [Service]

        var isEmpty: Bool { regions.isEmpty && services.isEmpty }
    }

    private(set) var text = ""
    /// The filter the user picked. Until then the list follows the status, and
    /// a search looks at every service.
    private(set) var pickedIssuesOnly: Bool?
    /// The filter when the user opened or closed a region, so the list doesn't
    /// change under them.
    private var heldIssuesOnly: Bool?
    private var toggled: [String: Bool] = [:]
    private var toggledInSearch: [String: Bool] = [:]

    func showsIssuesOnly(in board: AWSServiceBoard) -> Bool {
        pickedIssuesOnly ?? (text.isEmpty && (heldIssuesOnly ?? board.hasIssue))
    }

    mutating func search(for text: String) {
        guard text != self.text else { return }
        self.text = text
        toggledInSearch = [:]
    }

    mutating func show(issuesOnly: Bool) {
        pickedIssuesOnly = issuesOnly
        toggled = [:]
        toggledInSearch = [:]
    }

    mutating func setOpen(_ isOpen: Bool, region id: String, in board: AWSServiceBoard) {
        guard text.isEmpty else { toggledInSearch[id] = isOpen; return }
        heldIssuesOnly = showsIssuesOnly(in: board)
        toggled[id] = isOpen
    }

    /// A new event elsewhere can stop a region from opening by itself. One that
    /// the user may be reading stays open while it has an issue.
    mutating func keepOpen(_ ids: Set<String>, in board: AWSServiceBoard) {
        for region in board.regions where region.hasIssue && ids.contains(region.id) && toggled[region.id] == nil {
            toggled[region.id] = true
        }
    }

    func results(in board: AWSServiceBoard) -> Results {
        let issuesOnly = showsIssuesOnly(in: board)
        let words = text.lowercased().split(separator: " ").map(String.init)
        var found: [(region: AWSServiceBoard.Region, rows: [AWSServiceBoard.Row])] = []
        var services: [Results.Service] = []
        for region in board.regions where !issuesOnly || region.hasIssue {
            let rows = issuesOnly ? region.rows.filter(\.isAffected) : region.rows
            let rest = words.filter { !region.matches($0) }
            if rest.isEmpty {
                found.append((region, rows))
            } else {
                services += rows.filter { row in rest.allSatisfy(row.service.searchText.contains) }
                    .map { Results.Service(row: $0, regionName: region.name) }
            }
        }
        let opensItself = words.isEmpty ? (issuesOnly ? board.regionsThatOpen : []) : (found.count == 1 ? [found[0].region.id] : [])
        let chosen = words.isEmpty ? toggled : toggledInSearch
        return Results(
            regions: found.map { .init(region: $0.region, rows: $0.rows, isOpen: chosen[$0.region.id] ?? opensItself.contains($0.region.id)) },
            services: ranked(services, for: words)
        )
    }

    /// Issues first. Among the rest, "s3" puts S3 before the services that
    /// mention it.
    private func ranked(_ services: [Results.Service], for words: [String]) -> [Results.Service] {
        services.map { ($0.row.order, words.contains($0.row.service.shortName.lowercased()) ? 0 : 1, $0) }.sorted { a, b in
            (a.0, a.1, a.2.row.service.title.lowercased(), a.2.regionName) < (b.0, b.1, b.2.row.service.title.lowercased(), b.2.regionName)
        }.map(\.2)
    }
}
