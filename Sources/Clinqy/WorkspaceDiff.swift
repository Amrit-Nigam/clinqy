import Foundation

/// A read-only edit comparison. Filtering out additions reconstructs the original, and filtering
/// out removals reconstructs the edit, including their exact Unicode and whitespace.
struct WorkspaceDiff {
    struct Segment: Equatable {
        enum Kind { case same, removed, added }
        let kind: Kind
        let text: String

        static func == (left: Self, right: Self) -> Bool {
            left.kind == right.kind && left.text.utf8.elementsEqual(right.text.utf8)
        }
    }

    let segments: [Segment]
    let isCoarse: Bool
    var changed: Bool { segments.contains { $0.kind != .same } }

    init(original: String, edited: String) {
        if original.utf8.elementsEqual(edited.utf8) {
            segments = original.isEmpty ? [] : [Segment(kind: .same, text: original)]
            isCoarse = false
        } else if original.isEmpty || edited.isEmpty {
            segments = original.isEmpty
                ? [Segment(kind: .added, text: edited)]
                : [Segment(kind: .removed, text: original)]
            isCoarse = false
        } else if let detailed = Self.detailed(original, edited) {
            segments = detailed
            isCoarse = false
        } else {
            segments = Self.blocks(original, edited)
            isCoarse = true
        }
    }

    private static let byteLimit = 64 * 1024
    private static let tokenLimit = 2_048
    private static let matrixLimit = 180_000

    private struct Token {
        let identity: Int
        let weight: UInt16
        let text: Substring
    }

    private enum TokenKind {
        case word, space, standalone

        init(_ character: Character) {
            if character.isLetter || character.isNumber {
                self = .word
            } else if character.isWhitespace && !character.isNewline {
                self = .space
            } else {
                self = .standalone
            }
        }
    }

    private static func tokens(_ text: String, identities: inout [Data: Int]) -> [Token]? {
        var result: [Token] = []
        var end = text.startIndex
        while end < text.endIndex {
            guard result.count < tokenLimit else { return nil }
            let start = end
            let kind = TokenKind(text[start])
            text.formIndex(after: &end)
            if kind != .standalone {
                while end < text.endIndex, TokenKind(text[end]) == kind {
                    text.formIndex(after: &end)
                }
            }
            let part = text[start..<end]
            // Swift String equality treats canonically equivalent spellings as equal.
            // Byte-keyed identities keep reconstruction exact and comparisons in the matrix constant time.
            let bytes = Data(part.utf8)
            let identity = identities[bytes] ?? identities.count
            identities[bytes] = identity
            result.append(Token(identity: identity, weight: kind == .word ? 8 : kind == .space ? 1 : 2, text: part))
        }
        return result
    }

    private static func detailed(_ original: String, _ edited: String) -> [Segment]? {
        guard original.utf8.count <= byteLimit, edited.utf8.count <= byteLimit else { return nil }
        var identities: [Data: Int] = [:]
        guard let old = tokens(original, identities: &identities),
              let new = tokens(edited, identities: &identities) else { return nil }
        var prefix = 0
        while prefix < min(old.count, new.count), old[prefix].identity == new[prefix].identity { prefix += 1 }
        var oldEnd = old.count
        var newEnd = new.count
        while oldEnd > prefix, newEnd > prefix, old[oldEnd - 1].identity == new[newEnd - 1].identity {
            oldEnd -= 1
            newEnd -= 1
        }
        let oldLength = oldEnd - prefix
        let newLength = newEnd - prefix
        let columns = newLength + 1
        let cells = (oldLength + 1) * columns
        guard cells <= matrixLimit else { return nil }

        // Favor meaningful word matches over shared spaces when wording changes.
        // At most 2,048 tokens, each worth at most eight, fit in UInt16.
        var lengths = [UInt16](repeating: 0, count: cells)
        for i in (0..<oldLength).reversed() {
            for j in (0..<newLength).reversed() {
                let cell = i * columns + j
                if old[prefix + i].identity == new[prefix + j].identity {
                    lengths[cell] = lengths[cell + columns + 1] + old[prefix + i].weight
                } else {
                    lengths[cell] = max(lengths[cell + columns], lengths[cell + 1])
                }
            }
        }

        var builder = Segments()
        for token in old.prefix(prefix) { builder.append(.same, token.text) }
        var i = 0
        var j = 0
        while i < oldLength || j < newLength {
            if i < oldLength, j < newLength, old[prefix + i].identity == new[prefix + j].identity {
                builder.append(.same, old[prefix + i].text)
                i += 1
                j += 1
            } else if i < oldLength, j == newLength || lengths[(i + 1) * columns + j] >= lengths[i * columns + j + 1] {
                builder.append(.removed, old[prefix + i].text)
                i += 1
            } else {
                builder.append(.added, new[prefix + j].text)
                j += 1
            }
        }
        for token in old[oldEnd...] { builder.append(.same, token.text) }
        return builder.finish()
    }

    private static func blocks(_ original: String, _ edited: String) -> [Segment] {
        var oldStart = original.startIndex
        var newStart = edited.startIndex
        while oldStart < original.endIndex, newStart < edited.endIndex,
              original[oldStart].unicodeScalars.elementsEqual(edited[newStart].unicodeScalars) {
            original.formIndex(after: &oldStart)
            edited.formIndex(after: &newStart)
        }
        var oldEnd = original.endIndex
        var newEnd = edited.endIndex
        while oldEnd > oldStart, newEnd > newStart {
            let left = original.index(before: oldEnd)
            let right = edited.index(before: newEnd)
            guard original[left].unicodeScalars.elementsEqual(edited[right].unicodeScalars) else { break }
            oldEnd = left
            newEnd = right
        }

        var builder = Segments()
        builder.append(.same, original[..<oldStart])
        builder.append(.removed, original[oldStart..<oldEnd])
        builder.append(.added, edited[newStart..<newEnd])
        builder.append(.same, original[oldEnd...])
        return builder.finish()
    }

    private struct Segments {
        private var result: [Segment] = []
        private var kind = Segment.Kind.same
        private var text = ""

        mutating func append(_ next: Segment.Kind, _ part: Substring) {
            guard !part.isEmpty else { return }
            if next != kind {
                flush()
                kind = next
            }
            text.append(contentsOf: part)
        }

        mutating func finish() -> [Segment] {
            flush()
            return result
        }

        private mutating func flush() {
            guard !text.isEmpty else { return }
            result.append(Segment(kind: kind, text: text))
            text = ""
        }
    }
}
