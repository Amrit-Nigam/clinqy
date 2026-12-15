import Foundation

/// Read-only search across local records. A result names a destination, never an operation to execute.
enum WorkspaceSearch {
    enum Scope: String, CaseIterable {
        case all = "All", chats = "Chats", saved = "Saved", schedules = "Schedules", tasks = "Tasks", shortcuts = "Shortcuts"
    }

    /// Search terms are local navigation hints only. They never become slash commands,
    /// task instructions or suggested text in the destination conversation.
    private static let hints: [WorkspaceShortcut: [String]] = [
        .ask: ["summarize a document", "PDF", "question"],
        .draft: ["compose", "rewrite", "email", "writing"],
        .draw: ["3D", "chart", "diagram", "cube", "visual explanation"],
        .guide: ["highlight", "step by step", "how to"],
        .snip: ["OCR", "translate", "screenshot", "read from screen", "extract text"],
        .today: ["daily brief", "plan my day", "calendar", "reminders", "unread"],
        .note: ["new note", "add reminder"],
        .saved: ["templates", "bookmarks", "saved reminders"],
        .notch: ["quick chat"],
        .schedule: ["recurring", "repeat", "routine", "automate"],
        .voice: ["read aloud", "captions", "dictation", "microphone", "vocabulary", "speech"],
        .talk: ["hands free", "conversation"],
        .live: ["live companion", "realtime", "share window", "screen sharing", "instant commands"],
        .connections: ["Slack", "Notion", "Google", "Gmail", "MCP", "accounts"],
        .telegram: ["phone", "remote access", "files only", "pairing", "workspace drafts", "watch task"]
    ]

    enum Target: Equatable {
        case shortcut(WorkspaceShortcut)
        case chat(UUID, String)
        case saved(String)
        case schedule(UUID)
        case task(UUID)
    }

    struct Record {
        let id: UUID
        let title: String
        let detail: String
    }

    struct Result: Identifiable {
        let id: String
        let symbol: String
        let title: String
        let detail: String
        let category: String
        let target: Target
    }

    struct Index {
        let chats: [WorkspaceThread]
        let saved: [WorkspaceSaved.Entry]
        let schedules: [Record]
        let tasks: [Record]

        func search(_ raw: String, scope: Scope) -> [Result] {
            let query = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            var results = [(score: Int, index: Int, item: Result)]()
            func score(_ value: String) -> Int {
                guard !query.isEmpty else { return 1 }
                if value.localizedCaseInsensitiveCompare(query) == .orderedSame { return 100 }
                guard let match = value.localizedStandardRange(of: query) else { return 0 }
                return match.lowerBound == value.startIndex ? 80 : 60
            }
            func add(_ item: Result, priority: Int) {
                results.append((priority, results.count, item))
            }
            if scope == .all || scope == .shortcuts {
                for key in WorkspaceShortcut.allCases where key != .find {
                    let hints = WorkspaceSearch.hints[key] ?? []
                    let direct = max(score(key.command), score(key.rawValue), score(key.title))
                    let match = query.count < 2 ? nil : hints.first { $0.localizedStandardContains(query) }
                    let rank = max(direct, match.map { score($0) - 8 } ?? 0)
                    guard rank > 0 else { continue }
                    let context = match ?? (scope == .shortcuts ? hints.prefix(3).joined(separator: ", ") : "")
                    let detail = context.isEmpty ? key.command : key.command + " · " + context
                    add(.init(id: key.command, symbol: key.symbol, title: key.title, detail: detail,
                              category: "Shortcut", target: .shortcut(key)), priority: query.isEmpty ? 0 : rank)
                }
            }
            if scope == .all || scope == .chats {
                var shown = 0
                for chat in chats {
                    if Task.isCancelled { return [] }
                    if query.isEmpty && (chat.archived || (scope == .all && shown >= 4)) { continue }
                    let rank = score(chat.name)
                    let match = rank == 0 ? chat.latestMatch(query) : nil
                    guard rank > 0 || match != nil else { continue }
                    let status = chat.archived ? "Archived chat" : chat.question != nil ? "Needs input" :
                        chat.busy ? "Working" : chat.unread ? "New reply" : chat.mode.rawValue
                    add(.init(id: "chat-" + chat.id.uuidString, symbol: chat.archived ? "archivebox" : "bubble.left",
                              title: chat.name, detail: match ?? status, category: chat.archived ? "Archived" : "Chat",
                              target: .chat(chat.id, match == nil ? "" : query)),
                        priority: max(rank, 40) - (chat.archived ? 10 : 0))
                    shown += 1
                }
            }
            if scope == .saved || (scope == .all && !query.isEmpty) {
                for note in saved {
                    if Task.isCancelled { return [] }
                    let rank = score(note.text)
                    guard rank > 0 else { continue }
                    let excerpt = WorkspaceMessage(text: note.text, isUser: true).matchSnippet(query)
                    add(.init(id: "note-" + note.id, symbol: "bookmark", title: excerpt ?? String(note.text.prefix(95)),
                              detail: (note.done ? "Done" : note.origin.rawValue) + " · " + note.created.formatted(date: .abbreviated, time: .omitted),
                              category: "Saved", target: .saved(note.id)), priority: rank)
                }
            }
            for (type, records) in [(Scope.schedules, schedules), (.tasks, tasks)] where scope == type || (scope == .all && !query.isEmpty) {
                let planned = type == .schedules
                for record in records {
                    if Task.isCancelled { return [] }
                    let rank = max(score(record.title), score(record.detail) - 15)
                    guard rank > 0 else { continue }
                    let excerpt = WorkspaceMessage(text: record.title, isUser: true).matchSnippet(query)
                    add(.init(id: type.rawValue + record.id.uuidString, symbol: planned ? "calendar" : "list.bullet.rectangle",
                              title: excerpt ?? String(record.title.prefix(100)), detail: record.detail,
                              category: planned ? "Schedule" : "Task", target: planned ? .schedule(record.id) : .task(record.id)),
                        priority: rank)
                }
            }
            return results.sorted { $0.score == $1.score ? $0.index < $1.index : $0.score > $1.score }
                .prefix(60).map(\.item)
        }
    }
}
