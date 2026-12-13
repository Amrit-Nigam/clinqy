import Foundation
import CoreText
import PDFKit

enum WorkspaceDocumentTests {
    static func run(_ root: URL, check: (Bool, String) -> Void) throws {
        let large = root.appendingPathComponent("sample.md")
        let small = root.appendingPathComponent("guide.txt")
        let link = root.appendingPathComponent("link.txt")
        let repeated = String(repeating: "A paragraph about ordinary things. ", count: 1900)
        try (repeated + "\nCobalt record: 279.\n" + repeated + "Closing credits.").write(to: large, atomically: true, encoding: .utf8)
        try "Important small document.".write(to: small, atomically: true, encoding: .utf8)
        let input = try WorkspaceDocuments.collect([large, small], question: "Where is the cobalt record?")
        check(input.references.contains("Cobalt record: 279") && input.references.contains("Closing credits."), "retrieve a late match and ending")
        check(input.references.contains("[D2 section 1]") && input.references.contains("Important small document."), "keep smaller sources")
        check(input.sources[0].abridged && !input.sources[1].abridged && input.references.count < 43_000, "share excerpt budget")
        check(try WorkspaceDocuments.unchanged(input.sources[0]), "unchanged source")
        let citations = WorkspaceCitation.find(in: "See [D2 section 1], [d2 SECTION 1] [D1 page 3] [D2 section 8] [D99 page 1].")
        check(citations.count == 4, "deduplicate valid locator syntax")
        check(citations.first?.resolve(in: input.sources) == input.sources[1], "locator resolves against its source")
        check(citations.dropFirst().allSatisfy { $0.resolve(in: input.sources) == nil }, "reject wrong type, out of range and phantom source")
        check(try WorkspaceDocuments.excerpts(input.sources[1], number: 1) == ["Important small document."], "reconstruct local excerpt")
        let firstSection = input.sources[0].included[0]
        check((try? WorkspaceDocuments.excerpts(input.sources[0], number: 0)) == nil, "reject unprovided section")
        var tampered = input.sources[1]
        tampered.passageHashes = [1: ["wrong"]]
        check((try? WorkspaceDocuments.excerpts(tampered, number: 1)) == nil, "reject stale passage fingerprint")
        try "different".write(to: large, atomically: true, encoding: .utf8)
        check(try !WorkspaceDocuments.unchanged(input.sources[0]), "changed source")
        check((try? WorkspaceDocuments.excerpts(input.sources[0], number: firstSection)) == nil, "do not show replaced passage")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: small)
        check((try? WorkspaceDocuments.collect([link], question: "")) == nil, "refuse linked attachments")
        check((try? WorkspaceDocuments.collect(Array(repeating: small, count: 6), question: "")) == nil, "attachment limit")
        check(WorkspaceSource.ranges([1, 2, 3, 6, 8, 9, 13]) == "1–3, 6, 8–9, 13", "page list compression")
        let pdf = root.appendingPathComponent("notes.pdf")
        var bounds = CGRect(x: 0, y: 0, width: 612, height: 792)
        let ctx = CGContext(pdf as CFURL, mediaBox: &bounds, nil)!
        let font = CTFontCreateWithName("Helvetica" as CFString, 10, nil)
        for page in 1...48 {
            ctx.beginPDFPage(nil)
            for n in 0..<38 {
                let text = page == 48 && n == 37 ? "The last confirmation is Juniper 991." : "Studio planning notes from project group on page \(page), item \(n)."
                let value = NSAttributedString(string: text, attributes: [.font: font])
                ctx.textPosition = CGPoint(x: 45, y: 740 - (n * 18))
                CTLineDraw(CTLineCreateWithAttributedString(value), ctx)
            }
            ctx.endPDFPage()
        }
        ctx.closePDF()
        let pages = try WorkspaceDocuments.collect([pdf], question: "Which confirmation is on the last page?")
        check(pages.references.contains("[D1 page 48]") && pages.references.contains("Juniper 991"), "search final PDF page")
        check(pages.sources[0].unitCount == 48 && pages.sources[0].included.last == 48 && pages.sources[0].abridged, "record actual PDF coverage")
        let target = try WorkspaceDocuments.collect([pdf], question: "Summarize page 27")
        check(target.references.contains("[D1 page 27]"), "explicit page request")
        let lastPage = try WorkspaceDocuments.excerpts(pages.sources[0], number: 48)
        check(lastPage.joined().contains("Juniper 991"), "reader opens the specific cited page")
        check(lastPage.allSatisfy { pages.references.contains($0) }, "show only original passages")
        let encoded = try JSONEncoder().encode(pages.sources)
        check(!String(decoding: encoded, as: UTF8.self).contains("Juniper"), "source metadata excludes document text")
    }
}
