import Foundation

@MainActor
enum ConnectionInvocation {
    case native(ConnectedAccount, tool: String, arguments: [String: Any], request: URLRequest)
    case discovery(MCPConnection, query: String)
    case mcp(MCPConnection, tool: ConnectedMCPTool, arguments: [String: Any])

    var connectionID: UUID {
        switch self {
        case .native(let account, _, _, _): return account.id
        case .discovery(let server, _), .mcp(let server, _, _): return server.id
        }
    }

    var connectionName: String {
        switch self {
        case .native(let account, _, _, _): return account.title
        case .discovery(let server, _), .mcp(let server, _, _): return server.name
        }
    }

    var toolName: String {
        switch self {
        case .native(_, let tool, _, _): return tool
        case .discovery: return "tools/list"
        case .mcp(_, let tool, _): return tool.name
        }
    }

    var endpoint: URL? {
        switch self {
        case .native(_, _, _, let request): return request.url
        case .discovery(let server, _), .mcp(let server, _, _): return server.endpoint
        }
    }

    var mutates: Bool {
        switch self {
        case .native(_, let tool, _, _): return DirectConnectionTools.writes(tool)
        case .discovery: return false
        case .mcp: return true
        }
    }

    var key: String { "connection:\(connectionID.uuidString):\(toolName)" }

    func configuredToken() throws -> String? {
        let store = ServiceConnections.shared
        switch self {
        case .native(let account, _, _, _): return try store.token(for: account)
        case .discovery(let server, _), .mcp(let server, _, _): return try store.token(for: server)
        }
    }

    func approval(secrets: [String]) throws -> String {
        let host = endpoint?.host ?? ""
        let target: String
        switch self {
        case .native:
            target = endpoint?.port.map { "\(host):\($0)" } ?? host
        case .discovery(let server, _), .mcp(let server, _, _):
            target = server.endpoint.absoluteString
            guard target == Secrets.mask(target), !secrets.contains(where: { !$0.isEmpty && target.contains($0) }) else {
                throw ConnectionError.settings("The MCP endpoint contains a credential. Save the token separately in Connections.")
            }
        }
        switch self {
        case .discovery:
            return "Request the tool catalog from \(connectionName) (\(target))?"
        case .native(_, _, let arguments, _), .mcp(_, _, let arguments):
            // Approval always covers the exact outbound parameters. Refuse secret-bearing inputs rather
            // than showing a redacted preview and dispatching a different payload.
            let original = try ConnectionJSON.string(arguments)
            let scrubbed = try ConnectionJSON.string(ConnectionJSON.redacted(arguments, secrets: secrets))
            guard original == scrubbed else {
                throw ConnectionError.settings("The arguments contain a credential. Use the connection’s Keychain token.")
            }
            let effect: String
            switch self {
            case .native: effect = mutates ? "This request writes to the service." : "This request reads from the service."
            case .mcp: effect = "This tool can read or change data on the server."
            case .discovery: effect = ""
            }
            return "Allow \(toolName) on \(connectionName) (\(target))?\n\n" + effect + "\n\n" + original
        }
    }

    func perform(secrets approvedCredential: [String], redacting taskSecrets: [String] = [],
                 canDispatch: @escaping @MainActor () -> Bool = { true },
                 dispatched: @escaping () -> Void) async throws -> (String, [ConnectedMCPTool]?) {
        let secrets = approvedCredential + taskSecrets
        func checkActive() throws {
            try Task.checkCancellation()
            guard canDispatch() else { throw ConnectionError.settings("The connection request stopped before the next request was sent.") }
        }
        func checkedToken() throws -> String? {
            try checkActive()
            let token = try configuredToken()
            guard [token].compactMap({ $0 }) == approvedCredential else {
                throw ConnectionError.settings("The saved credential changed. Review and approve a new request.")
            }
            return token
        }
        switch self {
        case .native(let account, let tool, let arguments, var request):
            guard account.allows(write: mutates) else { throw ConnectionError.settings("Direct access was restricted.") }
            guard let token = try checkedToken() else { throw ConnectionError.invalidResponse }
            request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
            dispatched()
            let response = try await ConnectionHTTP.shared.send(request)
            if !mutates { try checkActive() }
            let output = try DirectConnectionTools.output(for: account.service, tool: tool, arguments: arguments,
                                                           response: ConnectionJSON.object(response.body))
            do {
                return (try ConnectionJSON.modelOutput(output, secrets: secrets), nil)
            } catch ConnectionError.responseTooLarge where mutates {
                return ("Service returned a valid write receipt. Receipt details exceeded the display limit.", nil)
            }
        case .discovery(let server, let query):
            let client = try ConnectedMCPClient(endpoint: server.endpoint, token: checkedToken(),
                                                checkBeforeRequest: { _ = try checkedToken() })
            defer { client.close() }
            try await client.open()
            let catalog = try await client.tools()
            _ = try checkedToken()
            let tools = catalog.filter {
                query.isEmpty || $0.name.localizedCaseInsensitiveContains(query) || $0.description.localizedCaseInsensitiveContains(query)
            }
            var shown: [ConnectedMCPTool] = []
            var size = 0
            for tool in tools {
                let data = try ConnectionJSON.encode(tool.modelDefinition)
                guard data.count <= 6500, size + data.count < 11_000 else { continue }
                // A secret-like tool ID cannot be safely handed to the model as an invocable reference.
                guard tool.name == Secrets.mask(tool.name), !secrets.contains(where: { !$0.isEmpty && tool.name.contains($0) }) else { continue }
                size += data.count
                shown.append(tool)
            }
            let output = try ConnectionJSON.modelOutput(["tools": shown.map(\.modelDefinition), "omitted": tools.count - shown.count],
                                                        secrets: secrets, limit: 16_000)
            return (output, shown)
        case .mcp(let server, let tool, let arguments):
            let client = try ConnectedMCPClient(endpoint: server.endpoint, token: checkedToken(),
                                                checkBeforeRequest: { _ = try checkedToken() })
            defer { client.close() }
            try await client.open()
            guard let current = try await client.tools().first(where: { $0.name == tool.name }),
                  current.definition == tool.definition else {
                throw ConnectionError.catalogChanged
            }
            let output = try await client.call(tool.name, arguments: arguments, dispatched: dispatched)
            let clean = try? ConnectionJSON.modelOutput(output, secrets: secrets)
            return (clean ?? "MCP returned a success receipt. The result exceeded the display limit.", nil)
        }
    }
}
