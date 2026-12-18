import Foundation
import Security
import Combine

enum ConnectedService: String, CaseIterable, Identifiable, Codable {
    case slack, notion, google

    var id: String { rawValue }
    var title: String {
        switch self {
        case .slack: return "Slack"
        case .notion: return "Notion"
        case .google: return "Google Workspace"
        }
    }
    var help: String {
        switch self {
        case .slack: return "Use a Slack bot or user OAuth token with access to the conversations you want to use. Posting requires chat:write."
        case .notion: return "Use an internal integration secret and connect it to the pages you want Clinqy to access."
        case .google: return "Use an OAuth access token for the Google account and read scopes you need. Replace the token when it expires."
        }
    }
}

struct ConnectedAccount: Codable, Equatable, Identifiable {
    enum Access: String, Codable, CaseIterable {
        case paused = "Paused"
        case readOnly = "Read only"
        case reviewed = "Read and write"
    }
    let id: UUID
    let service: ConnectedService
    let label: String
    var permission: Access?
    var revision: UUID?

    var access: Access {
        if permission == .paused { return .paused }
        if service == .google { return .readOnly }
        // Entries made before per-account access existed already allowed confirmed writes.
        return permission ?? .reviewed
    }

    func allows(write: Bool) -> Bool { access != .paused && (!write || access == .reviewed) }

    var title: String { "\(service.title) (\(label))" }
}

struct MCPConnection: Codable, Equatable, Identifiable {
    let id: UUID
    let name: String
    let endpoint: URL
    let requiresToken: Bool?
    var paused: Bool?
    var revision: UUID?
    var enabled: Bool { paused != true }

    init(id: UUID = UUID(), name: String, endpoint: URL, requiresToken: Bool? = nil) {
        self.id = id
        self.name = name
        self.endpoint = endpoint
        self.requiresToken = requiresToken
    }

    static func endpoint(_ raw: String) -> URL? {
        guard raw.utf8.count <= 2048,
              let parts = URLComponents(string: raw.trimmingCharacters(in: .whitespacesAndNewlines)),
              let host = parts.host?.lowercased(), !host.isEmpty,
              parts.user == nil, parts.password == nil, parts.query == nil, parts.fragment == nil
        else { return nil }
        let loopback = ["127.0.0.1", "[::1]", "::1"].contains(host)
        let scheme = parts.scheme?.lowercased()
        guard scheme == "https" || scheme == "http" && loopback else { return nil }
        return parts.url
    }
}

enum ConnectionError: LocalizedError {
    case settings(String)
    case credential(OSStatus)
    case invalidResponse
    case responseTooLarge
    case serviceRejected(Int)
    case applicationRejected(String)
    case rpcRejected
    case toolRejected
    case catalogChanged

    var errorDescription: String? {
        switch self {
        case .settings(let message): return message
        case .credential(let status): return "macOS Keychain operation failed (\(status))."
        case .invalidResponse: return "The server returned an invalid or incomplete response."
        case .responseTooLarge: return "The server response exceeded the size limit."
        case .serviceRejected(let status): return "The server returned HTTP \(status)."
        case .applicationRejected(let code): return "The service rejected the request (\(code))."
        case .rpcRejected: return "The MCP server rejected the request."
        case .toolRejected: return "The MCP tool reported an error."
        case .catalogChanged: return "The tool changed or is unavailable. Discover tools again."
        }
    }

    static func display(_ error: Error) -> String {
        if let error = error as? ConnectionError { return error.localizedDescription }
        if error is CancellationError || (error as? URLError)?.code == .cancelled { return "Request canceled." }
        if (error as? URLError)?.code == .timedOut { return "The connection timed out." }
        return "Could not connect to the server."
    }
}

enum ConnectionKeychain {
    private static func query(_ account: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: "Clinqy.ServiceConnections",
         kSecAttrAccount as String: account]
    }

    static func token(_ account: String) throws -> String? {
        var lookup = query(account)
        lookup[kSecReturnData as String] = true
        lookup[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(lookup as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = result as? Data, let value = String(data: data, encoding: .utf8) else {
            throw ConnectionError.credential(status)
        }
        return value
    }

    static func save(_ token: String, account: String) throws {
        guard !token.isEmpty, token.utf8.count <= 4096, token.utf8.allSatisfy({ (33...126).contains($0) }) else {
            throw ConnectionError.settings("Enter a token without spaces or line breaks.")
        }
        let query = query(account)
        let attributes = [kSecValueData as String: Data(token.utf8)]
        var status = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
        if status == errSecItemNotFound {
            status = SecItemAdd(query.merging(attributes, uniquingKeysWith: { _, data in data }) as CFDictionary, nil)
        }
        guard status == errSecSuccess else { throw ConnectionError.credential(status) }
    }

    static func delete(_ account: String) throws {
        let status = SecItemDelete(query(account) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw ConnectionError.credential(status) }
    }
}

@MainActor
final class ServiceConnections: ObservableObject {
    static let shared = ServiceConnections()
    @Published private(set) var accounts: [ConnectedAccount]
    @Published private(set) var mcp: [MCPConnection]
    private let defaults: UserDefaults
    let accountsReadable: Bool
    let serversReadable: Bool
    private static let accountsKey = "clinqy.connection.accounts"
    private static let mcpKey = "clinqy.connection.mcp"

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        let accountData = defaults.data(forKey: Self.accountsKey)
        let serverData = defaults.data(forKey: Self.mcpKey)
        let loaded = accountData.flatMap { try? JSONDecoder().decode([ConnectedAccount].self, from: $0) }
        let servers = serverData.flatMap { try? JSONDecoder().decode([MCPConnection].self, from: $0) }
        let accountIDs = Set(loaded?.map(\.id) ?? [])
        let serverIDs = Set(servers?.map(\.id) ?? [])
        // Both catalogs share the IDs used to dispatch a request and look up its Keychain entry.
        let distinct = accountIDs.isDisjoint(with: serverIDs)
        accountsReadable = defaults.object(forKey: Self.accountsKey) == nil || (loaded != nil &&
            accountIDs.count == loaded?.count && distinct)
        serversReadable = defaults.object(forKey: Self.mcpKey) == nil || (servers != nil &&
            serverIDs.count == servers?.count && distinct)
        accounts = accountsReadable ? loaded ?? [] : []
        mcp = serversReadable ? servers ?? [] : []
    }

    func setAccess(_ access: ConnectedAccount.Access, for account: ConnectedAccount) throws {
        guard accountsReadable, let index = accounts.firstIndex(of: account),
              account.service != .google || access != .reviewed else {
            throw ConnectionError.settings("This account changed or the selected permission is unavailable.")
        }
        guard access != account.access else { return }
        var updated = accounts
        updated[index].permission = access
        updated[index].revision = UUID()
        defaults.set(try JSONEncoder().encode(updated), forKey: Self.accountsKey)
        accounts = updated
    }

    func setEnabled(_ enabled: Bool, for server: MCPConnection) throws {
        guard serversReadable, let index = mcp.firstIndex(of: server) else {
            throw ConnectionError.settings("This server changed. Choose it again.")
        }
        guard server.enabled != enabled else { return }
        var updated = mcp
        updated[index].paused = !enabled
        updated[index].revision = UUID()
        defaults.set(try JSONEncoder().encode(updated), forKey: Self.mcpKey)
        mcp = updated
    }

    func save(_ token: String, for service: ConnectedService, label: String,
              access: ConnectedAccount.Access = .readOnly, replacing expected: ConnectedAccount? = nil) throws {
        guard accountsReadable else { throw ConnectionError.settings("Couldn’t read account settings. Existing accounts were preserved.") }
        guard let name = Self.validLabel(label) else {
            throw ConnectionError.settings("Enter an account label using letters, numbers, spaces, dots, hyphens, or underscores.")
        }
        guard service != .google || access != .reviewed else {
            throw ConnectionError.settings("Google Workspace supports read-only access.")
        }
        let index = accounts.firstIndex { $0.service == service && $0.label.caseInsensitiveCompare(name) == .orderedSame }
        let previous = index.map { accounts[$0] }
        guard previous == expected else {
            throw ConnectionError.settings("An account with this label already exists or has changed. Use Replace token on the current account.")
        }
        guard previous != nil || accounts.count < 30 else { throw ConnectionError.settings("Up to 30 accounts can be configured.") }
        // A replaced credential gets a new identity so a pending approval cannot silently switch accounts.
        let account = ConnectedAccount(id: UUID(), service: service, label: name, permission: access)
        var updated = accounts
        if let index { updated[index] = account } else { updated.append(account) }
        let encoded = try JSONEncoder().encode(updated)
        try saveCredential(token, id: account.id, replacing: previous?.id)
        defaults.set(encoded, forKey: Self.accountsKey)
        accounts = updated
    }

    func remove(_ account: ConnectedAccount) throws {
        guard accountsReadable, accounts.contains(account) else { throw ConnectionError.settings("The account changed. Review it again.") }
        let updated = accounts.filter { $0.id != account.id }
        let encoded = try JSONEncoder().encode(updated)
        try ConnectionKeychain.delete(account.id.uuidString)
        defaults.set(encoded, forKey: Self.accountsKey)
        accounts = updated
    }

    func token(for account: ConnectedAccount) throws -> String {
        guard account.access != .paused, accounts.contains(account), let token = try ConnectionKeychain.token(account.id.uuidString) else {
            throw ConnectionError.settings("Reconnect \(account.title) in Connections.")
        }
        return token
    }

    func addMCP(name rawName: String, endpoint rawEndpoint: String, token: String) throws {
        guard serversReadable else { throw ConnectionError.settings("Couldn’t read server settings. Existing servers were preserved.") }
        guard let name = Self.validLabel(rawName), !ConnectedService.allCases.contains(where: {
            $0.title.caseInsensitiveCompare(name) == .orderedSame
        }) else {
            throw ConnectionError.settings("Choose a distinct server name using letters, numbers, spaces, dots, hyphens, or underscores.")
        }
        guard !mcp.contains(where: { $0.name.caseInsensitiveCompare(name) == .orderedSame }), mcp.count < 20 else {
            throw ConnectionError.settings("Use a unique name. Up to 20 MCP servers can be configured.")
        }
        guard let endpoint = MCPConnection.endpoint(rawEndpoint) else {
            throw ConnectionError.settings("Enter an HTTPS URL or a loopback IP HTTP URL, without credentials, query, or fragment.")
        }
        let entry = MCPConnection(name: name, endpoint: endpoint, requiresToken: !token.isEmpty)
        let updated = mcp + [entry]
        let encoded = try JSONEncoder().encode(updated)
        if !token.isEmpty { try ConnectionKeychain.save(token, account: entry.id.uuidString) }
        defaults.set(encoded, forKey: Self.mcpKey)
        mcp = updated
    }

    func replaceMCPToken(_ token: String, for server: MCPConnection) throws {
        guard serversReadable, let index = mcp.firstIndex(of: server) else {
            throw ConnectionError.settings("The server changed. Review it again.")
        }
        var entry = MCPConnection(name: server.name, endpoint: server.endpoint, requiresToken: true)
        entry.paused = server.paused
        var updated = mcp
        updated[index] = entry
        let encoded = try JSONEncoder().encode(updated)
        try saveCredential(token, id: entry.id, replacing: server.id)
        defaults.set(encoded, forKey: Self.mcpKey)
        mcp = updated
    }

    func remove(_ entry: MCPConnection) throws {
        guard serversReadable, mcp.contains(entry) else { throw ConnectionError.settings("The server changed. Review it again.") }
        let updated = mcp.filter { $0.id != entry.id }
        let encoded = try JSONEncoder().encode(updated)
        try ConnectionKeychain.delete(entry.id.uuidString)
        defaults.set(encoded, forKey: Self.mcpKey)
        mcp = updated
    }

    func token(for connection: MCPConnection) throws -> String? {
        guard connection.enabled, mcp.contains(connection), MCPConnection.endpoint(connection.endpoint.absoluteString) == connection.endpoint else {
            throw ConnectionError.settings("That MCP connection is no longer configured.")
        }
        if connection.requiresToken == false { return nil }
        let token = try ConnectionKeychain.token(connection.id.uuidString)
        guard connection.requiresToken != true || token != nil else {
            throw ConnectionError.settings("Replace the saved token for \(connection.name) in Connections.")
        }
        return token
    }

    private func saveCredential(_ token: String, id: UUID, replacing previous: UUID?) throws {
        try ConnectionKeychain.save(token, account: id.uuidString)
        if let previous {
            do { try ConnectionKeychain.delete(previous.uuidString) }
            catch { try? ConnectionKeychain.delete(id.uuidString); throw error }
        }
    }

    private static func validLabel(_ raw: String) -> String? {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: " -_."))
        guard !text.isEmpty, text.count <= 64, Secrets.mask(text) == text,
              text.unicodeScalars.allSatisfy(allowed.contains) else { return nil }
        return text
    }
}
