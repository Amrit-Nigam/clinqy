import Foundation
import CoreFoundation

enum ConnectionJSON {
    static func encode(_ object: [String: Any], pretty: Bool = false) throws -> Data {
        try JSONSerialization.data(withJSONObject: object, options: pretty ? [.sortedKeys, .prettyPrinted] : [.sortedKeys])
    }

    static func object(_ data: Data) throws -> [String: Any] {
        guard let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            throw ConnectionError.invalidResponse
        }
        return object
    }

    static func string(_ object: [String: Any], pretty: Bool = false) throws -> String {
        String(decoding: try encode(object, pretty: pretty), as: UTF8.self)
    }

    static func boolean(_ value: Any?) -> Bool? {
        guard let number = value as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() else { return nil }
        return number.boolValue
    }

    static func redacted(_ object: [String: Any], secrets: [String]) -> [String: Any] {
        func redactText(_ value: String) -> String {
            secrets.reduce(Secrets.mask(value)) { text, secret in
                secret.isEmpty ? text : text.replacingOccurrences(of: secret, with: "[redacted]")
            }
        }
        func scrub(_ value: Any, depth: Int) -> Any {
            if depth > 24 { return "[nested content omitted]" }
            if let object = value as? [String: Any] {
                var result: [String: Any] = [:]
                for (key, item) in object {
                    let normalized = key.lowercased().filter(\.isLetter)
                    result[redactText(key)] = [
                        "authorization", "cookie", "setcookie", "password", "passwd", "accesstoken", "refreshtoken",
                        "secret", "apikey", "clientsecret", "token", "privatekey", "sessionid"
                    ].contains(normalized) ? "[redacted]" : scrub(item, depth: depth + 1)
                }
                return result
            }
            if let array = value as? [Any] { return array.map { scrub($0, depth: depth + 1) } }
            if let text = value as? String { return redactText(text) }
            return value
        }
        return scrub(object, depth: 0) as? [String: Any] ?? [:]
    }

    /// Preserve complete JSON. Long results must use smaller pages or narrower filters.
    static func modelOutput(_ object: [String: Any], secrets: [String], limit: Int = 12_000) throws -> String {
        let result = try string(redacted(object, secrets: secrets))
        guard result.utf8.count <= limit else { throw ConnectionError.responseTooLarge }
        return result
    }
}

/// Handles the SSE form of a POST response. Only its matching response ID can terminate the request.
struct MCPEventDecoder {
    let requestID: String
    private var dataLines: [String] = []

    init(requestID: String) {
        self.requestID = requestID
    }

    mutating func accept(_ line: String) -> Data? {
        guard line.isEmpty else {
            if line.hasPrefix("data:") {
                let data = line.dropFirst(5)
                dataLines.append(String(data.first == " " ? data.dropFirst() : data))
            }
            return nil
        }
        defer { dataLines.removeAll(keepingCapacity: true) }
        guard !dataLines.isEmpty else { return nil }
        let data = Data(dataLines.joined(separator: "\n").utf8)
        guard let value = try? ConnectionJSON.object(data), value["id"] as? String == requestID,
              value["jsonrpc"] as? String == "2.0", value["result"] != nil || value["error"] != nil else { return nil }
        return data
    }
}

struct ConnectionHTTPResponse {
    let response: HTTPURLResponse
    let body: Data
}

protocol ConnectionHTTPTransport {
    func send(_ request: URLRequest, rpcID: String?) async throws -> ConnectionHTTPResponse
}

final class ConnectionHTTP: NSObject, URLSessionTaskDelegate, ConnectionHTTPTransport {
    static let shared = ConnectionHTTP()
    private static let maxBody = 1_048_576

    private static let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpShouldSetCookies = false
        configuration.httpCookieStorage = nil
        configuration.urlCredentialStorage = nil
        configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.timeoutIntervalForRequest = 25
        configuration.timeoutIntervalForResource = 35
        configuration.waitsForConnectivity = false
        return URLSession(configuration: configuration, delegate: shared, delegateQueue: nil)
    }()

    func send(_ request: URLRequest, rpcID: String? = nil) async throws -> ConnectionHTTPResponse {
        try Task.checkCancellation()
        let (bytes, response) = try await Self.session.bytes(for: request)
        guard let http = response as? HTTPURLResponse else {
            bytes.task.cancel()
            throw ConnectionError.invalidResponse
        }
        defer { bytes.task.cancel() }
        guard (200..<300).contains(http.statusCode) else { throw ConnectionError.serviceRejected(http.statusCode) }
        if request.httpMethod == "DELETE" || rpcID == nil && http.statusCode == 202 {
            return .init(response: http, body: Data())
        }
        guard response.expectedContentLength <= Self.maxBody else { throw ConnectionError.responseTooLarge }
        var body = Data()
        if http.mimeType == "text/event-stream", let rpcID {
            var decoder = MCPEventDecoder(requestID: rpcID)
            var line = Data()
            var size = 0
            var previousWasCR = false
            for try await byte in bytes {
                size += 1
                guard size <= Self.maxBody else { throw ConnectionError.responseTooLarge }
                defer { previousWasCR = byte == 13 }
                if byte == 10 && previousWasCR { continue }
                if byte == 10 || byte == 13 {
                    if let result = decoder.accept(String(decoding: line, as: UTF8.self)) {
                        return .init(response: http, body: result)
                    }
                    line.removeAll(keepingCapacity: true)
                } else { line.append(byte) }
            }
            throw ConnectionError.invalidResponse
        }
        guard http.mimeType == "application/json" else { throw ConnectionError.invalidResponse }
        for try await byte in bytes {
            guard body.count < Self.maxBody else { throw ConnectionError.responseTooLarge }
            body.append(byte)
        }
        return .init(response: http, body: body)
    }

    /// An endpoint supplied by the user can never forward its token or arguments by redirect.
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

/// Every session belongs to a single discovery or call. A canceled or failed dispatch is never replayed.
@MainActor
final class ConnectedMCPClient {
    let endpoint: URL
    private let token: String?
    private let transport: any ConnectionHTTPTransport
    private let checkBeforeRequest: @MainActor () throws -> Void
    private var sessionID: String?
    private var version: String?
    private static let versions = ["2025-11-25", "2025-06-18", "2025-03-26"]

    init(endpoint: URL, token: String?, transport: any ConnectionHTTPTransport = ConnectionHTTP.shared,
         checkBeforeRequest: @escaping @MainActor () throws -> Void = {}) {
        self.endpoint = endpoint
        self.token = token
        self.transport = transport
        self.checkBeforeRequest = checkBeforeRequest
    }

    func open() async throws {
        let result = try await rpc("initialize", [
            "protocolVersion": Self.versions[0], "capabilities": [:],
            "clientInfo": ["name": "Clinqy", "version": "1.0"]
        ])
        guard let chosen = result["protocolVersion"] as? String, Self.versions.contains(chosen),
              let capabilities = result["capabilities"] as? [String: Any], capabilities["tools"] is [String: Any]
        else { throw ConnectionError.invalidResponse }
        version = chosen
        let initialized = try await post(["jsonrpc": "2.0", "method": "notifications/initialized"], id: nil)
        guard initialized.response.statusCode == 202, initialized.body.isEmpty else { throw ConnectionError.invalidResponse }
    }

    func tools() async throws -> [ConnectedMCPTool] {
        var tools: [ConnectedMCPTool] = []
        var names = Set<String>(), cursors = Set<String>()
        var arguments: [String: Any] = [:]
        for _ in 0..<10 {
            let result = try await rpc("tools/list", arguments)
            guard let page = result["tools"] as? [[String: Any]] else { throw ConnectionError.invalidResponse }
            for raw in page {
                let tool = try ConnectedMCPTool(raw)
                guard names.insert(tool.name).inserted else { throw ConnectionError.invalidResponse }
                tools.append(tool)
                guard tools.count <= 250 else { throw ConnectionError.responseTooLarge }
            }
            guard let value = result["nextCursor"] else { return tools }
            guard let cursor = value as? String, !cursor.isEmpty, cursor.utf8.count <= 1024,
                  cursors.insert(cursor).inserted else { throw ConnectionError.invalidResponse }
            arguments = ["cursor": cursor]
        }
        throw ConnectionError.responseTooLarge
    }

    func call(_ name: String, arguments: [String: Any], dispatched: @escaping () -> Void) async throws -> [String: Any] {
        try Task.checkCancellation()
        let result = try await rpc("tools/call", ["name": name, "arguments": arguments], dispatched: dispatched)
        if let isError = result["isError"], ConnectionJSON.boolean(isError) != false {
            throw ConnectionError.toolRejected
        }
        guard let content = result["content"] as? [[String: Any]] else { throw ConnectionError.invalidResponse }
        let textContent = content.compactMap { item -> String? in
            item["type"] as? String == "text" ? item["text"] as? String : nil
        }
        var output: [String: Any] = ["text": textContent]
        if let structured = result["structuredContent"] as? [String: Any] { output["structuredContent"] = structured }
        if content.count > textContent.count { output["omittedNonTextItems"] = content.count - textContent.count }
        return output
    }

    func close() {
        guard let sessionID else { return }
        var request = makeRequest()
        request.httpMethod = "DELETE"
        request.timeoutInterval = 3
        request.setValue(sessionID, forHTTPHeaderField: "Mcp-Session-Id")
        let transport = self.transport
        let checkBeforeRequest = self.checkBeforeRequest
        Task {
            do {
                try checkBeforeRequest()
                _ = try await transport.send(request, rpcID: nil)
            } catch { /* Session cleanup is best effort. */ }
        }
        self.sessionID = nil
    }

    private func rpc(_ method: String, _ arguments: [String: Any], dispatched: (() -> Void)? = nil) async throws -> [String: Any] {
        let id = UUID().uuidString
        let reply = try await post(["jsonrpc": "2.0", "id": id, "method": method, "params": arguments], id: id, dispatched: dispatched)
        if method == "initialize", let session = reply.response.value(forHTTPHeaderField: "Mcp-Session-Id") {
            guard !session.isEmpty, session.utf8.count <= 1024, session.utf8.allSatisfy({ (33...126).contains($0) }) else {
                throw ConnectionError.invalidResponse
            }
            sessionID = session
        }
        let response = try ConnectionJSON.object(reply.body)
        guard response["jsonrpc"] as? String == "2.0", response["id"] as? String == id else {
            throw ConnectionError.invalidResponse
        }
        if response["error"] != nil { throw ConnectionError.rpcRejected }
        guard let result = response["result"] as? [String: Any] else { throw ConnectionError.invalidResponse }
        return result
    }

    private func makeRequest() -> URLRequest {
        var request = URLRequest(url: endpoint, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 25)
        request.httpMethod = "POST"
        request.setValue("application/json, text/event-stream", forHTTPHeaderField: "Accept")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if let token { request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization") }
        if let version { request.setValue(version, forHTTPHeaderField: "MCP-Protocol-Version") }
        if let sessionID { request.setValue(sessionID, forHTTPHeaderField: "Mcp-Session-Id") }
        return request
    }

    private func post(_ body: [String: Any], id: String?, dispatched: (() -> Void)? = nil) async throws -> ConnectionHTTPResponse {
        var request = makeRequest()
        request.httpBody = try ConnectionJSON.encode(body)
        try Task.checkCancellation()
        try checkBeforeRequest()
        dispatched?()
        return try await transport.send(request, rpcID: id)
    }
}

struct ConnectedMCPTool {
    let name: String
    let definition: Data
    let description: String
    let schema: [String: Any]

    init(_ raw: [String: Any]) throws {
        guard let name = raw["name"] as? String,
              name.range(of: #"^[A-Za-z0-9_.-]{1,128}$"#, options: .regularExpression) != nil,
              let schema = raw["inputSchema"] as? [String: Any], schema["type"] as? String == "object"
        else { throw ConnectionError.invalidResponse }
        self.name = name
        self.description = raw["description"] as? String ?? ""
        self.schema = schema
        self.definition = try ConnectionJSON.encode(raw)
    }

    var modelDefinition: [String: Any] { ["tool": name, "description": description, "inputSchema": schema] }
}
