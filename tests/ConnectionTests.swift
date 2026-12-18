import Foundation

private func expect(_ condition: @autoclosure () -> Bool, _ message: String) {
    guard condition() else { fatalError(message) }
}

private final class MCPFixture: ConnectionHTTPTransport {
    var requests: [(String, URLRequest)] = []
    var rejectTool = false
    var wrongID = false

    func send(_ request: URLRequest, rpcID: String?) async throws -> ConnectionHTTPResponse {
        try Task.checkCancellation()
        let body = try ConnectionJSON.object(request.httpBody ?? Data("{}".utf8))
        let method = body["method"] as? String ?? request.httpMethod ?? ""
        requests.append((method, request))
        let params = body["params"] as? [String: Any] ?? [:]
        let status = method == "notifications/initialized" ? 202 : 200
        var headers = ["Content-Type": "application/json"]
        if method == "initialize" { headers["Mcp-Session-Id"] = "fixture-session" }
        let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers)!
        guard let rpcID else { return .init(response: response, body: Data()) }
        let result: [String: Any]
        switch method {
        case "initialize":
            result = ["protocolVersion": "2025-06-18", "capabilities": ["tools": [:]], "serverInfo": ["name": "fixture", "version": "1"]]
        case "tools/list":
            let name = params["cursor"] == nil ? "lookup" : "inspect"
            let tool: [String: Any] = ["name": name, "inputSchema": ["type": "object"], "description": "Fixture tool"]
            result = params["cursor"] == nil ? ["tools": [tool], "nextCursor": "two"] : ["tools": [tool]]
        case "tools/call":
            expect(params["name"] as? String == "lookup", "dispatch must select the exact tool")
            expect((params["arguments"] as? [String: Any])?["key"] as? String == "value", "arguments must be exact")
            result = ["isError": rejectTool, "content": [["type": "text", "text": "matched"], ["type": "image", "data": "omit"]]]
        default:
            fatalError("unexpected request \(method)")
        }
        return .init(response: response, body: try ConnectionJSON.encode(["jsonrpc": "2.0", "id": wrongID ? "wrong" : rpcID, "result": result]))
    }
}

@main
struct ConnectionTests {
    @MainActor
    static func main() async throws {
        expect(MCPConnection.endpoint("https://tools.example.test/mcp") != nil, "HTTPS endpoint accepted")
        expect(MCPConnection.endpoint("http://127.0.0.1:8042/mcp") != nil, "loopback endpoint accepted")
        expect(MCPConnection.endpoint("http://[::1]:8042/mcp") != nil, "IPv6 loopback endpoint accepted")
        for invalid in ["http://tools.example.test/mcp", "file:///tmp/mcp", "https://token@tools.example.test/mcp",
                        "https://tools.example.test/?token=a", "https://tools.example.test/#secret"] {
            expect(MCPConnection.endpoint(invalid) == nil, "unsafe endpoint refused")
        }
        expect((try? ConnectionJSON.object(Data("[]".utf8))) == nil, "a nonobject JSON response cannot be treated as an empty result")

        var events = MCPEventDecoder(requestID: "fixture")
        expect(events.accept(": ping") == nil, "heartbeat ignored")
        expect(events.accept("data: {\"jsonrpc\":\"2.0\",\"id\":\"other\",\"result\":{}}") == nil, "event waits for delimiter")
        expect(events.accept("") == nil, "unrelated response ignored")
        expect(events.accept("data: {\"jsonrpc\":\"2.0\",") == nil, "multiline event first line")
        expect(events.accept("data: \"id\":\"fixture\",\"result\":{}}") == nil, "multiline event second line")
        expect(events.accept("") != nil, "correlated event accepted")

        let transport = MCPFixture()
        let endpoint = MCPConnection.endpoint("https://tools.example.test/mcp")!
        let client = ConnectedMCPClient(endpoint: endpoint, token: "fixture-token", transport: transport)
        try await client.open()
        let tools = try await client.tools()
        expect(tools.map(\.name) == ["lookup", "inspect"], "catalog pagination")
        expect(transport.requests.map(\.0) == ["initialize", "notifications/initialized", "tools/list", "tools/list"], "protocol order")
        for (_, request) in transport.requests.dropFirst() {
            expect(request.value(forHTTPHeaderField: "Mcp-Session-Id") == "fixture-session", "server session carried")
            expect(request.value(forHTTPHeaderField: "MCP-Protocol-Version") == "2025-06-18", "negotiated version carried")
            expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer fixture-token", "Bearer carried only in header")
        }
        var dispatched = 0
        let result = try await client.call("lookup", arguments: ["key": "value"]) { dispatched += 1 }
        expect(result["text"] as? [String] == ["matched"] && result["omittedNonTextItems"] as? Int == 1, "text projection")
        expect(dispatched == 1, "single dispatch")
        transport.rejectTool = true
        do {
            _ = try await client.call("lookup", arguments: ["key": "value"]) { dispatched += 1 }
            fatalError("a tool error must not produce success")
        } catch ConnectionError.toolRejected {}
        expect(dispatched == 2, "tool rejection does not retry")
        let cancelled = Task { @MainActor in
            _ = try await client.call("lookup", arguments: ["key": "value"]) { dispatched += 1 }
        }
        cancelled.cancel()
        do {
            try await cancelled.value
            fatalError("pre-dispatch cancellation must stop the operation")
        } catch is CancellationError {}
        expect(dispatched == 2, "canceled call never dispatched")
        transport.wrongID = true
        do {
            _ = try await client.tools()
            fatalError("mismatched response ID should fail")
        } catch ConnectionError.invalidResponse {}
        client.close()

        let pausedTransport = MCPFixture()
        var permit = true
        let pausedClient = ConnectedMCPClient(endpoint: endpoint, token: nil, transport: pausedTransport, checkBeforeRequest: {
            guard permit else { throw ConnectionError.settings("Fixture paused") }
        })
        try await pausedClient.open()
        permit = false
        do {
            _ = try await pausedClient.call("lookup", arguments: ["key": "value"]) { dispatched += 1 }
            fatalError("a paused connection must refuse dispatch")
        } catch ConnectionError.settings {}
        pausedClient.close()
        expect(pausedTransport.requests.map(\.0) == ["initialize", "notifications/initialized"], "permission checked before tool transport")
        expect(dispatched == 2, "a blocked call does not start a mutation")

        let stoppedTransport = MCPFixture()
        let stoppedClient = ConnectedMCPClient(endpoint: endpoint, token: nil, transport: stoppedTransport, checkBeforeRequest: {
            guard stoppedTransport.requests.isEmpty else { throw ConnectionError.settings("Fixture stopped") }
        })
        do {
            try await stoppedClient.open()
            fatalError("stopping a run should block the next handshake request")
        } catch ConnectionError.settings {}
        stoppedClient.close()
        expect(stoppedTransport.requests.map(\.0) == ["initialize"], "permission checked throughout the MCP handshake")

        let slack = try DirectConnectionTools.request(for: .slack, tool: "slack_post", arguments: ["channel": "C01ABC", "text": "hello"])
        expect(slack.url?.absoluteString == "https://slack.com/api/chat.postMessage", "Slack fixed destination")
        expect(slack.httpMethod == "POST" && slack.value(forHTTPHeaderField: "Authorization") == nil, "token is attached separately")
        let nextChannels = try DirectConnectionTools.request(for: .slack, tool: "slack_channels", arguments: ["cursor": "a+b=="])
        expect(nextChannels.url?.absoluteString.contains("cursor=a%2Bb%3D%3D") == true, "Slack cursor round-trips query encoding")
        let account = ConnectedAccount(id: UUID(), service: .slack, label: "Work")
        let suite = "Clinqy.ConnectionFixture." + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let google = ConnectedAccount(id: UUID(), service: .google, label: "School")
        let local = MCPConnection(name: "Sample", endpoint: URL(string: "https://example.org/mcp")!)
        defaults.set(try JSONEncoder().encode([account, google]), forKey: "clinqy.connection.accounts")
        defaults.set(try JSONEncoder().encode([local]), forKey: "clinqy.connection.mcp")
        let settings = ServiceConnections(defaults: defaults)
        expect(account.allows(write: true) && !google.allows(write: true), "preserve old supported operations")
        try settings.setAccess(.readOnly, for: account)
        let restricted = settings.accounts[0]
        expect(restricted.allows(write: false) && !restricted.allows(write: true), "select read only")
        expect(!DirectConnectionTools.definitions(for: restricted).contains { $0["tool"] as? String == "slack_post" }, "writes absent from read-only catalog")
        do {
            _ = try DirectConnectionTools.request(for: restricted, tool: "slack_post", arguments: ["channel":"C01ABC","text":"hello"])
            fatalError("read-only connection accepted a write")
        } catch ConnectionError.settings {}
        try settings.setAccess(.paused, for: restricted)
        expect(DirectConnectionTools.definitions(for: settings.accounts[0]).isEmpty, "paused account has no catalog")
        try settings.setAccess(.reviewed, for: settings.accounts[0])
        expect(settings.accounts[0] != account, "pause/resume invalidates old approvals")
        do { try settings.setAccess(.paused, for: account); fatalError("stale settings accepted") }
        catch ConnectionError.settings {}
        do { try settings.setAccess(.reviewed, for: google); fatalError("Google accepted write access") }
        catch ConnectionError.settings {}
        try settings.setEnabled(false, for: local)
        let restored = ServiceConnections(defaults: defaults)
        expect(!restored.mcp[0].enabled, "MCP pause survives restart")
        try restored.setEnabled(true, for: restored.mcp[0])
        expect(restored.mcp[0] != local && restored.mcp[0].enabled, "old MCP approval cannot survive reactivation")
        defaults.set(Data("invalid".utf8), forKey: "clinqy.connection.accounts")
        let damaged = ServiceConnections(defaults: defaults)
        expect(!damaged.accountsReadable && damaged.serversReadable, "keep unreadable settings separate")
        let duplicate = MCPConnection(id: account.id, name: "Conflict", endpoint: endpoint)
        defaults.set(try JSONEncoder().encode([account]), forKey: "clinqy.connection.accounts")
        defaults.set(try JSONEncoder().encode([duplicate]), forKey: "clinqy.connection.mcp")
        let conflicting = ServiceConnections(defaults: defaults)
        expect(!conflicting.accountsReadable && !conflicting.serversReadable && conflicting.accounts.isEmpty && conflicting.mcp.isEmpty,
               "an ID collision cannot switch a request to another catalog")
        let anonymous = MCPConnection(name: "Public", endpoint: endpoint, requiresToken: false)
        defaults.set(try JSONEncoder().encode([anonymous]), forKey: "clinqy.connection.mcp")
        let anonymousSettings = ServiceConnections(defaults: defaults)
        let anonymousToken = try anonymousSettings.token(for: anonymous)
        expect(anonymousToken == nil && anonymousSettings.mcp.first?.requiresToken == false,
               "a server explicitly configured without a token stays unauthenticated")
        let approval = ConnectionInvocation.native(account, tool: "slack_post", arguments: ["channel": "C01ABC", "text": "hello"], request: slack)
        let preview = try approval.approval(secrets: [])
        expect(preview.contains("Slack (Work)") && preview.contains("slack.com") && preview.contains("C01ABC") &&
               preview.contains("hello") && preview.contains("writes to the service"),
               "approval preview identifies account, destination and exact text")
        let discovery = ConnectionInvocation.discovery(local, query: "")
        let discoveryPreview = try discovery.approval(secrets: [])
        expect(discoveryPreview.contains(local.endpoint.absoluteString), "MCP approval identifies the complete server endpoint")
        let embeddedToken = ConnectionInvocation.discovery(
            MCPConnection(name: "Example", endpoint: URL(string: "https://example.org/fixture-token/mcp")!), query: ""
        )
        expect((try? embeddedToken.approval(secrets: ["fixture-token"])) == nil, "credentials in an MCP endpoint stay out of approval")
        let secretInput = ConnectionInvocation.native(account, tool: "slack_post", arguments: ["text": "echo fixture-token"], request: slack)
        do {
            _ = try secretInput.approval(secrets: ["fixture-token"])
            fatalError("a credential-bearing argument must be refused before preview")
        } catch ConnectionError.settings {}
        let slackReply = try DirectConnectionTools.output(for: .slack, tool: "slack_post", arguments: ["channel": "C01ABC"],
                                                          response: ["ok": true, "channel": "C01ABC", "ts": "1.23"])
        expect(slackReply["timestamp"] as? String == "1.23", "Slack post receipt")
        do {
            _ = try DirectConnectionTools.output(for: .slack, tool: "slack_post", arguments: ["channel": "C01ABC"],
                                                 response: ["ok": true, "channel": "C02ABC", "ts": "1.23"])
            fatalError("a receipt for a different Slack channel must fail")
        } catch ConnectionError.invalidResponse {}
        let id = "8f136649-fc67-48bc-9b50-018405082af4"
        let notion = try DirectConnectionTools.request(for: .notion, tool: "notion_append", arguments: ["block": id, "text": "hello"])
        expect(notion.url?.absoluteString == "https://api.notion.com/v1/blocks/\(id)/children" && notion.httpMethod == "PATCH", "Notion fixed destination")
        let blockID = "dea044b1-73ca-45bb-8cb0-987bdab9f7c4"
        let notionReceipt: [String: Any] = ["results": [[
            "id": blockID, "type": "paragraph", "paragraph": ["rich_text": [["plain_text": "hello"]]],
            "parent": ["type": "page_id", "page_id": id]
        ]]]
        let receipt = try DirectConnectionTools.output(for: .notion, tool: "notion_append",
                                                        arguments: ["block": id.uppercased(), "text": "hello"], response: notionReceipt)
        expect(receipt["appendedBlock"] as? String == blockID, "Notion reports the matching parent and created block")
        expect((try? DirectConnectionTools.output(for: .notion, tool: "notion_append",
                                                 arguments: ["block": blockID, "text": "hello"], response: notionReceipt)) == nil,
               "a Notion receipt for a different parent is invalid")
        do {
            _ = try DirectConnectionTools.request(for: .notion, tool: "notion_blocks", arguments: ["block": "../../other"])
            fatalError("Notion path must be constructed from validated UUID")
        } catch ConnectionError.settings {}
        let redacted = try ConnectionJSON.modelOutput(["message": "echo fixture-token", "nested": ["api_key": "other secret"]], secrets: ["fixture-token"])
        expect(!redacted.contains("fixture-token") && !redacted.contains("other secret"), "redact token echo and credential-bearing fields")
        print("PASS: connection transport, approval preview redaction, service routing, and receipts")
    }
}
