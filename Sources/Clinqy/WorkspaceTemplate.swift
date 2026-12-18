import Foundation

struct WorkspaceTemplate {
    static let limit = 20_000

    enum Failure: LocalizedError, Equatable {
        case empty, malformed, oversize, credentials, missing(String)

        var errorDescription: String? {
            switch self {
            case .empty: return "The request is empty."
            case .malformed: return "Use matching {{field name}} markers. Start each name with a letter and use up to 40 letters, numbers, spaces, underscores or hyphens."
            case .oversize: return "Keep the request under 20,000 characters."
            case .credentials: return "Remove passwords and access keys before using this request."
            case .missing(let field): return "Enter a value for \(field)."
            }
        }
    }

    struct Preview: Equatable {
        let text: String?
        let issue: Failure?
    }

    private enum Part {
        case literal(String)
        case field(String)
    }

    private static let delimiter = try! NSRegularExpression(pattern: #"\{\{|\}\}"#)
    private let parts: [Part]
    let fields: [String]

    init(_ source: String) throws {
        guard source.utf16.count <= Self.limit else { throw Failure.oversize }
        guard !source.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw Failure.empty }
        guard Secrets.mask(source) == source else { throw Failure.credentials }

        var chunks: [Part] = []
        var names: [String] = []
        var seen = Set<String>()
        var literalStart = source.startIndex
        var open: Range<String.Index>?
        for match in Self.delimiter.matches(in: source, range: NSRange(source.startIndex..., in: source)) {
            guard let range = Range(match.range, in: source) else { throw Failure.malformed }
            if source[range] == "{{" {
                guard open == nil else { throw Failure.malformed }
                chunks.append(.literal(String(source[literalStart..<range.lowerBound])))
                open = range
            } else {
                guard let opening = open else { throw Failure.malformed }
                let name = source[opening.upperBound..<range.lowerBound].trimmingCharacters(in: .whitespaces)
                guard name.first?.isLetter == true, name.count <= 40,
                      name.allSatisfy({ $0.isLetter || $0.isNumber || " _-".contains($0) }) else { throw Failure.malformed }
                chunks.append(.field(name))
                if seen.insert(name).inserted { names.append(name) }
                literalStart = range.upperBound
                open = nil
            }
        }
        guard open == nil else { throw Failure.malformed }
        chunks.append(.literal(String(source[literalStart...])))
        parts = chunks
        fields = names
    }

    func preview(values: [String: String]) -> Preview {
        var text = ""
        var remaining = Self.limit
        var missing: Failure?
        for part in parts {
            let piece: String
            switch part {
            case .literal(let literal): piece = literal
            case .field(let name):
                if let value = values[name], !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    guard value.utf16.count <= remaining else { return .init(text: nil, issue: .oversize) }
                    guard Secrets.mask(value) == value else { return .init(text: nil, issue: .credentials) }
                    piece = value
                } else {
                    if missing == nil { missing = .missing(name) }
                    piece = "{{\(name)}}"
                }
            }
            let count = piece.utf16.count
            guard count <= remaining else { return .init(text: nil, issue: .oversize) }
            remaining -= count
            text += piece
        }
        guard Secrets.mask(text) == text else { return .init(text: nil, issue: .credentials) }
        return .init(text: text, issue: missing)
    }
}
