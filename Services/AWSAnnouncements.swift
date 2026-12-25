import Foundation

/// Keeps to one alert per AWS event. An event that isn't in one region shows in
/// every area the user watches, and each area is polled on its own.
struct AWSAnnouncements {
    /// An event that started, changed level or ended.
    struct Change {
        let status: ComponentStatus
        let incident: IncidentSnapshot
        /// True when it started or got worse.
        let isWorse: Bool

        var id: String { incident.id }
        /// True for an event that every area lists.
        var isEverywhere: Bool { !AWSServiceKey(id).isInOneArea }
    }

    struct Area {
        let provider: Provider
        /// True when it has a problem that the other areas don't have.
        let hasRegionalIncident: Bool
    }

    /// The last alert about an event.
    private struct Announcement {
        let change: Change
        /// The areas that got to this change. When one gets to it again, the
        /// event has changed and come back since.
        var heardIn: Set<UUID>
    }

    private var last: [String: Announcement] = [:]
    /// The area whose alert named the event, so the next one replaces it.
    private var senderIds: [String: UUID] = [:]

    /// What changed in one area. `page` has the events that ended.
    static func changes(from earlier: [IncidentSnapshot], to now: [IncidentSnapshot], in page: ProviderSnapshot) -> [Change] {
        let open = now.compactMap { incident -> Change? in
            let old = earlier.first(where: incident.continues)?.impact
            return old == incident.impact ? nil : Change(status: incident.impact, incident: incident, isWorse: old.map { $0 < incident.impact } ?? true)
        }
        let ended = earlier.filter { old in !now.contains { $0.id == old.id } }
        return open
            + ended.map { old in Change(status: .operational, incident: page.activeIncidents.first { $0.continues(old) } ?? old, isWorse: false) }
    }

    /// What an alert about `changes` is for, the worst first.
    static func news(in changes: [Change]) -> [IncidentSnapshot] {
        let news = changes.filter(\.isWorse)
        let worst = news.map(\.status).max()
        return (news.filter { $0.status == worst } + news.filter { $0.status != worst }).map(\.incident)
    }

    /// Returns the ids of the changes that another area's alert already named.
    /// Call it for every poll, with or without an alert: an old announcement
    /// must not silence a new change.
    mutating func hear(_ changes: [Change], in areaId: UUID) -> Set<String> {
        var told: Set<String> = []
        for change in changes {
            guard let known = last[change.id] else { continue }
            let isSame = known.change.status == change.status
                && (change.incident.continues(known.change.incident) || known.change.incident.continues(change.incident))
            if isSame, last[change.id]?.heardIn.insert(areaId).inserted == true {
                told.insert(change.id)
            } else {
                last[change.id] = nil
            }
        }
        return told
    }

    /// Who the alert about `changes` comes from. Nil when another area's alert
    /// already named them all. `namedId` is the event that this one names, and
    /// `areas` are the ones that alert.
    mutating func sender(for changes: [Change], told: Set<String>, naming namedId: String?, in area: Provider, isBetter: Bool, among areas: [Area]) -> (id: UUID, name: String)? {
        let hasOwnIncident = areas.contains { $0.provider.id == area.id && $0.hasRegionalIncident }
        // An area with its own problem only gets partly better, unlike the rest.
        guard changes.isEmpty || isBetter && hasOwnIncident || !changes.allSatisfy({ told.contains($0.id) }) else { return nil }
        let isSameEverywhere = changes.allSatisfy(\.isEverywhere)
        // "AWS" says how all of it is, so no area may have a problem of its own.
        let speaksForAll = areas.count > 1 && !changes.isEmpty && isSameEverywhere && !areas.contains(where: \.hasRegionalIncident)
        let earlierSender = changes.compactMap { senderIds[$0.id] }.first { id in areas.contains { $0.provider.id == id } }
        let sender = speaksForAll ? (id: earlierSender ?? area.id, name: "AWS") : (id: area.id, name: area.name)
        // Beside a regional event, "+1 more" doesn't tell the other areas what
        // happened, and neither does a status that got only partly better.
        for change in changes where change.isEverywhere && !told.contains(change.id)
            && (hasOwnIncident ? change.id == namedId && change.isWorse : change.id == namedId || isSameEverywhere) {
            last[change.id] = Announcement(change: change, heardIn: [area.id])
            senderIds[change.id] = sender.id
        }
        return sender
    }
}
