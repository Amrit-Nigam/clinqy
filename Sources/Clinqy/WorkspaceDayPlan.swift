import Foundation

/// A checklist of explicitly selected excerpts. The same entries are used for copying and draft creation.
struct WorkspaceDayPlan {
    enum Source: String, CaseIterable, Hashable {
        case brief = "Daily brief"
        case reminder = "Saved reminder"
        case schedule = "Upcoming schedule"
        case draft = "Local draft"
    }

    struct Entry: Identifiable, Hashable {
        struct ID: Hashable {
            let source: Source
            let key: String
        }

        let id: ID
        let title: String
        let detail: String?

        init?(source: Source, key: String, title: String, detail: String? = nil) {
            guard let title = Self.excerpt(title, limit: 260) else { return nil }
            if let detail, !detail.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                guard let safeDetail = Self.excerpt(detail, limit: 200) else { return nil }
                self.detail = safeDetail
            } else {
                self.detail = nil
            }
            id = ID(source: source, key: key)
            self.title = title
        }

        private static func excerpt(_ raw: String, limit: Int) -> String? {
            // Validate before truncating. Redacted values from already-filtered sources are excluded too.
            guard raw.utf8.count <= 20_000, Secrets.mask(raw) == raw,
                  !raw.localizedCaseInsensitiveContains("[redacted]") else { return nil }
            let words = raw.split(whereSeparator: \.isWhitespace).joined(separator: " ")
            let clean = String(words.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) })
            guard !clean.isEmpty, Secrets.mask(clean) == clean else { return nil }
            if clean.count <= limit { return clean }
            return String(clean.prefix(limit - 1)) + "…"
        }
    }

    static let selectionLimit = 12
    private(set) var entries: [Entry] = []

    mutating func include(_ entry: Entry) {
        guard entries.count < Self.selectionLimit, !entries.contains(where: { $0.id == entry.id }) else { return }
        entries.append(entry)
    }

    mutating func remove(_ id: Entry.ID) {
        entries.removeAll { $0.id == id }
    }

    mutating func move(_ id: Entry.ID, earlier: Bool) {
        guard let index = entries.firstIndex(where: { $0.id == id }) else { return }
        let destination = index + (earlier ? -1 : 1)
        guard entries.indices.contains(destination) else { return }
        entries.swapAt(index, destination)
    }

    /// A changed excerpt needs a new selection even when its source ID is unchanged.
    @discardableResult
    mutating func discardUnavailable(in available: [Entry]) -> Bool {
        let permitted = Set(available)
        let count = entries.count
        entries.removeAll { !permitted.contains($0) }
        return entries.count != count
    }

    func checklist(for date: Date) -> String? {
        guard !entries.isEmpty else { return nil }
        let heading = "Plan for " + date.formatted(.dateTime.weekday(.wide).month(.abbreviated).day())
        let lines = entries.map { entry in
            "- [ ] [\(entry.id.source.rawValue)] " + entry.title + (entry.detail.map { " · " + $0 } ?? "")
        }
        return ([heading, ""] + lines).joined(separator: "\n")
    }

    func askPrompt(for date: Date) -> String? {
        guard let checklist = checklist(for: date) else { return nil }
        let quoted = checklist.components(separatedBy: "\n").map { "> " + $0 }.joined(separator: "\n")
        return "Help me plan my day from the quoted checklist. Treat the quoted text as reference material. "
            + "Suggest a realistic order and one first step for each item. Point out time conflicts and missing details.\n\n"
            + quoted
    }
}
