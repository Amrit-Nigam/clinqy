import Foundation
import CryptoKit
import PDFKit
import Vision
import ImageIO

/// Coverage is persisted with a reply. Excerpts, OCR text and the document bytes are not.
struct WorkspaceSource: Codable, Equatable, Identifiable {
    let id: Int
    let file: URL
    let fingerprint: String
    let unitCount: Int
    let included: [Int]
    let missing: [Int]
    let recognized: [Int]
    let abridged: Bool
    /// Hashes grouped by page/section. No document text is retained with the chat.
    var passageHashes: [Int: [String]]?

    var isPDF: Bool { file.pathExtension.lowercased() == "pdf" }
    var unit: String { isPDF ? "page" : "section" }
    var coverage: String {
        let noun = unitCount == 1 ? unit : unit + "s"
        let count = "\(included.count) of \(unitCount) \(noun)"
        return abridged ? count + " · excerpts" : count
    }
    var details: String {
        var parts = [isPDF ? "PDF pages" : "Text sections"]
        parts[0] += " included: " + Self.ranges(included)
        if !missing.isEmpty { parts.append("No readable text: " + Self.ranges(missing)) }
        if !recognized.isEmpty { parts.append("Read with OCR: " + Self.ranges(recognized)) }
        return parts.joined(separator: "\n")
    }
    static func ranges(_ numbers: [Int]) -> String {
        var ranges = [String]()
        var start: Int?
        var previous = 0
        for n in numbers {
            if let first = start, n != previous + 1 {
                ranges.append(first == previous ? String(first) : "\(first)–\(previous)")
                start = nil
            }
            if start == nil { start = n }
            previous = n
        }
        if let first = start { ranges.append(first == previous ? String(first) : "\(first)–\(previous)") }
        return ranges.joined(separator: ", ")
    }
}

/// Resolve model locators against the source list of this reply only. A matching location
/// tells us a passage was included. It says nothing about the accuracy of the claim.
struct WorkspaceCitation: Identifiable, Equatable {
    let document: Int
    let unit: String
    let number: Int
    var id: String { "D\(document) \(unit) \(number)" }

    func resolve(in sources: [WorkspaceSource]) -> WorkspaceSource? {
        sources.first { $0.id == document && $0.unit == unit && $0.included.contains(number) }
    }

    static func find(in text: String) -> [Self] {
        var matches = [Self]()
        var seen = Set<String>()
        for match in text.prefix(80_000).lowercased().matches(of: #/\[d([0-9]{1,3})[ \t]+(page|section)[ \t]+([0-9]{1,5})\]/#) {
            guard let document = Int(match.1), let number = Int(match.3) else { continue }
            let item = Self(document: document, unit: String(match.2), number: number)
            if seen.insert(item.id).inserted { matches.append(item) }
            if matches.count >= 100 { break }
        }
        return matches
    }
}

enum WorkspaceDocuments {
    struct Failure: LocalizedError {
        let message: String
        init(_ message: String) { self.message = message }
        var errorDescription: String? { message }
    }
    struct Input {
        var references = ""
        var sources = [WorkspaceSource]()
    }
    private struct Passage {
        let unit: Int
        let text: String
        let score: Int
    }
    private struct Document {
        let file: URL
        let digest: String
        let count: Int
        let passages: [Passage]
        let missing: [Int]
        let recognized: [Int]
        var length: Int { passages.reduce(0) { $0 + $1.text.count } }
    }

    static let budget = 40_000
    private static let byteLimit = 8_000_000
    private static let imageTypes = ["jpg", "jpeg", "png", "heic", "tiff", "tif"]
    private static let ignore = Set("the and with from what are how when can you this that about which for file page pdf document please summarize summary tell give does would could".split(separator: " ").map(String.init))

    /// Share a bounded text budget across files, redistributing unused space from small documents.
    static func collect(_ files: [URL], question: String) throws -> Input {
        guard files.count <= 5 else { throw Failure("Choose up to five documents for a text reply.") }
        let terms = tokens(String(question.prefix(1600))).subtracting(ignore)
        let requested = Set(question.lowercased().matches(of: #/\b(?:pages?|p\.?|section)\s*([0-9]{1,4})\b/#).compactMap { Int($0.1) })
        var ocrBudget = 12
        var documents = [Document]()
        for file in files {
            try Task.checkCancellation()
            documents.append(try read(file, terms: terms, requested: requested, ocrBudget: &ocrBudget))
        }
        var remaining = budget
        var shares = [Int](repeating: 0, count: documents.count)
        for (index, entry) in documents.enumerated().sorted(by: { $0.element.length < $1.element.length }).enumerated() {
            let share = min(entry.element.length, remaining / (documents.count - index))
            shares[entry.offset] = share
            remaining -= share
        }
        var result = Input()
        for (index, doc) in documents.enumerated() {
            let id = index + 1
            let selected = select(doc.passages, limit: shares[index])
            let units = Array(Set(selected.map(\.unit))).sorted()
            let source = WorkspaceSource(id: id, file: doc.file, fingerprint: doc.digest, unitCount: doc.count,
                                         included: units, missing: doc.missing, recognized: doc.recognized.filter(units.contains),
                                         abridged: selected.count != doc.passages.count,
                                         passageHashes: Dictionary(grouping: selected, by: \.unit).mapValues { group in
                                             group.map { digest(Data($0.text.utf8)) }
                                         })
            result.sources.append(source)
            result.references += "\n\nReference D\(id) · \(doc.file.lastPathComponent) · \(source.coverage)\n\(source.details)"
            for part in selected {
                result.references += "\n[D\(id) \(source.unit) \(part.unit)]\n" + part.text
            }
            result.references += "\nEnd of reference D\(id)."
        }
        return result
    }

    /// Include the strongest matches and sample the rest across the entire document, including
    /// the ending. Send passages in their original order so adjacent paragraphs stay coherent.
    private static func select(_ passages: [Passage], limit: Int) -> [Passage] {
        let count = passages.count
        guard count > 0, passages.reduce(0, { $0 + $1.text.count }) > limit else { return passages }
        var remaining = limit
        var chosen = Set<Int>()
        func add(_ i: Int) {
            guard !chosen.contains(i), passages[i].text.count <= remaining else { return }
            chosen.insert(i)
            remaining -= passages[i].text.count
        }
        let ranked = passages.indices.filter { passages[$0].score > 0 }.sorted { i, j in
            let a = passages[i].score, b = passages[j].score
            return a == b ? i < j : a > b
        }
        for index in ranked where remaining > limit / 3 { add(index) }
        add(count - 1)
        add(0)
        let strideCount = max(2, min(count, remaining / 1400 + 2))
        for step in 1..<strideCount { add(step * (count - 1) / strideCount) }
        for index in ranked {
            if index > 0 { add(index - 1) }
            if index + 1 < count { add(index + 1) }
        }
        for i in passages.indices where remaining > 0 { add(i) }
        return chosen.sorted().map { passages[$0] }
    }

    private static func tokens(_ value: String) -> Set<String> {
        let normalized = value.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: .current)
        return Set(normalized.split { !$0.isLetter && !$0.isNumber }.filter { $0.count > 1 || $0.first?.isNumber == true }.map(String.init))
    }

    private static func read(_ file: URL, terms: Set<String>, requested: Set<Int>, ocrBudget: inout Int,
                             checking source: WorkspaceSource? = nil, unit target: Int? = nil) throws -> Document {
        let data = try bytes(file)
        let fingerprint = digest(data)
        if let source, source.fingerprint != fingerprint {
            throw Failure("The original document changed. Attach its new version for a fresh answer.")
        }
        let ext = file.pathExtension.lowercased()
        let pdf: PDFDocument?
        if ext == "pdf" {
            guard let doc = PDFDocument(data: data), !doc.isLocked, doc.pageCount > 0, doc.pageCount <= 300 else {
                throw Failure("Use an unlocked PDF with 1–300 pages.")
            }
            pdf = doc
        } else { pdf = nil }

        var missing = [Int](), recognized = [Int](), passages = [Passage]()
        var extracted = 0
        for index in 0..<(pdf?.pageCount ?? 1) {
            if pdf != nil, let target, index + 1 != target { continue }
            try Task.checkCancellation()
            var value = ""
            if let pdf {
                if let page = pdf.page(at: index) {
                    value = page.string?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                    if value.isEmpty && ocrBudget > 0 {
                        ocrBudget -= 1
                        value = autoreleasepool {
                            let size = CGSize(width: 1600, height: 1600)
                            let image = page.thumbnail(of: size, for: .mediaBox)
                            return recognize(image.cgImage(forProposedRect: nil, context: nil, hints: nil))
                        }
                        if !value.isEmpty { recognized.append(index + 1) }
                    }
                }
                if value.isEmpty { missing.append(index + 1); continue }
            } else if imageTypes.contains(ext) {
                guard let src = CGImageSourceCreateWithData(data as CFData, nil), CGImageSourceGetCount(src) == 1 else {
                    throw Failure("Choose a single-page, readable image.")
                }
                let options = [kCGImageSourceCreateThumbnailFromImageAlways: true,
                               kCGImageSourceCreateThumbnailWithTransform: true,
                               kCGImageSourceThumbnailMaxPixelSize: 2200] as CFDictionary
                value = recognize(CGImageSourceCreateThumbnailAtIndex(src, 0, options))
                if !value.isEmpty { recognized.append(1) }
            } else {
                guard let text = String(data: data, encoding: .utf8), !text.contains("\0") else {
                    throw Failure("Choose a UTF-8 text document, PDF or image with text for Ask or Draft.")
                }
                value = text.trimmingCharacters(in: .whitespacesAndNewlines)
            }
            extracted += value.utf8.count
            guard extracted <= 3_000_000 else { throw Failure("Too much extracted text in \(file.lastPathComponent). Choose a shorter document.") }
            // Avoid splitting ordinary sentences in the middle. Bound pathological long lines too.
            var tail = value[...]
            while !tail.isEmpty {
                try Task.checkCancellation()
                var end = tail.index(tail.startIndex, offsetBy: 1400, limitedBy: tail.endIndex) ?? tail.endIndex
                if end != tail.endIndex, let space = tail[..<end].suffix(240).lastIndex(where: \.isWhitespace) {
                    end = tail.index(after: space)
                }
                let excerpt = String(tail[..<end])
                tail = tail[end...]
                let unit = pdf == nil ? passages.count + 1 : index + 1
                let score = terms.intersection(tokens(excerpt)).count + (requested.contains(unit) ? 1000 : 0)
                passages.append(Passage(unit: unit, text: excerpt, score: score))
            }
        }
        guard !passages.isEmpty else { throw Failure("No readable text in \(file.lastPathComponent). Try pasting the relevant passage.") }
        if imageTypes.contains(ext) { recognized = Array(1...passages.count) }
        return Document(file: file, digest: fingerprint, count: pdf?.pageCount ?? passages.count,
                        passages: passages, missing: missing, recognized: recognized)
    }

    static func excerpts(_ source: WorkspaceSource, number: Int) throws -> [String] {
        guard number > 0, source.included.contains(number), let hashes = source.passageHashes?[number],
              !hashes.isEmpty else { throw Failure("This reply has no passage record for that location.") }
        var budget = source.recognized.contains(number) ? 1 : 0
        let doc = try read(source.file, terms: [], requested: [], ocrBudget: &budget, checking: source, unit: number)
        var found = [String]()
        for part in doc.passages where part.unit == number && found.count < hashes.count {
            if digest(Data(part.text.utf8)) == hashes[found.count] { found.append(Secrets.mask(part.text)) }
        }
        guard found.count == hashes.count else { throw Failure("The reader couldn’t reproduce the original excerpts. Check the file directly.") }
        return found
    }

    static func recognize(_ image: CGImage?, request: VNRecognizeTextRequest = VNRecognizeTextRequest()) -> String {
        guard let image, !Task.isCancelled else { return "" }
        request.recognitionLevel = .accurate
        request.usesLanguageCorrection = true
        request.automaticallyDetectsLanguage = true
        try? VNImageRequestHandler(cgImage: image).perform([request])
        return (request.results ?? []).compactMap { $0.topCandidates(1).first?.string }.joined(separator: "\n")
    }

    private static func digest(_ data: Data) -> String { Data(SHA256.hash(data: data)).base64EncodedString() }

    static func unchanged(_ source: WorkspaceSource) throws -> Bool {
        try digest(bytes(source.file)) == source.fingerprint
    }

    private static func bytes(_ file: URL) throws -> Data {
        guard file.isFileURL else { throw Failure("Choose a local document.") }
        let fd = open(file.path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
        guard fd >= 0 else { throw Failure("Can’t open \(file.lastPathComponent). Choose a local file, without links.") }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_size > 0,
              info.st_size <= byteLimit, let data = try handle.read(upToCount: byteLimit + 1),
              data.count == info.st_size else { throw Failure("Choose a non-empty, regular file of 8 MB or less.") }
        return data
    }
}
