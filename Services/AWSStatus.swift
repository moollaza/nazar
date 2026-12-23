import Foundation

/// AWS's public status data. Its feed has one item per update, for events in
/// regions that fail apart, so each open event counts on its own.
enum AWSStatus {
    static let feedURL = "https://status.aws.amazon.com/rss/all.rss"
    /// The file behind the "Service history" tab of health.aws.amazon.com.
    /// AWS doesn't document it, so `scripts/audit-catalog.py` checks its shape.
    static let historyURL = URL(string: "https://history-events-us-east-1-prod.s3.amazonaws.com/historyevents.json")!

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
        /// "0" resolved, "1" impact, "2" degradation, "3" disruption.
        let status: String
        let timestamp: TimeInterval
    }

    let events: [Event]

    init(from decoder: Decoder) throws {
        let byService = try decoder.singleValueContainer().decode([String: [Event]].self)
        events = Array(Dictionary(byService.values.joined().map { ($0.arn, $0) }, uniquingKeysWith: { first, _ in first }).values)
    }

    /// The file is sent as UTF-16.
    static func decode(_ data: Data) throws -> AWSHistory {
        let isUTF16 = data.starts(with: [0xFE, 0xFF]) || data.starts(with: [0xFF, 0xFE])
        let json = isUTF16 ? String(data: data, encoding: .utf16).map { Data($0.utf8) } : nil
        return try JSONDecoder().decode(AWSHistory.self, from: json ?? data)
    }

    func intervals(now: Date) -> [IncidentInterval] {
        events.flatMap { $0.intervals(now: now) }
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
            let severity: HistorySeverity = stretch.contains { $0.status == "3" } ? .major : .minor
            if isResolved && index == stretches.count - 1 {
                return .ended(start: start, end: last, severity: severity)
            }
            return IncidentInterval(start: start, end: quietFrom > now ? nil : quietFrom, severity: severity)
        }
    }
}
