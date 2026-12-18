import SwiftUI

@MainActor
struct ConnectionsView: View {
    @ObservedObject var connections: ServiceConnections = .shared
    var prepare: ((String) -> Void)?
    @State private var sheet: Sheet?
    @State private var removal: Removal?
    @State private var issue: String?
    @State private var filter = ""

    private enum Sheet: Identifiable {
        case add(ConnectedService), account(ConnectedAccount), server, serverToken(MCPConnection), tools(MCPConnection)
        var id: String {
            switch self {
            case .add(let service): return "add-" + service.rawValue
            case .account(let account): return account.id.uuidString
            case .server: return "new-server"
            case .serverToken(let server): return "server-token-" + server.id.uuidString
            case .tools(let server): return "server-tools-" + server.id.uuidString
            }
        }
    }
    private enum Removal {
        case account(ConnectedAccount), server(MCPConnection)
        var title: String {
            switch self {
            case .account(let account): return account.title
            case .server(let server): return server.name
            }
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Label("Connections", systemImage: "link").font(.title2.weight(.semibold))
                Spacer()
                Menu {
                    ForEach(ConnectedService.allCases) { service in
                        Button(service.title + " account…") { sheet = .add(service) }.disabled(!connections.accountsReadable)
                    }
                    Button("MCP server…") { sheet = .server }.disabled(!connections.serversReadable)
                } label: { Label("Add", systemImage: "plus") }.fixedSize()
            }.padding(.horizontal, 24).frame(height: 65)
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    Text("Choose a service account for your task and approve each request on your Mac. The result can go to your selected model.")
                        .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    if connections.accounts.count + connections.mcp.count >= 4 {
                        TextField("Find an account or server", text: $filter).textFieldStyle(.roundedBorder)
                    }
                    if !connections.accountsReadable || !connections.serversReadable {
                        Label("Some connection settings couldn’t be read. Clinqy preserved them and disabled changes to the affected list.", systemImage: "exclamationmark.triangle")
                            .foregroundStyle(.orange)
                    }
                    if let issue { Text(issue).foregroundStyle(.orange).textSelection(.enabled) }
                    if connections.accountsReadable {
                        HStack {
                            Text("Service accounts").font(.headline)
                            Spacer()
                            Button("Add account…") { sheet = .add(.slack) }.buttonStyle(.link)
                        }
                        if connections.accounts.isEmpty {
                            ForEach(ConnectedService.allCases) { service in
                                Button { sheet = .add(service) } label: {
                                    HStack(spacing: 12) {
                                        icon(service)
                                        VStack(alignment: .leading, spacing: 4) {
                                            Text(service.title).fontWeight(.semibold)
                                            Text(service.capabilities).font(.callout).foregroundStyle(.secondary)
                                                .fixedSize(horizontal: false, vertical: true)
                                        }
                                        Spacer()
                                        Image(systemName: "plus.circle").foregroundStyle(WorkspacePalette.tint)
                                    }.padding(14).background(WorkspacePalette.fill, in: RoundedRectangle(cornerRadius: 11))
                                }.buttonStyle(.plain)
                            }
                        } else {
                            ForEach(connections.accounts.filter { matches($0.title) }) { account in accountRow(account) }
                        }
                    }
                    if connections.serversReadable {
                        HStack {
                            Text("MCP servers").font(.headline)
                            Spacer()
                            Button("Add server…") { sheet = .server }.buttonStyle(.link)
                        }
                        if connections.mcp.isEmpty {
                            Text("Connect a Streamable HTTP server and inspect its tools before using them.")
                                .font(.callout).foregroundStyle(.secondary)
                        } else {
                            ForEach(connections.mcp.filter { matches($0.name + " " + $0.endpoint.absoluteString) }) { server in serverRow(server) }
                        }
                    }
                    if !search.isEmpty && !connections.accounts.contains(where: { matches($0.title) }) &&
                        !connections.mcp.contains(where: { matches($0.name + " " + $0.endpoint.absoluteString) }) {
                        Button("No matches · Clear search") { filter = "" }.buttonStyle(.link)
                    }
                    Divider()
                    Label("Tokens are stored in macOS Keychain. Pausing blocks new direct calls and keeps the token. Requests already sent may finish. Browser automation has separate permissions.", systemImage: "lock")
                        .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
                .frame(maxWidth: 620, alignment: .leading).padding(24).frame(maxWidth: .infinity)
            }
        }
        .sheet(item: $sheet) { item in
            switch item {
            case .add(let service):
                ConnectionEditor(store: connections, server: false, service: service, account: nil, configuredServer: nil)
            case .account(let account):
                ConnectionEditor(store: connections, server: false, service: account.service, account: account, configuredServer: nil)
            case .server:
                ConnectionEditor(store: connections, server: true, service: .slack, account: nil, configuredServer: nil)
            case .serverToken(let server):
                ConnectionEditor(store: connections, server: true, service: .slack, account: nil, configuredServer: server)
            case .tools(let server):
                ConnectionToolList(store: connections, server: server)
            }
        }
        .alert("Remove this connection?", isPresented: Binding(get: { removal != nil }, set: { if !$0 { removal = nil } }), presenting: removal) { item in
            Button("Remove", role: .destructive) {
                edit {
                    switch item {
                    case .account(let account): try connections.remove(account)
                    case .server(let server): try connections.remove(server)
                    }
                    filter = ""
                }
            }
            Button("Cancel", role: .cancel) {}
        } message: { item in
            Text("Clinqy will delete the saved token for \(item.title) from this Mac. You can revoke it separately at the service. Existing chats and tasks are kept.")
        }
    }


    private var search: String { filter.trimmingCharacters(in: .whitespacesAndNewlines) }

    private func matches(_ text: String) -> Bool { search.isEmpty || text.localizedStandardContains(search) }

    private func icon(_ service: ConnectedService?) -> some View {
        let symbol = service == .google ? "envelope" : service == .slack ? "number" : service == .notion ? "doc.text" : "server.rack"
        return Image(systemName: symbol).font(.system(size: 15, weight: .semibold)).foregroundStyle(WorkspacePalette.tint)
            .frame(width: 34, height: 34).background(WorkspacePalette.tint.opacity(0.10), in: RoundedRectangle(cornerRadius: 9))
    }

    private func accountRow(_ account: ConnectedAccount) -> some View {
        VStack(alignment: .leading, spacing: 11) {
            HStack(spacing: 10) {
                icon(account.service)
                VStack(alignment: .leading, spacing: 2) {
                    Text(account.label).fontWeight(.semibold).lineLimit(1)
                    Text(account.service.title).font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                Menu(account.access.rawValue) {
                    ForEach(ConnectedAccount.Access.allCases.filter { account.service != .google || $0 != .reviewed }, id: \.self) { permission in
                        Button { edit { try connections.setAccess(permission, for: account) } } label: {
                            if permission == account.access { Label(permission.rawValue, systemImage: "checkmark") }
                            else { Text(permission.rawValue) }
                        }
                    }
                }.fixedSize().accessibilityLabel("Direct access for " + account.title)
                Menu {
                    Button("Replace token…") { sheet = .account(account) }
                    Button("Remove…", role: .destructive) { removal = .account(account) }
                } label: { Image(systemName: "ellipsis.circle") }
                .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize().accessibilityLabel("Manage " + account.title)
            }
            if account.access != .paused {
                let tools = DirectConnectionTools.definitions(for: account).compactMap { $0["tool"] as? String }
                Text(tools.map { $0.replacingOccurrences(of: "_", with: " ") }.joined(separator: "   ·   "))
                    .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                if let prepare {
                    Button("Try a read request…") { prepare(account.example) }.buttonStyle(.link)
                        .help("Open an unsent request in a new chat")
                }
            }
        }
        .padding(14).background(WorkspacePalette.fill, in: RoundedRectangle(cornerRadius: 11))
    }

    private func serverRow(_ server: MCPConnection) -> some View {
        VStack(alignment: .leading, spacing: 11) {
            HStack(spacing: 10) {
                icon(nil)
                VStack(alignment: .leading, spacing: 2) {
                    Text(server.name).fontWeight(.semibold).lineLimit(1)
                    Text(server.endpoint.absoluteString).font(.caption).foregroundStyle(.secondary)
                        .lineLimit(1).truncationMode(.middle).textSelection(.enabled)
                }
                Spacer()
                Button(server.enabled ? "Pause" : "Resume") { edit { try connections.setEnabled(!server.enabled, for: server) } }
                Menu {
                    Button(server.requiresToken == false ? "Add token…" : "Replace token…") { sheet = .serverToken(server) }
                    Button("Remove…", role: .destructive) { removal = .server(server) }
                } label: { Image(systemName: "ellipsis.circle") }
                .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize().accessibilityLabel("Manage " + server.name)
            }
            if server.enabled {
                Button("Inspect tools…") { sheet = .tools(server) }.buttonStyle(.link)
            } else {
                Text("Paused").font(.callout).foregroundStyle(.secondary)
            }
        }.padding(14).background(WorkspacePalette.fill, in: RoundedRectangle(cornerRadius: 11))
    }

    private func edit(_ operation: () throws -> Void) {
        issue = nil
        do { try operation() }
        catch { issue = ConnectionError.display(error) }
    }
}

private extension ConnectedService {
    var capabilities: String {
        switch self {
        case .slack: return "List channels, read messages and optionally post text."
        case .notion: return "Find pages, read blocks and optionally append text."
        case .google: return "Read Gmail, list Drive files and read Sheets ranges."
        }
    }
}

private extension ConnectedAccount {
    var example: String {
        let request: String
        switch service {
        case .slack: request = "list up to five accessible channels"
        case .notion: request = "search for pages titled “Projects”"
        case .google: request = "list recent Drive files and show their names"
        }
        return "Use the direct \(title) connection with ID \(id.uuidString) to \(request). Only read data. Ask me before calling the service, and stop if this exact account is unavailable."
    }
}

private struct ConnectionEditor: View {
    let store: ServiceConnections
    let server: Bool
    @State var service: ConnectedService
    let account: ConnectedAccount?
    let configuredServer: MCPConnection?
    @State private var label = ""
    @State private var endpoint = ""
    @State private var token = ""
    @State private var writes = false
    @State private var issue: String?
    @Environment(\.dismiss) private var dismiss

    private var editingToken: Bool { account != nil || configuredServer != nil }
    private var tokenAction: String { configuredServer?.requiresToken == false ? "Add token" : "Replace token" }
    private var title: String {
        if editingToken { return tokenAction }
        return server ? "Add MCP server" : "Add account"
    }
    private var canSave: Bool {
        let tokenEntered = !token.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        if editingToken { return tokenEntered }
        guard !label.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return false }
        return server ? !endpoint.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty : tokenEntered
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 15) {
            Text(title).font(.title2.weight(.semibold))
            if let configuredServer {
                Text(configuredServer.name).font(.headline)
                Text(configuredServer.endpoint.absoluteString).font(.callout).foregroundStyle(.secondary).textSelection(.enabled)
                SecureField("Bearer token", text: $token)
                Text("Changing the saved token invalidates pending requests. The server keeps its current access setting.")
                    .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            } else if server {
                Text("Use an HTTPS endpoint or HTTP with a local loopback IP. Only connect servers you trust.").foregroundStyle(.secondary)
                TextField("Server name", text: $label)
                TextField("https://example.org/mcp", text: $endpoint).accessibilityLabel("Endpoint")
                SecureField("Bearer token (optional)", text: $token)
            } else {
                if let account { Text(account.title).font(.headline) }
                else {
                    Picker("Service", selection: $service) {
                        ForEach(ConnectedService.allCases) { Text($0.title).tag($0) }
                    }
                    .onChange(of: service) { token = ""; writes = false; issue = nil }
                    TextField("Label, e.g. Work or Personal", text: $label).accessibilityLabel("Account label")
                }
                Text(service.help).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                SecureField("Access token", text: $token)
                if account == nil && service != .google {
                    Toggle("Allow direct writes after review", isOn: $writes)
                }
                if let account {
                    Text("Replacing the saved token keeps \(account.access.rawValue.lowercased()) access and invalidates pending requests for the old token.")
                        .font(.callout).foregroundStyle(.secondary)
                }
            }
            Label("Stored in macOS Keychain", systemImage: "lock").font(.callout).foregroundStyle(.secondary)
            if let issue { Text(issue).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true) }
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button(editingToken ? tokenAction : "Save", action: save)
                    .buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction)
                    .disabled(!canSave)
            }
        }
        .textFieldStyle(.roundedBorder).frame(width: 414).padding(24)
        .onDisappear { token = "" }
        .onReceive(DistributedNotificationCenter.default().publisher(for: Notification.Name("com.apple.screenIsLocked"))) { _ in
            token = ""
            dismiss()
        }
    }

    private func save() {
        guard canSave, !Safety.screenLocked else { return }
        do {
            let value = token.trimmingCharacters(in: .whitespacesAndNewlines)
            if let configuredServer { try store.replaceMCPToken(value, for: configuredServer) }
            else if server { try store.addMCP(name: label, endpoint: endpoint, token: value) }
            else {
                let access = account?.access ?? (writes && service != .google ? .reviewed : .readOnly)
                try store.save(value, for: service, label: account?.label ?? label, access: access, replacing: account)
            }
            token = ""
            dismiss()
        } catch { issue = ConnectionError.display(error) }
    }
}

private struct ConnectionToolList: View {
    @ObservedObject var store: ServiceConnections
    let server: MCPConnection
    @State private var tools: [ConnectedMCPTool]?
    @State private var query = ""
    @State private var issue: String?
    @State private var loading = false
    @State private var lookup: Task<Void, Never>?
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text(server.name).font(.title2.weight(.semibold)).lineLimit(1)
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.cancelAction)
            }
            Text(server.endpoint.absoluteString).textSelection(.enabled).font(.callout).foregroundStyle(.secondary)
                .lineLimit(2).truncationMode(.middle)
            Text("List tools requests the catalog from this server and uses its saved token when configured.")
                .foregroundStyle(.secondary).font(.callout).fixedSize(horizontal: false, vertical: true)
            HStack {
                Button("List tools", action: inspect).buttonStyle(.borderedProminent).disabled(loading)
                if loading { ProgressView().controlSize(.small) }
                if let tools {
                    Text("\(tools.count) available").foregroundStyle(.secondary)
                    Spacer()
                    TextField("Filter tools", text: $query).textFieldStyle(.roundedBorder).frame(width: 170)
                }
            }
            if let issue { Text(issue).foregroundStyle(.orange) }
            if let tools {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 10) {
                        let matches = tools.filter { query.isEmpty || $0.name.localizedStandardContains(query) || $0.description.localizedStandardContains(query) }
                        if matches.isEmpty { Text("No tools to show.").foregroundStyle(.secondary) }
                        ForEach(matches, id: \.name) { tool in
                            VStack(alignment: .leading, spacing: 5) {
                                Text(verbatim: tool.name).font(.system(.body, design: .monospaced).bold()).textSelection(.enabled)
                                if !tool.description.isEmpty {
                                    Text(verbatim: tool.description).font(.callout).foregroundStyle(.secondary)
                                        .fixedSize(horizontal: false, vertical: true)
                                }
                                if let required = tool.schema["required"] as? [String], !required.isEmpty {
                                    Text("Required inputs · " + required.joined(separator: ", ")).font(.caption).foregroundStyle(.secondary)
                                }
                            }.padding(12).frame(maxWidth: .infinity, alignment: .leading)
                                .background(WorkspacePalette.fill, in: RoundedRectangle(cornerRadius: 9))
                        }
                    }
                }.frame(height: 280)
            }
        }.frame(width: 450).padding(22)
        .onDisappear { lookup?.cancel() }
        .onChange(of: store.mcp) {
            if !store.mcp.contains(server) {
                lookup?.cancel()
                dismiss()
            }
        }
        .onReceive(DistributedNotificationCenter.default().publisher(for: Notification.Name("com.apple.screenIsLocked"))) { _ in
            lookup?.cancel()
            dismiss()
        }
    }

    private func inspect() {
        guard !loading, !Safety.screenLocked else { return }
        issue = nil
        loading = true
        tools = nil
        lookup = Task {
            defer { loading = false }
            do {
                let token = try store.token(for: server)
                let client = ConnectedMCPClient(endpoint: server.endpoint, token: token, checkBeforeRequest: {
                    guard !Safety.screenLocked, try store.token(for: server) == token else {
                        throw ConnectionError.settings("The server or its credential changed. Open it again in Connections.")
                    }
                })
                defer { client.close() }
                try await client.open()
                guard !Task.isCancelled, store.mcp.contains(server), !Safety.screenLocked else { return }
                let available = try await client.tools()
                guard !Task.isCancelled, store.mcp.contains(server), !Safety.screenLocked else { return }
                tools = try available.compactMap { tool in
                    let definition = try ConnectionJSON.object(tool.definition)
                    let safe = ConnectionJSON.redacted(definition, secrets: [token].compactMap { $0 })
                    guard safe["name"] as? String == tool.name else { return nil }
                    return try ConnectedMCPTool(safe)
                }
            } catch {
                if !Task.isCancelled { issue = ConnectionError.display(error) }
            }
        }
    }
}
