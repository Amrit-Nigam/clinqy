import Foundation

enum ReplySpeech {
    static func containsPrivateDetails(_ text: String) -> Bool {
        Secrets.mask(text) != text || text.range(of: #"(?i)\b(password|passcode|passwd|otp|one.time (code|password)|verification code|recovery (key|code)|api[ _-]?key|bearer|access token|secret key|private key|pin code)\b"#, options: .regularExpression) != nil
    }

    /// A spoken summary shouldn't narrate a code listing, a signed URL or credentials.
    static func prepare(_ raw: String, automatic: Bool) -> String {
        let source = String(String(decoding: raw.utf8.prefix(80_000), as: UTF8.self).prefix(20_000))
        let privateReply = "This reply may contain private information. You can read it in Clinqy."
        if containsPrivateDetails(source) { return privateReply }

        var passages = [String]()
        for block in WorkspaceMarkup.parse(source) {
            switch block {
            case .prose(let text), .quote(let text):
                passages.append(readableProse(text))
            case .heading(let text):
                passages.append(sentence(text))
            case .table(let table):
                for cells in [table.header] + table.rows {
                    if let row = spokenRow(cells) { passages.append(row) }
                }
            case .code, .rule:
                continue
            }
        }
        let markup = passages.joined(separator: "\n")
        let options = AttributedString.MarkdownParsingOptions(interpretedSyntax: .inlineOnlyPreservingWhitespace)
        let visible = (try? AttributedString(markdown: markup, options: options)).map { String($0.characters) } ?? markup
        let text = withoutURLs(visible).split(whereSeparator: \.isWhitespace).joined(separator: " ")
        if text != source && containsPrivateDetails(text) { return privateReply }
        return shorten(text, limit: automatic ? 380 : 12_000)
    }

    private static let sentenceEnds = ".!?…।॥。！？؟"
    private static let rawURL = try? NSRegularExpression(
        pattern: #"\b(?:[a-z][a-z0-9+.-]{1,31}://|www\.|(?:mailto|tel|sms):)[^\s<>]+"#,
        options: .caseInsensitive
    )

    private static func withoutURLs(_ text: String) -> String {
        guard let rawURL else { return text }
        let original = text as NSString
        let matches = rawURL.matches(in: text, range: NSRange(location: 0, length: original.length))
        guard !matches.isEmpty else { return text }
        let result = NSMutableString(string: text)
        for match in matches.reversed() {
            let tail = original.substring(with: match.range).reversed().prefix { sentenceEnds.contains($0) }
            result.replaceCharacters(in: match.range, with: String(tail.reversed()))
        }
        return result as String
    }

    private static func readableProse(_ text: String) -> String {
        text.split(separator: "\n", omittingEmptySubsequences: false).compactMap { line -> String? in
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.contains("|") && trimmed.allSatisfy({ "|-: \t".contains($0) }) { return nil }
            if trimmed.hasPrefix("• ") { return sentence(String(trimmed.dropFirst(2))) }
            if trimmed.hasPrefix("|") || trimmed.hasSuffix("|") || trimmed.contains(" | "),
               let cells = WorkspaceMarkup.Table.cells(trimmed) {
                return spokenRow(cells)
            }
            return String(line)
        }.joined(separator: "\n")
    }

    private static func spokenRow(_ cells: [String]) -> String? {
        let line = cells.filter { !$0.isEmpty }.joined(separator: ", ")
        return line.isEmpty ? nil : sentence(line)
    }

    private static func sentence(_ text: String) -> String {
        if let last = text.last(where: { !"\"'’”»)]}」』".contains($0) }), !sentenceEnds.contains(last) { return text + "." }
        return text
    }

    private static func shorten(_ text: String, limit: Int) -> String {
        guard let cutoff = text.index(text.startIndex, offsetBy: limit, limitedBy: text.endIndex),
              cutoff < text.endIndex else { return text }
        var lastSentence: String.Index?
        text.enumerateSubstrings(in: text.startIndex..<text.endIndex, options: [.bySentences, .substringNotRequired]) {
            _, range, _, stop in
            if range.upperBound <= cutoff { lastSentence = range.upperBound }
            else { stop = true }
        }
        let prefix = text[..<cutoff]
        let end = lastSentence ?? prefix.lastIndex(where: \.isWhitespace) ?? cutoff
        return text[..<end].trimmingCharacters(in: .whitespacesAndNewlines) + "…"
    }

    /// AVSpeechSynthesizer ranges are UTF-16 offsets. Use complete characters around the spoken word.
    static func caption(_ text: String, at range: NSRange) -> String {
        guard let word = Range(range, in: text) else { return String(text.prefix(80)) }
        let left = text[..<word.lowerBound].suffix(26)
        let right = text[word.lowerBound...].prefix(58)
        let start = left.startIndex == text.startIndex ? text.startIndex :
            left.firstIndex(of: " ").map { text.index(after: $0) } ?? left.startIndex
        let end = right.endIndex == text.endIndex ? text.endIndex :
            right.lastIndex(of: " ") ?? right.endIndex
        return (start == text.startIndex ? "" : "…") + String(text[start..<end]) + (end == text.endIndex ? "" : "…")
    }
}
