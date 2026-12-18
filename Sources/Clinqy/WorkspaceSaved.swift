import Foundation
import Combine
import CryptoKit

/// Personal copies are not agent context. Explicitly move a copy to a new draft to use one.
@MainActor
final class WorkspaceSaved: ObservableObject {
    enum Origin: String, Codable {
        case mac = "Mac"
        case chat = "Chat"
        case telegram = "Telegram"
    }
    struct Entry: Codable, Identifiable, Equatable {
        let id: String
        let origin: Origin
        var text: String
        var created = Date()
        var pinned = false
        var done = false
        var reminder: Date?
        var revision = UUID()

        var reminderID: String? {
            guard !done, let reminder else { return nil }
            let identity = id + ":" + String(reminder.timeIntervalSince1970)
            return "clinqy.saved." + SHA256.hash(data: Data(identity.utf8)).map { String(format: "%02x", $0) }.joined()
        }
    }
    static let limit = 20_000
    @Published private(set) var entries = [Entry]()
    @Published private(set) var issue: String?
    @Published private(set) var unreadable = 0
    @Published var reminderIssue: String?
    var remindersChanged: ((Bool) -> Void)?
    var available: Bool { database != nil && unreadable == 0 }
    private var database: SQLiteDatabase?

    init(file: URL) {
        do {
            let db = try SQLiteDatabase(file: file)
            try db.execute("CREATE TABLE IF NOT EXISTS saved(id TEXT PRIMARY KEY, item TEXT NOT NULL)")
            for row in try db.rows("SELECT id,item FROM saved") {
                if let item = try? JSONDecoder().decode(Entry.self, from: Data(row[1].utf8)), item.id == row[0] {
                    entries.append(item)
                } else { unreadable += 1 }
            }
            database = db
            order()
        } catch { issue = "Couldn’t open Saved. Existing items are preserved." }
    }

    var openCount: Int { entries.filter { !$0.done }.count }

    var reminders: [Entry] {
        entries.filter { !$0.done && $0.reminder != nil }.sorted {
            ($0.reminder ?? .distantFuture) < ($1.reminder ?? .distantFuture)
        }
    }

    func due(through deadline: Date) -> [Entry] {
        reminders.filter { ($0.reminder ?? .distantFuture) <= deadline }
    }

    func matches(_ query: String, done: Bool) -> [Entry] {
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        return entries.filter { $0.done == done && (term.isEmpty || $0.text.localizedStandardContains(term)) }
    }

    static func validation(_ raw: String) -> String? {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.isEmpty { return "Add some text to save." }
        if text.count > limit { return "Keep the text under 20,000 characters." }
        if text != Secrets.mask(text) { return "Remove passwords and access keys before saving." }
        return nil
    }

    /// Redelivered Telegram updates must not recreate or overwrite an edited item.
    @discardableResult
    func capture(_ raw: String, origin: Origin, remoteKey: String? = nil, reminder: Date? = nil) -> Bool {
        guard (origin == .telegram) == (remoteKey != nil), remoteKey == nil || reminder == nil else { return false }
        if let problem = Self.validation(raw) { issue = problem; return false }
        let id = remoteKey.map { "phone-" + SHA256.hash(data: Data($0.utf8)).map { String(format: "%02x", $0) }.joined() }
            ?? UUID().uuidString
        if entries.contains(where: { $0.id == id }) { return true }
        let entry = Entry(id: id, origin: origin, text: raw.trimmingCharacters(in: .whitespacesAndNewlines), reminder: reminder)
        guard persist(entry, new: true) else { return false }
        if reminder != nil { remindersChanged?(true) }
        return true
    }

    @discardableResult
    func change(_ original: Entry, _ operation: (inout Entry) -> Void) -> Bool {
        guard current(original) else { return false }
        var updated = original
        operation(&updated)
        if updated.done { updated.reminder = nil }
        updated.text = updated.text.trimmingCharacters(in: .whitespacesAndNewlines)
        if let problem = Self.validation(updated.text) { issue = problem; return false }
        updated.revision = UUID()
        guard persist(updated, new: false) else { return false }
        if updated.reminder != original.reminder { remindersChanged?(updated.reminder != nil) }
        return true
    }

    @discardableResult
    func remove(_ original: Entry) -> Bool {
        guard current(original), let database else { return false }
        do {
            try database.execute("DELETE FROM saved WHERE id=?", [original.id])
            entries.removeAll { $0.id == original.id }
            issue = nil
            if original.reminder != nil { remindersChanged?(false) }
            return true
        } catch {
            issue = "Couldn’t remove this item. Please try again."
            return false
        }
    }

    private func current(_ entry: Entry) -> Bool {
        guard entries.contains(where: { $0.id == entry.id && $0.revision == entry.revision }) else {
            issue = "This item changed. Open it again to review the latest version."
            return false
        }
        return true
    }

    private func persist(_ entry: Entry, new: Bool) -> Bool {
        guard let database else { return false }
        do {
            let raw = String(decoding: try JSONEncoder().encode(entry), as: UTF8.self)
            if new { try database.execute("INSERT INTO saved(item,id) VALUES (?,?)", [raw, entry.id]) }
            else { try database.execute("UPDATE saved SET item=? WHERE id=?", [raw, entry.id]) }
            entries.removeAll { $0.id == entry.id }
            entries.append(entry)
            order()
            issue = nil
            return true
        } catch { issue = "Couldn’t save this item. Check available space and try again."; return false }
    }

    private func order() {
        entries.sort { $0.pinned == $1.pinned ? $0.created > $1.created : $0.pinned }
    }
}
