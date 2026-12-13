import Foundation

/// Only the selected account's transport adds credentials. The model never chooses a host or HTTP method.
enum GoogleConnectionTools {
    private enum Operation: String, CaseIterable {
        case search = "gmail_search", message = "gmail_read", drive = "drive_list", sheet = "sheets_read"

        var spec: (description: String, required: [String], optional: [String]) {
            switch self {
            case .search: return ("Find Gmail message IDs by Gmail search query. Use gmail_read for the contents.", ["query"], ["cursor"])
            case .message: return ("Read one Gmail message by ID, including its plain text where available.", ["id"], [])
            case .drive: return ("List Drive files by recent modification, with an optional Drive API q filter.", [], ["query", "cursor"])
            case .sheet: return ("Read formatted cells by spreadsheet ID and a small A1 range, e.g. Sheet1!A1:D12.", ["id", "range"], [])
            }
        }
    }

    static let definitions: [[String: Any]] = Operation.allCases.map { op in
        let spec = op.spec
        let fields = Dictionary(uniqueKeysWithValues: (spec.required + spec.optional).map { ($0, ["type": "string"]) })
        return ["tool": op.rawValue, "description": spec.description,
                "inputSchema": ["type": "object", "properties": fields, "required": spec.required, "additionalProperties": false]]
    }

    static func request(tool: String, arguments: [String: Any]) throws -> URLRequest {
        let invalid = ConnectionError.settings("Use the Google tool’s listed arguments, file or message ID, and a valid range.")
        guard let op = Operation(rawValue: tool), let args = arguments as? [String: String],
              Set(args.keys).isSubset(of: op.spec.required + op.spec.optional),
              op.spec.required.allSatisfy({ args[$0] != nil }),
              args.values.allSatisfy({ !$0.isEmpty && $0.utf8.count <= 2048 && $0.rangeOfCharacter(from: .controlCharacters) == nil }) else {
            throw invalid
        }
        let id = args["id"] ?? ""
        if args["id"] != nil, id.range(of: #"^[A-Za-z0-9_-]{1,256}$"#, options: .regularExpression) == nil { throw invalid }
        var url = URLComponents()
        url.scheme = "https"
        var query: [URLQueryItem] = []
        if let filter = args["query"] { query.append(.init(name: "q", value: filter)) }
        if let cursor = args["cursor"] { query.append(.init(name: "pageToken", value: cursor)) }
        switch op {
        case .search, .message:
            url.host = "gmail.googleapis.com"
            url.path = "/gmail/v1/users/me/messages"
            if op == .search {
                query.append(.init(name: "maxResults", value: "20"))
            } else {
                url.path += "/" + id
                query.append(.init(name: "format", value: "full"))
            }
        case .drive:
            url.host = "www.googleapis.com"
            url.path = "/drive/v3/files"
            query.append(.init(name: "pageSize", value: "25"))
            query.append(.init(name: "orderBy", value: "modifiedTime desc,name"))
            query.append(.init(name: "fields", value: "nextPageToken,files(id,name,mimeType,modifiedTime,webViewLink)"))
        case .sheet:
            guard let range = args["range"], range.utf8.count <= 256,
                  !range.contains("/"), !range.contains("\\"), range != ".", range != ".." else { throw invalid }
            url.host = "sheets.googleapis.com"
            url.path = "/v4/spreadsheets/\(id)/values/\(range)"
            query.append(.init(name: "valueRenderOption", value: "FORMATTED_VALUE"))
        }
        url.queryItems = query
        url.percentEncodedQuery = url.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        guard let destination = url.url else { throw invalid }
        var request = URLRequest(url: destination)
        request.httpMethod = "GET"
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        return request
    }

    static func output(tool: String, arguments: [String: Any], response: [String: Any]) throws -> [String: Any] {
        guard let op = Operation(rawValue: tool), response["error"] == nil else { throw ConnectionError.invalidResponse }
        switch op {
        case .search, .drive, .sheet:
            let key = op == .search ? "messages" : op == .drive ? "files" : "values"
            guard response[key] == nil || response[key] is [Any] else { throw ConnectionError.invalidResponse }
            var result = [key: response[key] ?? []]
            for field in ["nextPageToken", "range"] where response[field] is String { result[field] = response[field] }
            return result
        case .message:
            guard let payload = response["payload"] as? [String: Any], let id = response["id"] as? String,
                  id == arguments["id"] as? String else {
                throw ConnectionError.invalidResponse
            }
            var result: [String: Any] = ["id": id]
            for header in payload["headers"] as? [[String: Any]] ?? [] {
                if let key = (header["name"] as? String)?.lowercased(), ["subject", "from", "to", "date"].contains(key),
                   let value = header["value"] as? String {
                    let bounded = String(value.unicodeScalars.prefix(256))
                    result[key] = bounded
                    if bounded != value { result["headersTruncated"] = true }
                }
            }
            let text = plainText(payload, depth: 0)
            let value = text ?? (response["snippet"] as? String ?? "No readable plain text.")
            let field = text == nil ? "snippet" : "text"
            let scalars = value.unicodeScalars
            let fullCount = scalars.count
            var count = min(fullCount, 9_000)
            // Leave room for redaction and JSON escaping before the result reaches the model.
            while true {
                result[field] = String(scalars.prefix(count))
                result[field + "Truncated"] = count < fullCount ? true : nil
                if try JSONSerialization.data(withJSONObject: result).count <= 10_000 || count == 0 { break }
                count /= 2
            }
            return result
        }
    }

    private static func plainText(_ part: [String: Any], depth: Int) -> String? {
        guard depth < 10, (part["filename"] as? String ?? "").isEmpty else { return nil }
        if part["mimeType"] as? String == "text/plain", let body = part["body"] as? [String: Any],
           let encoded = body["data"] as? String {
            var raw = encoded.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
            raw += String(repeating: "=", count: (4 - raw.utf8.count % 4) % 4)
            if let data = Data(base64Encoded: raw) { return String(data: data, encoding: .utf8) }
        }
        for child in part["parts"] as? [[String: Any]] ?? [] {
            if let text = plainText(child, depth: depth + 1) { return text }
        }
        return nil
    }
}
