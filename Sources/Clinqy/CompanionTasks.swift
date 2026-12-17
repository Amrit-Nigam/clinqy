import Foundation

/// Read-only projection of the durable task ledger and the live control registry.
/// The caller must hide the complete snapshot (including titles) on lock.
@MainActor
enum CompanionTasks {
    enum Phase: String {
        case queued, running, paused, takenOver, waiting, attention, unverified
        case verified, finished, failed, stopped

        fileprivate var priority: Int {
            switch self {
            case .waiting: return 0
            case .attention: return 1
            case .unverified: return 2
            case .takenOver, .paused: return 3
            case .running: return 4
            default: return 5
            }
        }
    }

    enum Action: String, CaseIterable {
        case pause, resume, takeOver, handBack, stop
        var label: String {
            switch self {
            case .pause: return "Pause"
            case .resume: return "Resume"
            case .takeOver: return "Take over"
            case .handBack: return "Hand back"
            case .stop: return "Stop"
            }
        }
    }

    struct Row: Identifiable, Equatable {
        let id: UUID
        let attemptID: UUID?
        let revision: UInt64
        let updatedAt: Date
        let title: String
        let status: String
        let phase: Phase
        let background: Bool
        let verified: Int
        let total: Int
        let childCount: Int
        let actions: [Action]
    }

    enum Filter: String, CaseIterable {
        case all = "All", active = "Active", review = "Needs review", completed = "Completed"

        func matches(_ row: Row, active: Bool, query: String) -> Bool {
            switch self {
            case .all: break
            case .active: guard active && row.phase != .queued else { return false }
            case .review: guard [.attention, .waiting, .unverified].contains(row.phase) else { return false }
            case .completed: guard !active && [.finished, .verified].contains(row.phase) else { return false }
            }
            let text = query.trimmingCharacters(in: .whitespacesAndNewlines)
            let id = text.hasPrefix("#") ? String(text.dropFirst()) : text
            return text.isEmpty || row.title.localizedStandardContains(text)
                || row.status.localizedStandardContains(text)
                || (!id.isEmpty && row.id.uuidString.localizedCaseInsensitiveContains(id))
        }
    }

    struct Snapshot: Equatable {
        let rows: [Row]
        let activeCount: Int
        let queuedCount: Int
        let attentionCount: Int
        let latest: Row?
        let foreground: Row?
    }

    static func snapshot() -> Snapshot {
        snapshot(store: .shared, supervisor: .shared)
    }

    /// The dashboard counts recent top-level requests, including unfinished ones.
    /// TaskStore retains a window of local history, not lifetime usage.
    struct Activity: Equatable {
        let total: Int
        let active: Int
        let verified: Int
        let current: [Row]
        let recent: [Row]
    }

    @MainActor
    private struct Groups {
        var roots: [TaskStore.Record] = []
        var children: [UUID: [TaskStore.Record]] = [:]
        var latest: TaskStore.Record?
        var history: [TaskStore.Record] = []

        init(store: TaskStore, supervisor: RunSupervisor, includeHistory: Bool) {
            for item in store.records {
                if let parent = item.parentID ?? supervisor.entry(item.id)?.parent {
                    children[parent, default: []].append(item)
                } else if !item.state.terminal {
                    roots.append(item)
                } else {
                    if latest == nil || item.updatedAt > latest!.updatedAt { latest = item }
                    if includeHistory { history.append(item) }
                }
            }
        }
    }

    static func activity(store: TaskStore, supervisor: RunSupervisor, recentLimit: Int = 3) -> Activity {
        let groups = Groups(store: store, supervisor: supervisor, includeHistory: true)
        let live = snapshot(groups, supervisor: supervisor)
        let recent = groups.history.sorted {
            if $0.updatedAt != $1.updatedAt { return $0.updatedAt > $1.updatedAt }
            return $0.id.uuidString < $1.id.uuidString
        }.prefix(max(0, recentLimit)).map { row($0, children: groups.children[$0.id] ?? [], supervisor: supervisor) }
        let verified = groups.history.reduce(0) { $0 + progress($1).verified }
        return Activity(total: groups.history.count + live.rows.count, active: live.activeCount,
                        verified: live.rows.reduce(verified) { $0 + $1.verified },
                        current: live.rows, recent: recent)
    }

    static func snapshot(store: TaskStore, supervisor: RunSupervisor) -> Snapshot {
        snapshot(Groups(store: store, supervisor: supervisor, includeHistory: false), supervisor: supervisor)
    }

    private static func snapshot(_ groups: Groups, supervisor: RunSupervisor) -> Snapshot {
        let roots = groups.roots
        func project(_ item: TaskStore.Record) -> Row {
            row(item, children: groups.children[item.id] ?? [], supervisor: supervisor)
        }
        let rows = roots.map(project).sorted {
            if $0.phase.priority != $1.phase.priority { return $0.phase.priority < $1.phase.priority }
            if $0.updatedAt != $1.updatedAt { return $0.updatedAt > $1.updatedAt }
            return $0.id.uuidString < $1.id.uuidString
        }
        let queued = roots.filter { $0.state == .queued }.count
        let foreground = roots.first { !$0.background && $0.state != .queued }
        return Snapshot(rows: rows, activeCount: roots.count - queued, queuedCount: queued,
                        attentionCount: rows.filter { [.attention, .waiting, .unverified].contains($0.phase) }.count,
                        latest: groups.latest.map(project), foreground: foreground.map(project))
    }

    private static func progress(_ item: TaskStore.Record) -> (verified: Int, total: Int) {
        var verified = 0, total = 0
        for step in item.checklist ?? [] where step.supersededAt == nil {
            total += 1
            if step.complete && hasText(step.evidence) { verified += 1 }
        }
        return (verified, total)
    }

    private static func row(_ item: TaskStore.Record, children: [TaskStore.Record],
                            supervisor: RunSupervisor) -> Row {
        let entry = supervisor.entry(item.id)
        let activeChildren = children.filter { !$0.state.terminal }
        let (verified, total) = progress(item)
        let question = entry?.question != nil || item.state == .waiting
        let phase: Phase
        let status: String
        if item.state.terminal {
            let requirements = item.requirements ?? []
            let incomplete = requirements.contains { !$0.satisfied || !hasText($0.evidence) }
            let pending = item.unverifiedAction != nil || item.pendingAction != nil || item.pendingActionID != nil
            if pending {
                phase = .unverified
                status = item.state == .cancelled ? "Stopped · Check the last action" : "Last action unverified"
            } else if item.state == .cancelled {
                phase = .stopped; status = "Stopped"
            } else if item.state == .interrupted {
                phase = .attention; status = "Interrupted · Review before continuing"
            } else if item.state == .failed {
                phase = .failed; status = "Failed"
            } else if verified != total || incomplete || children.contains(where: { $0.state != .succeeded }) {
                phase = .unverified; status = "Outcome unverified"
            } else if verified > 0 || !requirements.isEmpty {
                phase = .verified; status = "Verified"
            } else {
                // Successful return alone, including plain text replies, is not a verified mutation.
                phase = .finished; status = "Finished"
            }
        } else if entry?.stopRequested == true {
            phase = .running; status = "Stopping…"
        } else if question || activeChildren.contains(where: {
            $0.state == .waiting || supervisor.entry($0.id)?.question != nil
        }) {
            phase = .waiting; status = "Needs your answer"
        } else if item.requiresReview || item.state == .needsAttention ||
                    activeChildren.contains(where: { $0.requiresReview || $0.state == .needsAttention }) {
            phase = .attention; status = "Needs review"
        } else if item.unverifiedAction != nil || activeChildren.contains(where: { $0.unverifiedAction != nil }) {
            phase = .unverified; status = "Checking the last action"
        } else if item.state == .queued {
            phase = .queued; status = "Queued"
        } else if entry?.control == .takenOver {
            phase = .takenOver; status = "You have control"
        } else if entry?.control == .paused {
            phase = .paused; status = "Paused"
        } else {
            phase = .running; status = String(item.stage.prefix(90))
        }
        var actions: [Action] = []
        // A coordinating parent is not the input owner of its workers. Its owner's
        // cancellation path stops the whole group, but a local pause would not.
        if !item.state.terminal, item.state != .queued, let entry, !entry.stopRequested,
           item.scheduledReply == nil {
            if item.coordinating != true && activeChildren.isEmpty {
                switch entry.control {
                case .running: actions = [.pause, .takeOver]
                case .paused: actions = [.resume, .takeOver]
                case .takenOver: actions = [.handBack]
                }
            }
            actions.append(.stop)
        }
        let title = String(item.request.split(whereSeparator: { $0.isNewline }).first?.prefix(96) ?? "")
        return Row(id: item.id, attemptID: entry?.attemptID, revision: entry?.revision ?? 0,
                   updatedAt: item.updatedAt, title: title.isEmpty ? "Task " + item.shortID : title,
                   status: status, phase: phase, background: item.background, verified: verified,
                   total: total, childCount: activeChildren.count, actions: actions)
    }

    private static func hasText(_ text: String?) -> Bool {
        text?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
    }

    @discardableResult
    static func perform(_ action: Action, on row: Row, stop: (UUID) -> Void) -> Bool {
        perform(action, on: row, store: .shared, supervisor: .shared, stop: stop)
    }

    /// Stop follows the same live attempt across progress updates. All other commands
    /// must still apply to the exact snapshot presented, including revisions from Telegram.
    @discardableResult
    static func perform(_ action: Action, on row: Row, store: TaskStore, supervisor: RunSupervisor,
                        stop: (UUID) -> Void) -> Bool {
        guard row.actions.contains(action), let attempt = row.attemptID,
              let current = snapshot(store: store, supervisor: supervisor).rows.first(where: { $0.id == row.id }),
              current.attemptID == attempt else { return false }
        let command: RunControl.Command
        switch action {
        case .stop: return supervisor.requestStop(row.id, attemptID: attempt, stop: stop)
        case .pause: command = .pause
        case .resume: command = .resume
        case .takeOver: command = .takeOver
        case .handBack: command = .handBack
        }
        guard current == row, let transition = supervisor.apply(command, to: row.id) else { return false }
        if transition.reveal { supervisor.onReveal(row.id) }
        return true
    }
}
