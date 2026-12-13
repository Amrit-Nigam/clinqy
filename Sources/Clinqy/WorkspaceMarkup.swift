import Foundation

/// A bounded subset of Markdown. A malformed table stays plain text so a bad row
/// cannot silently shift values into another column or drop part of the answer.
enum WorkspaceMarkup: Equatable {
    /// Compact previews keep emphasis but cannot navigate, even from a context menu.
    static func inertPreview(_ source: String) -> AttributedString {
        let options = AttributedString.MarkdownParsingOptions(interpretedSyntax: .inlineOnlyPreservingWhitespace)
        guard var text = try? AttributedString(markdown: source, options: options) else { return AttributedString(source) }
        text.link = nil
        return text
    }

    case prose(String)
    case heading(String)
    case quote(String)
    case code(language: String, body: String)
    case table(Table)
    case rule

    struct Table: Equatable {
        enum Alignment { case left, center, right }
        let header: [String]
        let alignments: [Alignment]
        let rows: [[String]]

        /// A spreadsheet paste must not turn model text into formulas or new cells.
        var spreadsheetText: String {
            ([header] + rows).map { row in
                row.map { cell in
                    let clean = cell.components(separatedBy: .controlCharacters.union(.newlines))
                        .joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
                    guard let first = clean.first, "=+-@＝＋－＠".contains(first) else { return clean }
                    if let number = Double(clean), number.isFinite { return clean }
                    return "'" + clean
                }.joined(separator: "\t")
            }.joined(separator: "\n")
        }

        static func cells(_ text: String) -> [String]? {
            guard text.contains("|"), text.utf8.count <= 8192 else { return nil }
            var line = text.trimmingCharacters(in: .whitespaces)[...]
            if line.first == "|" { line = line.dropFirst() }
            var cells = [String]()
            var current = ""
            var inline = false, escape = false
            for char in line {
                if escape {
                    if char != "|" { current.append("\\") }
                    current.append(char)
                    escape = false
                } else if char == "\\" {
                    escape = true
                } else if char == "`" {
                    inline.toggle()
                    current.append(char)
                } else if char == "|", !inline {
                    cells.append(current.trimmingCharacters(in: .whitespaces))
                    guard cells.count <= 12 else { return nil }
                    current = ""
                } else { current.append(char) }
            }
            if escape { current.append("\\") }
            if !current.isEmpty { cells.append(current.trimmingCharacters(in: .whitespaces)) }
            guard !inline, (2...12).contains(cells.count) else { return nil }
            return cells
        }

        static func parse(_ lines: [String], at index: Int) -> Self? {
            guard index + 2 < lines.count, lines[index + 1].contains("---"),
                  let header = cells(lines[index]), let divider = cells(lines[index + 1]),
                  header.count == divider.count, header.contains(where: { !$0.isEmpty }) else { return nil }
            var alignments = [Alignment]()
            for mark in divider {
                let left = mark.hasPrefix(":"), right = mark.hasSuffix(":")
                let dashes = mark.dropFirst(left ? 1 : 0).dropLast(right ? 1 : 0)
                guard dashes.count >= 3, dashes.allSatisfy({ $0 == "-" }) else { return nil }
                alignments.append(right ? (left ? .center : .right) : .left)
            }
            var rows = [[String]]()
            for line in lines.dropFirst(index + 2) {
                guard line.contains("|") else { break }
                guard rows.count < 100, let values = cells(line), values.count == header.count else { return nil }
                rows.append(values)
            }
            return rows.isEmpty ? nil : Table(header: header, alignments: alignments, rows: rows)
        }
    }

    static func parse(_ raw: String) -> [Self] {
        let lines = raw.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n")
        var output = [Self]()
        var buffer = [String]()
        var index = 0
        func flush() {
            let text = buffer.joined(separator: "\n").trimmingCharacters(in: .newlines)
            if !text.isEmpty { output.append(.prose(text)) }
            buffer.removeAll(keepingCapacity: true)
        }
        while index < lines.count {
            let line = lines[index]
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("```") || trimmed.hasPrefix("~~~") {
                flush()
                let marker = trimmed.first!
                let fence = trimmed.prefix(while: { $0 == marker })
                let language = String(trimmed.dropFirst(fence.count).prefix(32)).trimmingCharacters(in: .whitespaces)
                index += 1
                let start = index
                while index < lines.count {
                    let closer = lines[index].trimmingCharacters(in: .whitespaces)
                    if closer.hasPrefix(fence) && closer.allSatisfy({ $0 == marker }) { break }
                    index += 1
                }
                output.append(.code(language: language, body: lines[start..<index].joined(separator: "\n")))
            } else if trimmed == ">" || trimmed.hasPrefix("> ") {
                flush()
                var quotes = [String]()
                while index < lines.count {
                    let item = lines[index].trimmingCharacters(in: .whitespaces)
                    guard item == ">" || item.hasPrefix("> ") else { break }
                    quotes.append(String(item.dropFirst(2)))
                    index += 1
                }
                output.append(.quote(quotes.joined(separator: "\n")))
                continue
            } else if let table = Table.parse(lines, at: index) {
                flush()
                output.append(.table(table))
                index += table.rows.count + 2
                continue
            } else if ["---", "***", "___"].contains(trimmed) {
                flush()
                output.append(.rule)
            } else if line.first == "#", let h = line.range(of: #"^#{1,6}\s+"#, options: .regularExpression) {
                flush()
                output.append(.heading(String(line[h.upperBound...])))
            } else if line.hasPrefix("- ") || line.hasPrefix("* ") {
                buffer.append("• " + line.dropFirst(2))
            } else {
                buffer.append(line)
            }
            index += 1
        }
        flush()
        return output
    }
}

/// Section boundaries preserve the original Markdown for Copy and Saved. Code
/// fences can contain their own headings, blank lines and shorter fences.
struct WorkspaceReadingSection: Identifiable, Equatable {
    let id: Int
    let title: String
    let text: String

    static func split(_ source: String) -> [Self] {
        var result = [Self]()
        var buffer = [String]()
        var length = 0
        var fence: Substring?
        var title: String?
        var hasContent = false
        func finish() {
            let text = buffer.joined(separator: "\n").trimmingCharacters(in: .newlines)
            if hasContent {
                let name = title ?? (result.isEmpty ? "Opening" : "Part \(result.count + 1)")
                result.append(.init(id: result.count, title: String(name.prefix(90)), text: text))
            }
            buffer.removeAll(keepingCapacity: true)
            hasContent = false
            length = 0
            title = nil
        }
        let lines = source.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n")
        for line in lines {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if let marker = fence {
                if trimmed.hasPrefix(marker), trimmed.allSatisfy({ $0 == marker.first }) { fence = nil }
            } else if trimmed.hasPrefix("```") || trimmed.hasPrefix("~~~") {
                if length > 1600 { finish() }
                fence = trimmed.prefix(while: { $0 == trimmed.first })
            } else if line.first == "#", let prefix = line.range(of: #"^#{1,6}\s+"#, options: .regularExpression) {
                let name = line[prefix.upperBound...].trimmingCharacters(in: .whitespaces)
                if !name.isEmpty {
                    finish()
                    title = name
                }
            } else if trimmed.isEmpty && length >= 1600 {
                finish()
                continue
            }
            length += line.count + 1
            hasContent = hasContent || !trimmed.isEmpty
            buffer.append(line)
        }
        finish()
        if result.count == 1 && result[0].title == "Opening" {
            return [.init(id: 0, title: "Full reply", text: result[0].text)]
        }
        return result
    }
}
