import Foundation
import CryptoKit

/// Compare UTF-16 ranges against the exact field contents macOS reported. Only hashes
/// survive the initial read. No clipboard, keystrokes, Return events or focus changes.
struct DictationFieldState: Equatable {
    let selection: NSRange
    let hash: SHA256.Digest

    init?(text: String, selection: NSRange) {
        let length = text.utf16.count
        guard length <= 250_000, selection.location >= 0, selection.length >= 0,
              selection.location <= length, selection.length <= length - selection.location,
              let range = Range(selection, in: text), NSRange(range, in: text) == selection,
              range.lowerBound == text.endIndex || text.indices.contains(range.lowerBound),
              range.upperBound == text.endIndex || text.indices.contains(range.upperBound) else { return nil }
        self.selection = selection
        self.hash = SHA256.hash(data: Data(text.utf8))
    }

    func matchesSelection(in value: String, selected: String) -> Bool {
        guard selection.length > 0, self == DictationFieldState(text: value, selection: selection),
              let range = Range(selection, in: value) else { return false }
        return value[range].utf8.elementsEqual(selected.utf8)
    }

    func replaced(in value: String, by text: String) -> String? {
        guard self == DictationFieldState(text: value, selection: selection),
              let range = Range(selection, in: value) else { return nil }
        return value.replacingCharacters(in: range, with: text)
    }
}

/// Explicit local spelling preferences. Match complete spoken phrases once, longest first,
/// so one substitution cannot trigger another or rewrite a substring of an address or URL.
struct VoiceWord: Codable, Identifiable, Equatable {
    let id: UUID
    let spelling: String
    let heard: String

    static let key = "speechDictionary"
    static var current: [VoiceWord] {
        guard let data = UserDefaults.standard.data(forKey: key) else { return [] }
        return decode(data)
    }
    static func decode(_ data: Data) -> [VoiceWord] {
        (try? JSONDecoder().decode([VoiceWord].self, from: data)) ?? []
    }

    static func create(spelling: String, heard: String, existing: [VoiceWord]) -> VoiceWord? {
        let name = spelling.trimmingCharacters(in: .whitespacesAndNewlines)
        let alias = heard.trimmingCharacters(in: .whitespacesAndNewlines)
        let phrases = [name, alias].filter { !$0.isEmpty }
        guard !name.isEmpty, existing.count < 60, phrases.allSatisfy({ phrase in
            phrase.count <= 50 && phrase.contains(where: \.isLetter) &&
            phrase.allSatisfy { $0.isLetter || $0.isNumber || " -'’+&.".contains($0) } &&
            phrase == Secrets.mask(phrase) && !existing.contains(where: {
                $0.spelling.caseInsensitiveCompare(phrase) == .orderedSame || $0.heard.caseInsensitiveCompare(phrase) == .orderedSame
            })
        }) else { return nil }
        return VoiceWord(id: UUID(), spelling: name, heard: alias)
    }

    static func apply(to text: String, words: [VoiceWord]) -> String {
        guard !words.isEmpty, !text.isEmpty else { return text }
        var forms = [String: String]()
        for entry in words {
            for form in [entry.heard, entry.spelling] where !form.isEmpty {
                forms[form.lowercased()] = entry.spelling
            }
        }
        let options = forms.keys.sorted { $0.count > $1.count }.map(NSRegularExpression.escapedPattern(for:)).joined(separator: "|")
        let pattern = #"(?<![\p{L}\p{M}\p{N}_@./+#-])(?:"# + options + #")(?![\p{L}\p{M}\p{N}_@/+#-]|\.[\p{L}\p{N}])"#
        guard !options.isEmpty, let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else { return text }
        let source = text as NSString
        let output = NSMutableString(string: text)
        for hit in regex.matches(in: text, range: NSRange(location: 0, length: source.length)).reversed() {
            if let replacement = forms[source.substring(with: hit.range).lowercased()] {
                output.replaceCharacters(in: hit.range, with: replacement)
            }
        }
        return output as String
    }
}
