import SwiftUI

/// What moves in the panel, and when. The dashboard's root view keeps it, and
/// that view lives as long as the app.
@MainActor
@Observable
final class PanelMotion {
    /// How long a change shows in place before its row moves, and how long the pointer has to rest.
    static let pause = 0.35
    static let slide = 0.3
    static let checkDuration = 2.2

    var isPanelOpen = false
    /// The status that sorts each row. It trails the real one, so that a change
    /// shows before the row moves.
    private(set) var ranks: [UUID: ComponentStatus] = [:]
    /// Rows that changed and are about to slide, or are sliding. They pass over the others.
    private(set) var lifted: Set<UUID> = []
    private(set) var isCheckShowing = false
    /// Services whose history bars were drawn in since launch.
    private(set) var drawnStrips: Set<UUID> = []

    /// Rows inside the scroll view's visible part. Not observed, so scrolling doesn't redraw the list.
    @ObservationIgnored var visibleRows: Set<UUID> = []
    @ObservationIgnored private var latest: [UUID: ComponentStatus] = [:]
    @ObservationIgnored private var playedRecovery: Date?
    @ObservationIgnored private var moveTask: Task<Void, Never>?
    @ObservationIgnored private var checkTask: Task<Void, Never>?
    @ObservationIgnored private let pointer: @MainActor () -> Pointer

    init(pointer: @escaping @MainActor () -> Pointer = Pointer.overPanel) {
        self.pointer = pointer
    }

    // As in StatusManager: newer toolchains abort in the test host without this.
    #if compiler(>=6.2)
    nonisolated deinit {}
    #endif

    /// Takes the new statuses. A row that changed in view keeps its place for a
    /// moment, so that the change shows first. While the pointer is over the
    /// panel, a row out of view waits too, because it would push the others from
    /// under a click. All of them move together once the pointer rests. Other
    /// rows, and every row when `waits` is false, take their place at once.
    func follow(_ statuses: [UUID: ComponentStatus], waits: Bool, slides: Bool) {
        latest = statuses
        let canClick = pointer().canClick
        let waiting = waits ? Set(statuses.keys.filter { id in
            guard let rank = ranks[id], rank != statuses[id] else { return false }
            return canClick || visibleRows.contains(id)
        }) : []
        let new = statuses.merging(ranks.filter { waiting.contains($0.key) }) { $1 }
        if new != ranks { ranks = new }

        guard waits else {
            moveTask?.cancel()
            if !lifted.isEmpty { lifted = [] }
            return
        }
        guard !waiting.isEmpty else { return }
        if slides { lifted.formUnion(waiting.intersection(visibleRows)) }
        moveTask?.cancel()
        moveTask = Task {
            do {
                var before: Pointer
                repeat {
                    before = pointer()
                    // In steps, because the first animation after a launch can hold the
                    // main thread while the system starts its renderer. One sleep would
                    // end during that, and the row would move before its change showed.
                    for _ in 0..<7 { try await Task.sleep(for: .seconds(Self.pause / 7)) }
                } while pointer().isBusy(since: before)

                let still = latest.merging(ranks.filter { lifted.contains($0.key) }) { $1 }
                if still != ranks {
                    ranks = still
                    // In the same update as the slide, these rows would slide too.
                    if !lifted.isEmpty { try await Task.sleep(for: .milliseconds(50)) }
                }
                guard !lifted.isEmpty else { return }
                withAnimation(.easeInOut(duration: Self.slide)) { ranks = latest }
                try await Task.sleep(for: .seconds(Self.pause))
                lifted = []
            } catch {}
        }
    }

    /// Draws the footer's check, once for each recovery.
    func playAllClear(for recovery: Date, animated: Bool) {
        guard recovery != playedRecovery else { return }
        playedRecovery = recovery
        guard animated else { return }
        isCheckShowing = true
        checkTask?.cancel()
        checkTask = Task {
            guard (try? await Task.sleep(for: .seconds(Self.checkDuration))) != nil else { return }
            isCheckShowing = false
        }
    }

    func drawStrips(_ ids: Set<UUID>) {
        drawnStrips.formUnion(ids)
    }

    /// The pointer, as far as it can click a row.
    struct Pointer: Equatable {
        /// Nil outside the panel.
        var location: CGPoint?
        var isDown = false

        var canClick: Bool { isDown || location != nil }

        func isBusy(since before: Pointer) -> Bool {
            isDown || (location != nil && location != before.location)
        }

        @MainActor static func overPanel() -> Pointer {
            let location = NSEvent.mouseLocation
            let isOver = NSApp.windows.contains { $0 is FloatingPanel && $0.isVisible && $0.frame.contains(location) }
            return Pointer(location: isOver ? location : nil, isDown: NSEvent.pressedMouseButtons != 0)
        }
    }
}

/// The footer's dot. It turns into a check that draws itself, then back into a dot.
struct FooterMark: View {
    let color: Color
    let showsCheck: Bool

    var body: some View {
        ZStack {
            Circle()
                .fill(color)
                .scaleEffect(showsCheck ? 0.01 : 1)
                .animation(.easeInOut(duration: 0.2).delay(showsCheck ? 0.15 : 0.1), value: showsCheck)
            Checkmark()
                .trim(from: 0, to: showsCheck ? 1 : 0)
                .stroke(color, style: StrokeStyle(lineWidth: 1.75, lineCap: .round, lineJoin: .round))
                .frame(width: 9, height: 7)
                .opacity(showsCheck ? 1 : 0)
                .animation(showsCheck ? .easeOut(duration: 0.35).delay(0.3) : .easeIn(duration: 0.2), value: showsCheck)
        }
        .frame(width: 8, height: 8)
    }

    private struct Checkmark: Shape {
        func path(in rect: CGRect) -> Path {
            Path { path in
                path.move(to: CGPoint(x: rect.minX, y: rect.midY))
                path.addLine(to: CGPoint(x: rect.minX + rect.width * 0.36, y: rect.maxY))
                path.addLine(to: CGPoint(x: rect.maxX, y: rect.minY))
            }
        }
    }
}
