import Foundation

struct WorkspaceDiffTests {
    static func run(_ check: (Bool, String) -> Void) {
        func verify(_ original: String, _ edited: String, label: String) -> WorkspaceDiff {
            let diff = WorkspaceDiff(original: original, edited: edited)
            let reconstructedOriginal = diff.segments.filter { $0.kind != .added }.map(\.text).joined()
            let reconstructedEdit = diff.segments.filter { $0.kind != .removed }.map(\.text).joined()
            check(reconstructedOriginal.utf8.elementsEqual(original.utf8), label + " reconstructs the exact original")
            check(reconstructedEdit.utf8.elementsEqual(edited.utf8), label + " reconstructs the exact edit")
            check(diff.changed != original.utf8.elementsEqual(edited.utf8), label + " detects exact changes")
            check(diff.segments.allSatisfy { !$0.text.isEmpty }, label + " omits empty segments")
            check(zip(diff.segments, diff.segments.dropFirst()).allSatisfy { $0.kind != $1.kind },
                  label + " combines adjacent segments of the same kind")
            return diff
        }

        let disjoint = verify("First red. Keep this unchanged.\nLast cold.",
                              "First blue. Keep this unchanged.\nLast warm.", label: "disjoint edits")
        check(disjoint.segments.filter { $0.kind == .removed }.map(\.text) == ["red", "cold"],
              "disjoint changes retain their removed words")
        check(disjoint.segments.filter { $0.kind == .added }.map(\.text) == ["blue", "warm"],
              "disjoint changes retain their added words")
        check(disjoint.segments.contains { $0.kind == .same && $0.text.contains("Keep this unchanged.") },
              "disjoint edits retain the intervening text")

        let repeated = verify("go go stop go", "go wait go stop", label: "repeated words")
        check(repeated.segments.filter { $0.kind == .same }.map(\.text).joined().contains("go stop"),
              "repeated words keep the longer shared run")

        let punctuation = verify("Hi, 👩🏽‍💻!\r\nCafe\u{301}\t  ready.",
                                 "Hi; 👩🏽‍💻?\nCafé\tready.", label: "punctuation, line endings and emoji")
        check(punctuation.segments.contains { $0.kind == .same && $0.text.contains("👩🏽‍💻") },
              "the whole emoji stays together")
        check(punctuation.segments.contains { $0.kind == .removed && $0.text.contains("\r\n") },
              "a changed CRLF stays exact")
        let equivalent = verify("é", "e\u{301}", label: "canonically equivalent spellings")
        check(equivalent.segments.map(\.kind) == [.removed, .added], "Unicode normalization is still a byte change")

        let fixedEdges = String(repeating: "keep ", count: 350)
        let trimmed = verify(fixedEdges + "old " + fixedEdges, fixedEdges + "new " + fixedEdges,
                             label: "long common edges")
        check(!trimmed.isCoarse && trimmed.segments.filter { $0.kind == .added }.map(\.text) == ["new"],
              "trim common tokens before applying the matrix budget")

        let matrix = verify("Before\n" + String(repeating: "red ", count: 320) + "\nAfter",
                            "Before\n" + String(repeating: "blue ", count: 320) + "\nAfter",
                            label: "large token matrix")
        check(matrix.isCoarse && matrix.segments.map(\.kind) == [.same, .removed, .added, .same],
              "large middles show two whole blocks and preserve common edges")
        let large = verify("before " + String(repeating: "a", count: 70_000) + " end 👋",
                           "before " + String(repeating: "b", count: 70_000) + " end 👋",
                           label: "large byte input")
        check(large.isCoarse && large.segments.first?.text == "before " && large.segments.last?.text == " end 👋",
              "the byte limit preserves exact shared edge text")
        let manyTokens = String(repeating: "!?", count: 1_100)
        let tokenLimit = verify(manyTokens + "a", manyTokens + "b", label: "long punctuation sequence")
        check(tokenLimit.isCoarse && tokenLimit.segments.first?.text == manyTokens, "the token limit uses the common block path")

        let empty = verify("", "", label: "empty text")
        check(!empty.changed && empty.segments.isEmpty, "empty text has no segments")
        _ = verify("", "\nadded 👋\t", label: "pure insertion")
        _ = verify("deleted\r\n", "", label: "pure deletion")
        _ = verify("Same.\r\n 👍🏽", "Same.\r\n 👍🏽", label: "unchanged text")
    }
}
