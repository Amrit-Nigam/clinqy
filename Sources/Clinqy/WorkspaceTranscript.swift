import Foundation

extension WorkspaceMessage {
    func matchSnippet(_ query: String) -> String? {
        guard !query.isEmpty else { return nil }
        for value in [visual?.summary ?? text] + files.map(\.lastPathComponent) {
            guard let found = value.localizedStandardRange(of: query) else { continue }
            // Short notes should keep their first words even when the hit is near the end.
            // Otherwise leave enough context before the hit to fit a narrow search row.
            var start = value.startIndex
            if value.prefix(91).count > 90,
               let candidate = value.index(found.lowerBound, offsetBy: -20, limitedBy: value.startIndex) {
                start = candidate
                for _ in 0..<12 where start > value.startIndex {
                    let previous = value.index(before: start)
                    if value[previous].isWhitespace { break }
                    start = previous
                }
            }
            let excerpt = value[start...].prefix(90)
            let fragment = excerpt.split(whereSeparator: \.isWhitespace).joined(separator: " ")
            return (start == value.startIndex ? "" : "…") + fragment + (excerpt.endIndex == value.endIndex ? "" : "…")
        }
        return nil
    }
}

extension WorkspaceThread {
    func matches(_ query: String) -> [UUID] {
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !term.isEmpty else { return [] }
        return messages.compactMap { $0.matchSnippet(term) == nil ? nil : $0.id }
    }

    func latestMatch(_ query: String) -> String? {
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !term.isEmpty else { return nil }
        for message in messages.reversed() {
            if let excerpt = message.matchSnippet(term) { return excerpt }
        }
        return nil
    }

    /// Only visible, completed messages. Do not serialize the thread or resolve attachment paths.
    func transcript() -> String {
        var lines = [name, ""]
        for message in messages {
            let status = message.failed ? " · Incomplete" : ""
            let date = message.date.formatted(date: .abbreviated, time: .shortened)
            lines.append((message.isUser ? "You" : name) + " · " + date + status)
            lines.append(message.visual?.summary ?? message.text)
            if !message.files.isEmpty {
                lines.append("Files: " + message.files.map(\.lastPathComponent).joined(separator: ", "))
            }
            lines.append("")
        }
        return Secrets.mask(lines.joined(separator: "\n"))
    }
}
