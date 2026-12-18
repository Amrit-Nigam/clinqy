import Foundation

/// Local suggestions only. A match can open an unsaved editor, never enqueue a task.
struct WorkspaceRoutine: Identifiable {
    let id: UUID
    let owner: UUID
    let prompt: String
    let mode: WorkspaceReplyMode
    let dayCount: Int
    let last: Date

    private struct Key: Hashable {
        let mode: WorkspaceReplyMode
        let prompt: String
    }

    static func suggestions(in thread: WorkspaceThread, excluding automatic: Set<UUID>,
                            now: Date, calendar: Calendar = .current) -> [WorkspaceRoutine] {
        guard !thread.archived, let cutoff = calendar.date(byAdding: .day, value: -30, to: now) else { return [] }
        let recent = thread.messages.suffix(200)
        let successes = Set(recent.compactMap { !$0.isUser && !$0.failed ? $0.taskID : nil })
        var groups = [Key: [WorkspaceMessage]]()
        for message in recent where message.isUser && message.date >= cutoff && message.date <= now {
            guard let mode = message.responseMode, mode == .ask || mode == .draft, let task = message.taskID,
                  successes.contains(task), !automatic.contains(task), message.files.isEmpty,
                  (15...320).contains(message.text.count), !message.text.contains("[redacted]"),
                  Secrets.mask(message.text) == message.text else { continue }
            groups[Key(mode: mode, prompt: message.text), default: []].append(message)
        }
        return groups.compactMap { key, entries in
            let days = Set(entries.map { calendar.startOfDay(for: $0.date) })
            guard days.count >= 2, let latest = entries.max(by: { $0.date < $1.date }) else { return nil }
            return WorkspaceRoutine(id: latest.id, owner: thread.id, prompt: key.prompt, mode: key.mode,
                                    dayCount: days.count, last: latest.date)
        }.sorted { $0.last > $1.last }
    }
}
