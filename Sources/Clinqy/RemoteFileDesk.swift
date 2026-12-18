import Foundation
import Combine

/// One ephemeral picker or preview per Mac. A restart invalidates all buttons. Only the folder
/// grant and a minimal log of claimed deliveries are stored on disk, never the document or the bot token.
@MainActor
final class RemoteFileDesk: ObservableObject {
    static let shared = RemoteFileDesk(file: FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("Clinqy/RemoteFiles/deliveries.sqlite"))

    struct Receipt: Identifiable {
        let id: String
        let date: Date
        let digest: String
        let bytes: Int
        let messageID: Int?
    }
    private static let pickerTitle = "Choose a file to preview."
    private static let previewTitle = "Send this version to your private Telegram chat"

    static func isCardText(_ text: String) -> Bool {
        text.hasPrefix(pickerTitle) || text.hasPrefix(previewTitle)
    }

    struct Card {
        let key: String
        let text: String
        let buttons: [[String: String]]
        var markup: [String: Any] {
            ["inline_keyboard": buttons.map { [$0] }]
        }
    }
    struct Delivery {
        let id: String
        let snapshot: RemoteDocuments.Snapshot
        let grant: RemoteDocuments.Grant
    }
    enum Decision {
        case choice(Card)
        case release(Delivery)
        case cancelled
        case loading
        case expired
    }
    private struct Pending {
        let key: String
        let grant: RemoteDocuments.Grant
        let options: [RemoteDocuments.Candidate]
        let snapshot: RemoteDocuments.Snapshot?
        let expires: ContinuousClock.Instant
        var message: Int?
    }

    private var db: SQLiteDatabase?
    private var pending: Pending?
    private var revision = UUID()
    private var expiry: Task<Void, Never>?
    @Published private(set) var grant: RemoteDocuments.Grant?
    @Published private(set) var receipts = [Receipt]()
    @Published private(set) var status: String?
    @Published private(set) var sending = false
    @Published private(set) var issue: String?

    init(file: URL) {
        do {
            let db = try SQLiteDatabase(file: file)
            try db.execute("""
            CREATE TABLE IF NOT EXISTS folder (id INTEGER PRIMARY KEY CHECK(id=1), json TEXT NOT NULL);
            CREATE TABLE IF NOT EXISTS deliveries (
                id TEXT PRIMARY KEY, created REAL NOT NULL, owner TEXT NOT NULL, digest TEXT NOT NULL,
                size INTEGER NOT NULL, message INTEGER
            );
            """)
            self.db = db
            if let json = try db.rows("SELECT json FROM folder WHERE id=1").first?.first {
                grant = try JSONDecoder().decode(RemoteDocuments.Grant.self, from: Data(json.utf8))
            }
            try refresh()
        } catch {
            issue = "Couldn’t read the local transfer records. File retrieval is unavailable."
            db = nil
            grant = nil
        }
    }

    func choose(_ folder: URL, recipient: String) {
        guard let db, !sending else { return }
        do {
            let value = try RemoteDocuments.grant(folder, recipient: recipient)
            let data = try JSONEncoder().encode(value)
            try db.execute("INSERT OR REPLACE INTO folder(id,json) VALUES (1,?)", [String(decoding: data, as: UTF8.self)])
            cancel()
            grant = value
            issue = nil
        } catch { issue = error.localizedDescription }
    }

    func revoke() {
        cancel()
        grant = nil
        do {
            guard let db else { throw RemoteDocuments.Failure.folder }
            try db.execute("DELETE FROM folder")
            issue = nil
        } catch { issue = "Access stopped for this session. Couldn’t remove the saved folder. Check disk permissions before restarting." }
    }

    func cancel() {
        revision = UUID()
        expiry?.cancel()
        expiry = nil
        pending = nil
        status = nil
    }

    func search(_ query: String, recipient: String, chat: Int64) async throws -> Card? {
        guard let grant, grant.recipient == recipient else { throw RemoteDocuments.Failure.folder }
        guard !sending else { return nil }
        cancel()
        let expected = revision
        status = "Searching Work"
        do {
            let items = try await Task.detached(priority: .userInitiated) {
                try RemoteDocuments.search(query, grant: grant)
            }.value
            guard expected == revision, self.grant == grant else { return nil }
            if items.count == 1 {
                return try await preview(items[0], grant: grant, chat: chat, expected: expected)
            }
            let lines = items.enumerated().map { "\($0.offset + 1). \($0.element.detail)" }
            return present(grant, options: items, snapshot: nil,
                           text: Self.pickerTitle + " Showing up to five newest matches.\n\n" + lines.joined(separator: "\n\n"))
        } catch {
            guard expected == revision else { return nil }
            cancel()
            throw error
        }
    }

    private func preview(_ item: RemoteDocuments.Candidate, grant: RemoteDocuments.Grant, chat: Int64, expected: UUID) async throws -> Card? {
        status = "Preparing preview"
        let snapshot = try await Task.detached(priority: .userInitiated) {
            try RemoteDocuments.snapshot(item, grant: grant)
        }.value
        guard expected == revision, self.grant == grant else { return nil }
        var text = """
        \(Self.previewTitle) (\(chat))?

        \(item.detail)
        Type · \((item.name as NSString).pathExtension.uppercased())
        SHA-256 · \(snapshot.digest)

        Approval expires in two minutes. Telegram will receive a copy.
        """
        let unconfirmed = try db?.rows("SELECT id FROM deliveries WHERE owner=? AND digest=? AND message IS NULL LIMIT 1",
                                      [grant.recipient, snapshot.digest])
        if unconfirmed?.isEmpty == false {
            text += "\n\nAn earlier upload of these bytes is unconfirmed. Check this chat before sending another copy."
        }
        return present(grant, options: [], snapshot: snapshot, text: text)
    }

    private func present(_ grant: RemoteDocuments.Grant, options: [RemoteDocuments.Candidate], snapshot: RemoteDocuments.Snapshot?, text: String) -> Card {
        let key = UUID().uuidString
        let deadline = ContinuousClock.now.advanced(by: .seconds(120))
        pending = Pending(key: key, grant: grant, options: options, snapshot: snapshot, expires: deadline)
        status = snapshot == nil ? "Waiting for a file choice" : "Waiting for approval on Telegram"
        expiry?.cancel()
        expiry = Task { [weak self] in
            try? await ContinuousClock().sleep(until: deadline)
            if !Task.isCancelled, self?.pending?.key == key { self?.cancel() }
        }
        func button(_ title: String, _ command: String) -> [String: String] {
            ["text": title, "callback_data": "file:\(key):\(command)"]
        }
        var buttons = options.enumerated().map { button("\($0.offset + 1) · " + $0.element.name.prefix(38), String($0.offset)) }
        if snapshot != nil { buttons.append(button("Send once", "send")) }
        buttons.append(button("Cancel", "cancel"))
        return Card(key: key, text: text, buttons: buttons)
    }

    func isCurrent(_ card: Card, recipient: String) -> Bool {
        guard let pending else { return false }
        return pending.key == card.key && pending.grant.recipient == recipient && pending.expires > .now
    }

    @discardableResult
    func bind(_ card: Card, message: Int?) -> Bool {
        guard let pending, pending.key == card.key, pending.expires > .now else { return false }
        guard let message, message > 0 else { cancel(); return false }
        self.pending?.message = message
        return true
    }

    func decide(_ data: String, message: Int, recipient: String, chat: Int64) async throws -> Decision {
        let parts = data.components(separatedBy: ":")
        guard parts.count == 3, parts[0] == "file", let p = pending, p.key == parts[1],
              p.grant == grant, p.grant.recipient == recipient, p.expires > .now, !sending else { return .expired }
        guard let bound = p.message else { return .loading }
        guard bound == message else { return .expired }
        let action = parts[2]
        if action == "cancel" { cancel(); return .cancelled }
        if let index = Int(action), p.options.indices.contains(index) {
            cancel()
            let expected = revision
            do {
                if let card = try await preview(p.options[index], grant: p.grant, chat: chat, expected: expected) { return .choice(card) }
                return .expired
            } catch {
                if revision == expected { cancel() }
                throw error
            }
        }
        guard action == "send", let snapshot = p.snapshot, let db else { return .expired }
        // Invalidate the button synchronously, before any I/O or suspension. Recheck the source
        // to reject swaps, then send only the bytes frozen for this exact preview.
        cancel()
        let expected = revision
        status = "Checking approved version"
        defer { if revision == expected { status = nil } }
        let digest = try await Task.detached(priority: .userInitiated) {
            try RemoteDocuments.snapshot(snapshot.item, grant: p.grant).digest
        }.value
        guard expected == revision, p.grant == grant, p.expires > .now else { return .expired }
        guard digest == snapshot.digest else { throw RemoteDocuments.Failure.changed }
        // The primary key is the one-use release. A crash or timeout after this point stays uncertain.
        try db.execute("INSERT INTO deliveries(id,created,owner,digest,size) VALUES (?,?,?,?,?)", [
            p.key, String(Date().timeIntervalSince1970), recipient, digest, String(snapshot.data.count)
        ])
        sending = true
        try? refresh()
        return .release(Delivery(id: p.key, snapshot: snapshot, grant: p.grant))
    }

    @discardableResult
    func record(_ delivery: Delivery, message: Int?) -> Bool {
        defer { sending = false }
        guard let db else { return false }
        do {
            if let message, message > 0 {
                try db.execute("UPDATE deliveries SET message=? WHERE id=? AND owner=? AND message IS NULL",
                               [String(message), delivery.id, delivery.grant.recipient])
            }
            try refresh()
            guard let message, message > 0 else { return false }
            let saved = try db.rows("SELECT message FROM deliveries WHERE id=? AND owner=?", [delivery.id, delivery.grant.recipient])
            return saved.first?.first == String(message)
        } catch {
            issue = "Couldn’t save the Telegram receipt. Check the chat before requesting the file again."
            return false
        }
    }

    func clearReceipts() {
        guard !sending else { return }
        do { try db?.execute("DELETE FROM deliveries"); try refresh() }
        catch { issue = "Couldn’t clear the transfer records." }
    }

    private func refresh() throws {
        guard let db else { return }
        try db.execute("DELETE FROM deliveries WHERE created < ?", [String(Date().addingTimeInterval(-7 * 86400).timeIntervalSince1970)])
        receipts = try db.rows("SELECT id,created,digest,size,message FROM deliveries ORDER BY created DESC LIMIT 20").map { row in
            Receipt(id: row[0], date: Date(timeIntervalSince1970: Double(row[1]) ?? 0), digest: row[2], bytes: Int(row[3]) ?? 0, messageID: Int(row[4]))
        }
    }
}
