import Foundation

enum WorkspaceShortcut: String, CaseIterable {
    case ask, draft, draw, guide, snip, find, today, note, saved, chats, schedule, voice, talk, live, connections, telegram
    var command: String { "/" + rawValue }
    var title: String {
        switch self {
        case .snip: return "Read text from a screen area"
        case .find: return "Search chats, saved notes, schedules and tasks"
        case .ask: return "Ask a question in a new chat"
        case .draft: return "Write a draft in a new chat"
        case .draw: return "Draw an interactive explanation"
        case .guide: return "Find a control or get a walkthrough"
        case .note: return "Write a personal note on this Mac"
        case .saved: return "Open saved notes"
        case .today: return "Review replies, tasks and schedules"
        case .chats: return "Open chats and agents"
        case .schedule: return "Review a new schedule"
        case .live: return "Open the floating Live companion"
        case .talk: return "Talk without taking Mac actions"
        case .voice: return "Voice and playback"
        case .connections: return "Manage connections"
        case .telegram: return "Telegram and Work folder"
        }
    }
    var symbol: String {
        switch self {
        case .snip: return "text.viewfinder"
        case .find: return "magnifyingglass"
        case .ask: return "text.bubble"
        case .draft: return "square.and.pencil"
        case .draw: return "cube"
        case .guide: return "cursorarrow.rays"
        case .note: return "square.and.pencil"
        case .saved: return "bookmark"
        case .today: return "sun.max"
        case .chats: return "bubble.left.and.bubble.right"
        case .schedule: return "calendar"
        case .live: return "waveform.and.magnifyingglass"
        case .talk: return "waveform.circle"
        case .voice: return "waveform"
        case .connections: return "link"
        case .telegram: return "paperplane"
        }
    }
    /// Background targets and a suggested correction never override an explicit workspace destination.
    /// Pending answers and steering input still belong to the active task.
    static func reserves(_ raw: String, acceptingNewRequest: Bool) -> Bool {
        guard acceptingNewRequest else { return false }
        let input = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return input.hasPrefix("@") || parse(input) != nil ||
            (input.hasPrefix("/") && allCases.contains { $0.command.hasPrefix(input.lowercased()) })
    }

    static func parse(_ raw: String) -> (shortcut: Self, text: String)? {
        guard raw.hasPrefix("/") else { return nil }
        let parts = raw.split(maxSplits: 1, whereSeparator: \.isWhitespace)
        guard let first = parts.first else { return nil }
        let name = String(first.dropFirst()).lowercased()
        let text = parts.count > 1 ? parts[1].trimmingCharacters(in: .whitespacesAndNewlines) : ""
        // Keep retired local commands out of model prompts.
        if name == "notch" { return (text.isEmpty ? .chats : .ask, text) }
        guard let item = Self(rawValue: name) else { return nil }
        return (item, text)
    }
}

/// Shared by the keyboard and pointer paths. Completing a partial command never submits a task.
struct CommandChoice: Identifiable, Equatable {
    enum Action: Equatable {
        case fill(String)
        case open(String)
    }
    var id: String
    var symbol: String
    var title: String
    var detail: String
    var action: Action

    static func matches(_ input: String, chats: [WorkspaceThread]) -> [Self] {
        if input.hasPrefix("@") {
            guard !input.contains(":") else { return [] }
            let name = input.dropFirst().trimmingCharacters(in: .whitespaces)
            return chats.filter { !$0.archived && !$0.name.contains(":") &&
                (name.isEmpty || $0.name.localizedStandardContains(name)) }
                .sorted { left, right in
                    let exact = left.name.caseInsensitiveCompare(name) == .orderedSame
                    return exact && right.name.caseInsensitiveCompare(name) != .orderedSame
                }
                .map { chat in
                    let lane = chat.mode == .act ? (chat.background ? "Background" : "Foreground") : chat.mode.rawValue
                    return CommandChoice(id: chat.id.uuidString, symbol: chat.unread ? "bubble.left.fill" : "at",
                                         title: chat.name, detail: chat.busy ? "Working" : lane,
                                         action: .fill("@\(chat.name): "))
                }
        }
        guard input.hasPrefix("/") else { return [] }
        if let command = WorkspaceShortcut.parse(input) {
            return [.init(id: command.shortcut.command, symbol: command.shortcut.symbol, title: command.shortcut.command,
                          detail: command.shortcut.title, action: .open(input))]
        }
        return WorkspaceShortcut.allCases.filter { $0.command.hasPrefix(input.lowercased()) }.map { choice in
            let addText = [WorkspaceShortcut.ask, .draft, .draw, .guide, .schedule, .note, .find].contains(choice)
            return CommandChoice(id: choice.command, symbol: choice.symbol, title: choice.command, detail: choice.title,
                                 action: addText ? .fill(choice.command + " ") : .open(choice.command))
        }
    }

    static func index(_ current: Int, moving delta: Int, count: Int) -> Int {
        guard count > 0 else { return 0 }
        return (min(max(0, current), count - 1) + (delta % count) + count) % count
    }
}
