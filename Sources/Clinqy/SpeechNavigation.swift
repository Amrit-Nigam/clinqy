import Foundation
import NaturalLanguage

/// The speech delegate reports positions in UTF-16. Keep a single set of offsets
/// into the cleaned reply, even after restarting speech partway through it.
struct SpeechNavigation {
    let text: String
    private let offsets: [Int]
    var length: Int { text.utf16.count }
    var count: Int { offsets.count }

    init(_ text: String) {
        self.text = text
        var starts: [Int] = text.isEmpty ? [] : [0]
        let tokenizer = NLTokenizer(unit: .sentence)
        tokenizer.string = text
        tokenizer.enumerateTokens(in: text.startIndex..<text.endIndex) { range, _ in
            let offset = range.lowerBound.utf16Offset(in: text)
            if offset > (starts.last ?? 0), offset < text.utf16.count { starts.append(offset) }
            return true
        }
        offsets = starts
    }

    func sentence(at position: Int) -> Int {
        guard !offsets.isEmpty else { return 0 }
        var lower = 0, upper = offsets.count
        while lower + 1 < upper {
            let midpoint = (lower + upper) / 2
            if offsets[midpoint] <= position { lower = midpoint }
            else { upper = midpoint }
        }
        return lower
    }

    func remainder(from sentence: Int) -> (offset: Int, text: String)? {
        guard offsets.indices.contains(sentence) else { return nil }
        let offset = offsets[sentence]
        let start = String.Index(utf16Offset: offset, in: text)
        return (offset, String(text[start...]))
    }
}
