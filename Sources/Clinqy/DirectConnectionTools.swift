import Foundation
import CoreFoundation

enum DirectConnectionTools {
    private enum Operation: String {
        case slack_channels, slack_history, slack_post, notion_search, notion_blocks, notion_append

        var service: ConnectedService { rawValue.hasPrefix("slack_") ? .slack : .notion }
        var writes: Bool { self == .slack_post || self == .notion_append }

        var definition: [String: Any] {
            switch self {
            case .slack_channels: return tool("List Slack channels visible to the connected account.", properties: [
                "limit": integer(25), "cursor": string
            ])
            case .slack_history: return tool("Read recent messages from a Slack channel ID.", properties: [
                "channel": string, "limit": integer(15), "cursor": string
            ], required: ["channel"])
            case .slack_post: return tool("Post plain text to a Slack conversation ID.", properties: [
                "channel": string, "text": string
            ], required: ["channel", "text"])
            case .notion_search: return tool("Search for connected Notion pages by title.", properties: [
                "query": string, "limit": integer(25), "cursor": string
            ], required: ["query"])
            case .notion_blocks: return tool("Read child blocks for a Notion page or block UUID.", properties: [
                "block": string, "limit": integer(25), "cursor": string
            ], required: ["block"])
            case .notion_append: return tool("Append one plain-text paragraph to a Notion page or block UUID.", properties: [
                "block": string, "text": string
            ], required: ["block", "text"])
            }
        }

        private var string: [String: String] { ["type": "string"] }
        private func integer(_ maximum: Int) -> [String: Any] { ["type": "integer", "minimum": 1, "maximum": maximum] }
        private func tool(_ description: String, properties: [String: Any], required: [String] = []) -> [String: Any] {
            ["tool": rawValue, "description": description,
             "inputSchema": ["type": "object", "properties": properties, "required": required, "additionalProperties": false]]
        }
    }

    static func definitions(for service: ConnectedService) -> [[String: Any]] {
        switch service {
        case .slack: return [Operation.slack_channels, .slack_history, .slack_post].map(\.definition)
        case .notion: return [Operation.notion_search, .notion_blocks, .notion_append].map(\.definition)
        case .google: return GoogleConnectionTools.definitions
        }
    }

    static func definitions(for account: ConnectedAccount) -> [[String: Any]] {
        definitions(for: account.service).filter { tool in
            guard let name = tool["tool"] as? String else { return false }
            return account.allows(write: writes(name))
        }
    }

    static func request(for account: ConnectedAccount, tool: String, arguments: [String: Any]) throws -> URLRequest {
        guard account.allows(write: writes(tool)) else {
            throw ConnectionError.settings("Direct access is restricted for this account. Review it in Connections. Do not retry through another route.")
        }
        return try request(for: account.service, tool: tool, arguments: arguments)
    }

    static func writes(_ name: String) -> Bool { Operation(rawValue: name)?.writes == true }

    static func request(for service: ConnectedService, tool name: String, arguments: [String: Any]) throws -> URLRequest {
        if service == .google { return try GoogleConnectionTools.request(tool: name, arguments: arguments) }
        guard let operation = Operation(rawValue: name), operation.service == service,
              let schema = operation.definition["inputSchema"] as? [String: Any],
              let properties = schema["properties"] as? [String: Any],
              Set(arguments.keys).isSubset(of: Set(properties.keys)),
              (schema["required"] as? [String] ?? []).allSatisfy({ arguments[$0] != nil })
        else { throw ConnectionError.settings("Use a listed tool and its documented arguments for this account.") }
        let channel = try value("channel", in: arguments, max: 32)
        if let channel, channel.range(of: #"^[CGD][A-Z0-9]{2,31}$"#, options: .regularExpression) == nil {
            throw ConnectionError.settings("Use a Slack conversation ID from the selected account.")
        }
        let blockID: UUID?
        if let block = try value("block", in: arguments, max: 36) {
            guard let uuid = UUID(uuidString: block) else { throw ConnectionError.settings("Use a Notion page or block UUID.") }
            blockID = uuid
        } else { blockID = nil }
        let limit = try limit(in: arguments, maximum: operation == .slack_history ? 15 : 25)
        let cursor = try value("cursor", in: arguments, max: 1024)
        let text = try value("text", in: arguments, max: operation == .notion_append ? 2000 : 3000)
        let queryText = try value("query", in: arguments, max: 500)
        var path: String
        var query: [URLQueryItem] = []
        var json: [String: Any]?
        var verb = "GET"
        switch operation {
        case .slack_channels, .slack_history:
            path = operation == .slack_channels ? "/api/conversations.list" : "/api/conversations.history"
            query = [.init(name: "limit", value: String(limit))]
            if let channel { query.append(.init(name: "channel", value: channel)) }
            if let cursor { query.append(.init(name: "cursor", value: cursor)) }
            if operation == .slack_channels {
                query.append(.init(name: "types", value: "public_channel,private_channel"))
                query.append(.init(name: "exclude_archived", value: "true"))
            }
        case .slack_post:
            guard let channel, let text else { throw ConnectionError.settings("Slack posting needs a conversation ID and text.") }
            path = "/api/chat.postMessage"
            verb = "POST"
            json = ["channel": channel, "text": text, "mrkdwn": false, "unfurl_links": false, "unfurl_media": false]
        case .notion_search:
            guard let queryText else { throw ConnectionError.settings("Notion search needs a page title query.") }
            path = "/v1/search"
            verb = "POST"
            json = ["query": queryText, "page_size": limit, "filter": ["property": "object", "value": "page"]]
            if let cursor { json?["start_cursor"] = cursor }
        case .notion_blocks, .notion_append:
            guard let blockID else { throw ConnectionError.settings("Notion needs a page or block UUID.") }
            path = "/v1/blocks/\(blockID.uuidString.lowercased())/children"
            if operation == .notion_blocks {
                query = [.init(name: "page_size", value: String(limit))]
                if let cursor { query.append(.init(name: "start_cursor", value: cursor)) }
            } else {
                guard let text else { throw ConnectionError.settings("Notion needs paragraph text.") }
                verb = "PATCH"
                json = ["children": [["object": "block", "type": "paragraph",
                                      "paragraph": ["rich_text": [["type": "text", "text": ["content": text]]]]]]]
            }
        }
        var components = URLComponents()
        components.scheme = "https"
        components.host = service == .slack ? "slack.com" : "api.notion.com"
        components.path = path
        if !query.isEmpty {
            components.queryItems = query
            components.percentEncodedQuery = components.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        }
        guard let url = components.url else { throw ConnectionError.invalidResponse }
        var request = URLRequest(url: url)
        request.httpMethod = verb
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if service == .notion { request.setValue("2025-09-03", forHTTPHeaderField: "Notion-Version") }
        if let json {
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try ConnectionJSON.encode(json)
        }
        return request
    }

    static func output(for service: ConnectedService, tool name: String, arguments: [String: Any],
                       response: [String: Any]) throws -> [String: Any] {
        if service == .google { return try GoogleConnectionTools.output(tool: name, arguments: arguments, response: response) }
        guard let operation = Operation(rawValue: name), operation.service == service else { throw ConnectionError.invalidResponse }
        if service == .slack, ConnectionJSON.boolean(response["ok"]) != true {
            guard ConnectionJSON.boolean(response["ok"]) == false else { throw ConnectionError.invalidResponse }
            let knownErrors = ["invalid_auth", "token_revoked", "not_authed", "missing_scope", "not_in_channel",
                               "channel_not_found", "is_archived", "restricted_action", "no_permission", "msg_too_long"]
            let code = response["error"] as? String ?? ""
            if knownErrors.contains(code) { throw ConnectionError.applicationRejected(code) }
            throw ConnectionError.invalidResponse
        }
        switch operation {
        case .slack_post:
            guard let channel = response["channel"] as? String, channel == arguments["channel"] as? String,
                  let receipt = response["ts"] as? String, !receipt.isEmpty else { throw ConnectionError.invalidResponse }
            return ["channel": channel, "timestamp": receipt]
        case .slack_channels:
            return try slackList(response, key: "channels", fields: ["id", "name", "is_private", "is_member"])
        case .slack_history:
            return try slackList(response, key: "messages", fields: ["ts", "user", "text", "thread_ts"])
        case .notion_search:
            guard let rows = response["results"] as? [[String: Any]] else { throw ConnectionError.invalidResponse }
            var result: [String: Any] = ["pages": rows.map { row -> [String: Any] in
                var item = row.filter { ["id", "url"].contains($0.key) }
                let properties = row["properties"] as? [String: [String: Any]] ?? [:]
                if let title = properties.values.first(where: { $0["type"] as? String == "title" }) {
                    item["title"] = richText(title["title"])
                }
                return item
            }]
            result["nextCursor"] = response["next_cursor"] as? String
            return result
        case .notion_blocks, .notion_append:
            guard let rows = response["results"] as? [[String: Any]] else { throw ConnectionError.invalidResponse }
            let blocks = rows.map { row -> [String: Any] in
                var block = row.filter { ["id", "type", "has_children"].contains($0.key) }
                if let type = row["type"] as? String, let content = row[type] as? [String: Any] {
                    block["text"] = type == "child_page" ? content["title"] as? String : richText(content["rich_text"])
                }
                return block
            }
            if operation == .notion_append {
                guard blocks.count == 1, let id = blocks[0]["id"] as? String, UUID(uuidString: id) != nil,
                      blocks[0]["text"] as? String == arguments["text"] as? String
                else { throw ConnectionError.invalidResponse }
                if let parent = rows[0]["parent"] {
                    guard let details = parent as? [String: Any], let type = details["type"] as? String,
                          ["block_id", "page_id"].contains(type), let target = details[type] as? String,
                          let expected = arguments["block"] as? String, let targetID = UUID(uuidString: target),
                          targetID == UUID(uuidString: expected) else { throw ConnectionError.invalidResponse }
                }
                return ["appendedBlock": id, "parent": arguments["block"] ?? ""]
            }
            var result: [String: Any] = ["blocks": blocks]
            result["nextCursor"] = response["next_cursor"] as? String
            return result
        }
    }

    private static func value(_ key: String, in arguments: [String: Any], max: Int) throws -> String? {
        guard let raw = arguments[key] else { return nil }
        guard let text = raw as? String, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              text.utf8.count <= max else { throw ConnectionError.settings("Invalid \(key) argument.") }
        return text
    }

    private static func limit(in arguments: [String: Any], maximum: Int) throws -> Int {
        guard let raw = arguments["limit"] else { return min(10, maximum) }
        guard let number = raw as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
              number.doubleValue == Double(number.intValue), (1...maximum).contains(number.intValue) else {
            throw ConnectionError.settings("Limit must be an integer from 1 to \(maximum).")
        }
        return number.intValue
    }

    private static func slackList(_ response: [String: Any], key: String, fields: Set<String>) throws -> [String: Any] {
        guard let rows = response[key] as? [[String: Any]] else { throw ConnectionError.invalidResponse }
        var result: [String: Any] = [key: rows.map { $0.filter { fields.contains($0.key) } }]
        if let metadata = response["response_metadata"] as? [String: Any],
           let cursor = metadata["next_cursor"] as? String, !cursor.isEmpty { result["nextCursor"] = cursor }
        return result
    }

    private static func richText(_ value: Any?) -> String {
        (value as? [[String: Any]] ?? []).compactMap {
            $0["plain_text"] as? String ?? ($0["text"] as? [String: Any])?["content"] as? String
        }.joined()
    }
}
