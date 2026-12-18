import Foundation

@main struct MCPLoopbackTests {
    @MainActor static func main() async throws {
        guard let endpoint = MCPConnection.endpoint(CommandLine.arguments[1]), endpoint.host == "127.0.0.1" else {
            throw ConnectionError.invalidResponse
        }
        let client = ConnectedMCPClient(endpoint: endpoint, token: "fixture-only")
        try await client.open()
        let tools = try await client.tools()
        precondition(tools.map(\.name) == ["echo"])
        var dispatched = 0
        let reply = try await client.call("echo", arguments: ["text": "Clinqy"]) { dispatched += 1 }
        precondition(dispatched == 1 && reply["text"] as? [String] == ["Clinqy"])
        client.close()
        try await Task.sleep(for: .milliseconds(400))
    }
}
