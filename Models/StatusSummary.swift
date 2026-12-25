import Foundation

/// The state of every watched service in one line, for the panel's footer and
/// the menu bar icon's tooltip. A muted service with a problem is named, but it
/// doesn't set the dot's color, just as it doesn't change the menu bar icon.
/// The exception is when no page can be read: then muted services count too.
struct StatusSummary: Equatable {
    enum Mark: Equatable {
        case offline
        /// Only muted services have something to report.
        case muted
        case dot(ComponentStatus)
    }

    let mark: Mark
    let text: String
    /// `text` without the notes in brackets, for when the line doesn't fit.
    let shortText: String

    /// Nil when no service has been checked yet. `worst` is the menu bar icon's status.
    init?(snapshots: [ProviderSnapshot], mutedIds: Set<UUID>, worst: ComponentStatus) {
        guard !snapshots.isEmpty else { return nil }
        if snapshots.allSatisfy({ $0.error?.isOffline == true }) {
            self.init(.offline, [Phrase("Offline")])
            return
        }
        let noneReadable = snapshots.allSatisfy { $0.error != nil }
        var active = Tally(), muted = Tally()
        for snapshot in snapshots {
            if !noneReadable && mutedIds.contains(snapshot.id) { muted.add(snapshot) } else { active.add(snapshot) }
        }

        // Maintenance is planned work, so it is left out beside a real issue.
        var phrases: [Phrase] = []
        if active.issues == 0 && active.maintenance > 0 {
            phrases.append(Phrase("\(active.maintenance + muted.maintenance) in maintenance", notes: [(muted.maintenance, "muted")]))
        }
        let mutedProblems = muted.issues + muted.unreachable
        let problems = active.issues + active.unreachable + mutedProblems
        let noun = problems == 1 ? "issue" : "issues"
        if problems > 0 {
            switch problems {
            case mutedProblems: phrases.append(Phrase("\(problems) muted \(noun)"))
            case active.unreachable: phrases.append(Phrase("\(problems) unreachable"))
            default: phrases.append(Phrase("\(problems) \(noun)", notes: [(mutedProblems, "muted"), (active.unreachable, "unreachable")]))
            }
        }
        if phrases.isEmpty && muted.maintenance > 0 {
            phrases.append(Phrase("\(muted.maintenance) muted in maintenance"))
        }

        if phrases.isEmpty {
            self.init(.dot(worst), [Phrase("All operational")])
        } else if active == Tally() {
            self.init(.muted, phrases)
        } else {
            self.init(.dot(active.unreachable > 0 ? max(worst, .unknown) : worst), phrases)
        }
    }

    private init(_ mark: Mark, _ phrases: [Phrase]) {
        self.mark = mark
        text = phrases.map(\.full).joined(separator: ", ")
        shortText = phrases.map(\.base).joined(separator: ", ")
    }

    private struct Phrase {
        let base: String
        let full: String

        init(_ base: String, notes: [(count: Int, label: String)] = []) {
            let used = notes.filter { $0.count > 0 }.map { "\($0.count) \($0.label)" }
            self.base = base
            full = used.isEmpty ? base : "\(base) (\(used.joined(separator: ", ")))"
        }
    }

    private struct Tally: Equatable {
        var issues = 0
        var unreachable = 0
        var maintenance = 0

        mutating func add(_ snapshot: ProviderSnapshot) {
            if snapshot.error != nil {
                unreachable += 1
                return
            }
            switch snapshot.overallStatus {
            case .operational: break
            case .underMaintenance: maintenance += 1
            case .unknown, .degradedPerformance, .partialOutage, .majorOutage: issues += 1
            }
        }
    }
}
