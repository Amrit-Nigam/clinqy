import Foundation

/// Which model service answers: a coding CLI you're already logged into (Claude Code, the default; Antigravity CLI / agy;
/// Codex) or a provider's HTTP API with your own key. Set PROVIDER in ~/.config/clinqy/env (`Clinqy model <name>`); with
/// none set, prefer signed-in CLIs, followed by agy, then an available API key.
enum Provider: String, CaseIterable {
    case claudeCLI = "claude-cli", agyCLI = "agy-cli", codexCLI = "codex-cli"
    case anthropic, openai, gemini, openrouter, ollama, compatible = "openai-compatible"

    var displayName: String {
        switch self {
        case .claudeCLI: return "Claude Code"
        case .agyCLI: return "Antigravity CLI"
        case .codexCLI: return "Codex CLI"
        case .anthropic: return "Anthropic API"
        case .openai: return "OpenAI API"
        case .gemini: return "Google Gemini"
        case .openrouter: return "OpenRouter"
        case .ollama: return "Ollama"
        case .compatible: return "OpenAI-compatible API"
        }
    }

    var isConfigured: Bool {
        switch self {
        case .claudeCLI, .agyCLI, .codexCLI: return login.ready
        case .anthropic, .openai, .gemini, .openrouter: return key != nil
        case .ollama: return true
        case .compatible: return configuredBaseURL != nil
        }
    }

    static var isManagedByEnvironment: Bool {
        let env = ProcessInfo.processInfo.environment
        return env["PROVIDER"] != nil || env["USE_AGY"] != nil ||
            CommandLine.arguments.contains(where: { ["--agy", "--agy-cli", "--claude", "--claude-cli", "--codex", "--codex-cli"].contains($0) })
    }

    /// Flag switch: set via --agy command line flag, USE_AGY=1/true, or PROVIDER=agy-cli.
    static var useAgy: Bool {
        if CommandLine.arguments.contains("--agy") || CommandLine.arguments.contains("--agy-cli") { return true }
        if CommandLine.arguments.contains("--claude") || CommandLine.arguments.contains("--claude-cli") { return false }
        if ProcessInfo.processInfo.environment["PROVIDER"] != nil { return false }
        if let val = Config.value("USE_AGY")?.lowercased() {
            return ["1", "true", "yes", "on"].contains(val)
        }
        if let raw = Config.value("PROVIDER")?.lowercased() {
            return ["agy", "agy-cli", "antigravity", "gemini-cli"].contains(raw)
        }
        return false
    }

    enum Login: String {
        case missing = "Not installed"
        case checking = "Checking login…"
        case signedOut = "Sign in required"
        case signedIn = "Signed in"
        case cliKey = "CLI API key"
        case unknown = "Login unverified"
        case installed = "Installed"

        var ready: Bool { self == .signedIn || self == .cliKey || self == .installed }
    }

    /// Ask the installed client for status. Clinqy never opens its credential files or Keychain items.
    /// Only the result is cached, keyed by executable. Concurrent UI reads share one in-flight probe.
    private final class LoginCache: @unchecked Sendable {
        private let lock = NSLock()
        private var path = ""
        private var value = Login.checking
        private var checked = Date.distantPast
        private var pending: DispatchGroup?

        func read(_ provider: Provider, path executable: String, force: Bool = false) -> (Login, DispatchGroup?) {
            lock.withLock {
                if executable != path {
                    path = executable
                    value = .checking
                    pending = nil
                }
                if let pending { return (value, pending) }
                guard force || value == .checking || Date().timeIntervalSince(checked) > 60 else { return (value, nil) }
                let group = DispatchGroup()
                group.enter()
                pending = group
                Task.detached(priority: .utility) {
                    defer { group.leave() }
                    let args = provider == .claudeCLI
                        ? ["--setting-sources", "", "auth", "status", "--json"] : ["login", "status"]
                    let result = await ProcessRunner.run(executable, args, timeout: 5, outputLimit: 4096,
                                                        environment: CLIEnvironment.child(for: executable))
                    let login = provider.loginResult(status: result.status, output: result.output)
                    self.lock.withLock {
                        guard self.pending === group else { return }
                        self.value = login
                        self.checked = Date()
                        self.pending = nil
                    }
                }
                return (value, group)
            }
        }
    }

    func loginResult(status: Int32, output: String) -> Login {
        guard status == 0 || status == 1 else { return .unknown }
        if self == .claudeCLI {
            guard let object = try? JSONSerialization.jsonObject(with: Data(output.utf8)) as? [String: Any],
                  let loggedIn = object["loggedIn"] as? Bool else { return .unknown }
            guard loggedIn else { return .signedOut }
            guard status == 0 else { return .unknown }
            return object["authMethod"] as? String == "api_key" ? .cliKey : .signedIn
        }
        if output.localizedCaseInsensitiveContains("not logged in") { return .signedOut }
        guard status == 0 else { return .unknown }
        return output.localizedCaseInsensitiveContains("API key") ? .cliKey : .signedIn
    }

    private static let logins: [Provider: LoginCache] = [.claudeCLI: LoginCache(), .codexCLI: LoginCache()]

    var login: Login {
        guard let path = cliPath else { return .missing }
        return Self.logins[self]?.read(self, path: path).0 ?? .installed
    }

    /// Use only off the UI thread or from a standalone setup command. Both probes run in parallel.
    static func refreshLogins(force: Bool = false) {
        let checks = logins.compactMap { provider, cache -> DispatchGroup? in
            guard let path = provider.cliPath else { return nil }
            return cache.read(provider, path: path, force: force).1
        }
        let deadline = DispatchTime.now() + 6
        for group in checks { _ = group.wait(timeout: deadline) }
    }

    static func refreshLoginsAsync(force: Bool = false) async {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                refreshLogins(force: force)
                continuation.resume()
            }
        }
    }

    private static var selected: Provider? {
        if CommandLine.arguments.contains("--agy") || CommandLine.arguments.contains("--agy-cli") { return .agyCLI }
        if CommandLine.arguments.contains("--claude") || CommandLine.arguments.contains("--claude-cli") { return .claudeCLI }
        if CommandLine.arguments.contains("--codex") || CommandLine.arguments.contains("--codex-cli") { return .codexCLI }
        if useAgy { return .agyCLI }
        if let raw = Config.value("PROVIDER")?.lowercased() {
            switch raw {
            case "agy", "agy-cli", "antigravity", "gemini-cli": return .agyCLI
            case "claude", "claude-code", "cli": return .claudeCLI
            case "codex": return .codexCLI
            case "gpt", "chatgpt": return .openai
            case "google": return .gemini
            case "compatible", "custom": return .compatible
            default: if let p = Provider(rawValue: raw) { return p }
            }
        }
        return nil
    }

    static var resolvingAutomaticChoice: Bool {
        selected == nil && (Provider.claudeCLI.login == .checking || Provider.codexCLI.login == .checking)
    }

    static var current: Provider {
        if let selected { return selected }
        let claude = Provider.claudeCLI.login
        let codex = Provider.codexCLI.login
        if claude.ready { return .claudeCLI }
        if codex.ready { return .codexCLI }
        // Don't route a first request to a paid HTTP API while local account checks are pending.
        if claude == .checking { return .claudeCLI }
        if codex == .checking { return .codexCLI }
        if AgySession.agyPath != nil { return .agyCLI }
        if let api = [Provider.anthropic, .openai, .gemini, .openrouter].first(where: { $0.key != nil }) { return api }
        return claude == .missing && codex != .missing ? .codexCLI : .claudeCLI
    }

    var cliPath: String? {
        switch self {
        case .agyCLI: return AgySession.agyPath
        case .claudeCLI: return AgySession.claudePath
        case .codexCLI: return CLIEnvironment.resolve("codex", explicit: Config.value("CODEX_PATH"))
        default: return nil
        }
    }

    var modelSetting: String {
        switch self {
        case .ollama, .compatible: return "LOCAL_MODEL"
        case .codexCLI: return "CODEX_MODEL"
        case .agyCLI: return "AGY_MODEL"
        case .claudeCLI: return "CLAUDE_MODEL"
        default: return rawValue.uppercased() + "_MODEL"
        }
    }

    var isCLI: Bool { self == .agyCLI || self == .claudeCLI || self == .codexCLI }

    var key: String? {
        let names: [String]
        switch self {
        case .agyCLI, .claudeCLI, .codexCLI, .ollama: return nil
        case .anthropic: names = ["ANTHROPIC_API_KEY"]
        case .openai: names = ["OPENAI_API_KEY"]
        case .gemini: names = ["GEMINI_API_KEY", "GOOGLE_API_KEY"]
        case .openrouter: names = ["OPENROUTER_API_KEY"]
        case .compatible: names = ["OPENAI_COMPATIBLE_API_KEY"]
        }
        return names.lazy.compactMap { Config.value($0) }.first { !$0.isEmpty }
    }

    /// The model id for one of the app's names for a model ("sonnet" for the agent, "haiku" for the fast helper,
    /// "opus" for `--model opus`). Anything else is taken as the provider's own model id.
    func model(_ name: String) -> String {
        let alias = name.lowercased()
        let tier = ["haiku": 0, "sonnet": 1, "opus": 2][alias]
        guard let tier else { return name }
        switch self {
        // The ids `agy models` lists (1.4.7): the same Claude tiers as everywhere else, with Gemini Flash (which takes
        // --effort; the Claude ids refuse it) as the fast helper. gemini-3.1-pro, the old "opus", isn't a model agy knows.
        case .agyCLI: return ["gemini-3.8-flash", "claude-sonnet-4-6", "claude-opus-4-6-thinking"][tier]
        case .claudeCLI: return alias == "haiku" ? "claude-haiku-5-5" : name
        // The CLIs pick their own default model for your account; only an explicit model id is passed on. The fast
        // helper is the exception: the CLI default is the account's largest model (gpt-6.1-sol), which made every
        // "fast" step slower than the lead. CODEX_FAST_MODEL overrides the small tier.
        case .codexCLI:
            guard alias == "haiku" else { return "" }
            let fast = Config.value("CODEX_FAST_MODEL")?.trimmingCharacters(in: .whitespaces) ?? ""
            return fast.isEmpty ? "gpt-6-luna" : fast
        case .anthropic: return ["claude-haiku-5-5", "claude-sonnet-5-5", "claude-opus-5-5"][tier]
        case .openrouter: return ["anthropic/claude-haiku-5.5", "anthropic/claude-sonnet-5.5", "anthropic/claude-opus-5.5"][tier]
        case .openai: return ["gpt-5.6-luna", "gpt-5.6-terra", "gpt-5.6-sol"][tier]
        case .gemini: return ["gemini-3.5-flash-lite", "gemini-3.6-flash", "gemini-3.6-flash"][tier]
        case .ollama, .compatible: return Config.value("LOCAL_MODEL") ?? "qwen3-vl"
        }
    }

    var label: String {
        switch self {
        case .claudeCLI: return "Claude Code CLI: \(AgySession.claudePath ?? "❌ not found")"
        case .agyCLI: return "Antigravity CLI (agy): \(AgySession.agyPath ?? "❌ not found")"
        case .codexCLI: return "Codex CLI: \(cliPath ?? "❌ not found")"
        case .ollama: return "Ollama (\(baseURL))"
        case .compatible: return "OpenAI-compatible API (\(baseURL)\(key == nil ? ", no key" : ""))"
        default: return "\(rawValue) API (\(key == nil ? "❌ no key" : "key set"))"
        }
    }

    var baseURLSetting: String {
        switch self {
        case .compatible: return "OPENAI_COMPATIBLE_BASE_URL"
        case .ollama: return "OLLAMA_BASE_URL"
        default: return "OPENAI_BASE_URL"
        }
    }

    var configuredBaseURL: String? {
        if let value = Config.value(baseURLSetting), !value.isEmpty { return value }
        // A legacy override from the shell applies only to the active local endpoint.
        let selected = Config.value("PROVIDER")?.lowercased()
        if (self == .ollama && selected == "ollama") ||
            (self == .compatible && ["compatible", "custom", "openai-compatible"].contains(selected ?? "")) {
            return Config.value("OPENAI_BASE_URL")
        }
        return nil
    }

    var baseURL: String {
        let explicit = configuredBaseURL.map { $0.hasSuffix("/") ? String($0.dropLast()) : $0 }
        switch self {
        case .openai: return explicit ?? "https://api.openai.com/v1"
        case .openrouter: return "https://openrouter.ai/api/v1"
        case .ollama: return explicit ?? "http://localhost:11434/v1"
        case .compatible: return explicit ?? "http://localhost:1234/v1"
        case .anthropic: return Config.value("ANTHROPIC_BASE_URL") ?? "https://api.anthropic.com"
        case .gemini: return "https://generativelanguage.googleapis.com/v1beta"
        case .agyCLI, .claudeCLI, .codexCLI: return ""
        }
    }
}

/// One conversation over a provider's HTTP API or configured Codex transport. App-server keeps a live
/// model-only thread; the compatibility exec transport sends the exchange again on each turn.
final class APIChat: @unchecked Sendable {
    private typealias Turn = ConversationBudget.Turn

    private let provider: Provider
    private let key: String?
    private let system: String
    private let model: String
    private let effort: String
    /// The reasoning effort that was asked for (argument or configuration); nil when none was, so a CLI's own default stands.
    private let requestedEffort: String?
    private let requestedModel: String
    private var transport: String
    private let codexServer: CodexAppServer?
    /// CODEX_TRANSPORT was set, so a failing app-server is reported rather than swapped for exec.
    private let transportExplicit: Bool
    /// Text-only features cannot use exec: a read-only process could still read other files.
    private let requiresToolIsolation: Bool
    /// Starts the app-server thread with the full rules as soon as the session exists (Brain keeps one warm), so the
    /// first turn finds Codex already holding the context instead of paying ~2 s of launch, checks and thread setup.
    /// Startup only: no inference, so a failure here can still fall back to exec without repeating a turn.
    private var codexPrimed: Task<Void, Error>?
    private let lock = NSLock()
    private var turns: [Turn] = []
    private var inFlight: Task<String, Error>?
    private var closed = false
    /// Set after the provider rejected the reasoning setting for this model, so later turns leave it out.
    private var plain = false
    private var outputTokenLimit = 8_192
    private var compactControlSystem = false

    init(provider: Provider, system: String, model: String, effort: String? = nil, requiresToolIsolation: Bool = false) throws {
        self.requiresToolIsolation = requiresToolIsolation
        let key = provider.key
        let executable = provider.cliPath
        if provider.isCLI, executable == nil {
            let pathEnv = provider == .codexCLI ? "CODEX_PATH" : provider == .agyCLI ? "AGY_PATH" : "CLAUDE_PATH"
            throw AgySession.BrainError.failed("\(provider.rawValue): not found. Install it, or set \(pathEnv) in ~/.config/clinqy/env")
        }
        if key == nil, !provider.isCLI, provider != .ollama, provider != .compatible {
            throw AgySession.BrainError.failed("No API key for \(provider.rawValue). Add it to ~/.config/clinqy/env (see the README).")
        }
        self.provider = provider
        self.key = key
        self.system = system
        if system.hasPrefix(AgentPrompt.system) || system.hasPrefix(AgentPrompt.compactControl) { outputTokenLimit = HTTPRequestBudget.controlOutputTokens }
        self.model = provider.model(model)
        let asked = effort ?? Config.value("AGY_EFFORT") ?? Config.value("CLAUDE_EFFORT")
        requestedEffort = asked.map { $0.lowercased() }.flatMap { $0.isEmpty ? nil : $0 }
        requestedModel = model
        self.effort = (asked ?? "low").lowercased()
        // App-server by default: one live thread, so a turn costs ~2 s instead of a fresh `codex exec` (~8 s) that also
        // loads the user's plugins, AGENTS.md and memories. Unset + a CLI that fails its startup checks → exec (see request).
        let configuredTransport = Config.value("CODEX_TRANSPORT")?.trimmingCharacters(in: .whitespaces).lowercased()
        let explicit = configuredTransport?.isEmpty == false
        transportExplicit = explicit
        let transport = explicit ? configuredTransport! : "app-server"
        if provider == .codexCLI, !["exec", "app-server"].contains(transport) {
            throw AgySession.BrainError.failed("CODEX_TRANSPORT must be exec or app-server")
        }
        if requiresToolIsolation && provider == .codexCLI && transport != "app-server" {
            throw AgySession.BrainError.failed("Text-only answers require Codex app-server. Set CODEX_TRANSPORT=app-server or choose another provider.")
        }
        self.transport = provider == .codexCLI ? transport : "http"
        if provider == .codexCLI, transport == "app-server", let executable {
            codexServer = CodexAppServer(executable: executable, system: system, model: provider.model(model),
                                         effort: ModelRoute.codexEffort(requestedEffort))
        } else {
            codexServer = nil
        }
        if let codexServer { codexPrimed = Task { try await codexServer.validateConfiguration() } }
        let route = self.route
        DispatchQueue.main.async { Agent.writeLog(route.summary) }
    }

    var effectiveTransport: String { lock.withLock { transport } }

    /// The session's effective configuration (see ModelRoute): requested vs resolved vs sent.
    var route: ModelRoute {
        let sent: String?
        switch provider {
        case .codexCLI: sent = ModelRoute.codexEffort(requestedEffort)
        case .gemini: sent = ModelRoute.geminiLevel(effort)
        case .openai: sent = ModelRoute.openAIEffort(model: model, effort: effort)
        default: sent = nil
        }
        let images: String
        let tools: String
        let transport = effectiveTransport
        switch (provider, transport) {
        case (.codexCLI, "app-server"):
            images = "per-turn (the thread keeps earlier turns; each screenshot is sent once)"
            tools = "none (environments empty, features/MCP/web search verified disabled)"
        case (.codexCLI, _):
            images = "latest-only (text transcript replayed each turn, newest screenshot attached)"
            tools = "none requested (exec, read-only sandbox)"
        default:
            images = "latest-only (earlier screenshots replaced by a note)"
            tools = "none"
        }
        return ModelRoute(provider: provider.rawValue, requestedModel: requestedModel, resolvedModel: model,
                          requestedEffort: requestedEffort, sentEffort: sent, transport: transport,
                          imageHistory: images, tools: tools)
    }

    var isAlive: Bool { lock.withLock { !closed } }

    func close() {
        lock.lock()
        closed = true
        let task = inFlight
        lock.unlock()
        task?.cancel()
        if let codexServer { Task { await codexServer.close() } }
    }

    func send(_ text: String, image: String?, partial: (@Sendable (String) -> Void)? = nil) async throws -> String {
        let started = ProcessInfo.processInfo.systemUptime
        let task = try lock.withLock { () throws -> Task<String, Error> in
            if closed { throw ClaudeSession.BrainError.died }
            if inFlight != nil { throw ClaudeSession.BrainError.busy }
            turns.append(Turn(user: true, text: text, image: image))
            turns = ConversationBudget.compact(turns)
            let task = Task { try await self.complete(partial: partial) }
            inFlight = task
            return task
        }
        do {
            let reply = try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
            lock.withLock { turns.append(Turn(user: false, text: reply, image: nil)); inFlight = nil }
            return reply
        } catch {
            // Drop the unanswered turn so the conversation still alternates.
            lock.withLock { if turns.last?.user == true { turns.removeLast() }; inFlight = nil }
            if Task.isCancelled || error is CancellationError { throw CancellationError() }
            if (error as? URLError)?.code == .timedOut || (error as? CodexAppServer.Failure)?.timedOut == true
                || ((error as? URLError)?.code == .cancelled && ProcessInfo.processInfo.systemUptime - started >= 120) {
                throw ClaudeSession.BrainError.timeout
            }
            if (error as? URLError)?.code == .cancelled { throw ClaudeSession.BrainError.died }
            throw error
        }
    }

    private func complete(partial: (@Sendable (String) -> Void)?) async throws -> String {
        // Only the newest screenshot is sent again: older ones cost tokens on every turn and are out of date anyway.
        let history = lock.withLock { () -> [Turn] in
            let lastImage = turns.lastIndex { $0.image != nil }
            return turns.enumerated().map { i, t in
                var t = t
                if t.image != nil, i != lastImage { t.image = nil; t.text = "[earlier screenshot omitted]\n" + t.text }
                return t
            }
        }
        let deadline = ProcessInfo.processInfo.systemUptime + 120
        do {
            return try await request(history, deadline: deadline, plain: lock.withLock { plain }, partial: partial)
        } catch ClaudeSession.BrainError.failed(let message) where message.hasPrefix("HTTP 400") && [.openai, .gemini].contains(provider) && !lock.withLock({ plain }) {
            lock.withLock { plain = true }
            return try await request(history, deadline: deadline, plain: true, partial: partial)
        }
    }

    private func request(_ history: [Turn], deadline: TimeInterval, plain: Bool, partial: (@Sendable (String) -> Void)?) async throws -> String {
        if provider == .codexCLI {
            if let codexServer, let latest = history.last, lock.withLock({ transport }) == "app-server" {
                if let primed = lock.withLock({ codexPrimed }) {
                    // Startup checks only (protocol, tool isolation): nothing has been sent to the model yet, so when
                    // the transport wasn't chosen explicitly, falling back to exec here can't repeat a turn.
                    do {
                        try await primed.value
                    } catch where !requiresToolIsolation && !transportExplicit && !(error is CancellationError) {
                        let reason = error.localizedDescription
                        lock.withLock { transport = "exec" }
                        DispatchQueue.main.async { Agent.writeLog("codex app-server unavailable (\(reason)); using exec for this session") }
                        return try await runCLI(history)
                    } catch where requiresToolIsolation && !(error is CancellationError) {
                        throw AgySession.BrainError.failed("Couldn’t verify Codex tool restrictions. No request was sent. Check Codex app-server or change providers.")
                    }
                }
                // Only new input goes to the persistent thread. Never auto-fallback/replay a failed turn.
                let reply = try await codexServer.send(latest.text, image: latest.image, partial: partial)
                UsageStore.record(provider: provider, model: model)
                return reply
            }
            return try await runCLI(history)
        }
        let usingCompactSystem = lock.withLock { compactControlSystem }
        let requestSystem = usingCompactSystem ? AgentPrompt.compactControl : system
        var req: URLRequest
        var body: [String: Any]
        switch provider {
        case .anthropic:
            req = URLRequest(url: URL(string: provider.baseURL + "/v1/messages")!)
            req.setValue(key, forHTTPHeaderField: "x-api-key")
            req.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version")
            var messages: [[String: Any]] = history.map { t in
                var content: [[String: Any]] = []
                if let image = t.image {
                    content.append(["type": "image", "source": ["type": "base64", "media_type": "image/jpeg", "data": image]])
                }
                content.append(["type": "text", "text": t.text])
                return ["role": t.user ? "user" : "assistant", "content": content]
            }
            // Cache the conversation so far: each turn then only pays for what's new.
            if var last = messages.popLast(), var content = last["content"] as? [[String: Any]], !content.isEmpty {
                content[content.count - 1]["cache_control"] = ["type": "ephemeral"]
                last["content"] = content
                messages.append(last)
            }
            body = [
                "model": model, "max_tokens": 8192, "messages": messages,
                "system": [["type": "text", "text": requestSystem, "cache_control": ["type": "ephemeral"]]],
            ]
        case .gemini:
            req = URLRequest(url: URL(string: "\(provider.baseURL)/models/\(model):generateContent")!)
            req.setValue(key, forHTTPHeaderField: "x-goog-api-key")
            let contents: [[String: Any]] = history.map { t in
                var parts: [[String: Any]] = []
                if let image = t.image { parts.append(["inlineData": ["mimeType": "image/jpeg", "data": image]]) }
                parts.append(["text": t.text])
                return ["role": t.user ? "user" : "model", "parts": parts]
            }
            var generation: [String: Any] = ["maxOutputTokens": 8192]
            if !plain { generation["thinkingConfig"] = ["thinkingLevel": ModelRoute.geminiLevel(effort)] }
            body = ["systemInstruction": ["parts": [["text": requestSystem]]], "contents": contents, "generationConfig": generation]
        case .openai, .openrouter, .ollama, .compatible:
            req = URLRequest(url: URL(string: provider.baseURL + "/chat/completions")!)
            if let key { req.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization") }
            if provider == .openrouter { req.setValue("Clinqy", forHTTPHeaderField: "X-Title") }
            var messages: [[String: Any]] = [["role": "system", "content": requestSystem]]
            for t in history {
                if let image = t.image {
                    messages.append(["role": "user", "content": [
                        ["type": "image_url", "image_url": ["url": "data:image/jpeg;base64,\(image)"]],
                        ["type": "text", "text": t.text],
                    ]])
                } else {
                    messages.append(["role": t.user ? "user" : "assistant", "content": t.text])
                }
            }
            body = ["model": model, "messages": messages]
            if provider == .openai { body["max_completion_tokens"] = lock.withLock { outputTokenLimit } }
            if !plain, provider == .openai, let level = ModelRoute.openAIEffort(model: model, effort: effort) {
                body["reasoning_effort"] = level
            }
        case .agyCLI, .claudeCLI, .codexCLI:
            throw ClaudeSession.BrainError.failed("\(provider.rawValue) isn't an HTTP provider")
        }
        // Streaming transport also forwards cumulative text to the validated early-action parser.
        if provider == .gemini {
            req.url = URL(string: "\(provider.baseURL)/models/\(model):streamGenerateContent?alt=sse")
        } else { body["stream"] = true }
        if provider == .openai { body["stream_options"] = ["include_usage": true] }
        req.httpMethod = "POST"
        req.timeoutInterval = max(0.1, deadline - ProcessInfo.processInfo.systemUptime)
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try JSONSerialization.data(withJSONObject: body)

        var received = try await URLSession.shared.bytes(for: req)
        var transientRetries = 0, reducedOutput = false
        while let http = received.1 as? HTTPURLResponse, [429, 503].contains(http.statusCode) {
            // Inspect explicit request-too-large errors before deciding to repeat a rejected request.
            let errorBytes = received.0
            let expiry = DispatchWorkItem { errorBytes.task.cancel() }
            DispatchQueue.global().asyncAfter(deadline: .now() + max(0, deadline - ProcessInfo.processInfo.systemUptime), execute: expiry)
            var data = Data()
            do {
                defer { expiry.cancel(); errorBytes.task.cancel() }
                for try await byte in errorBytes {
                    guard data.count < 64_000 else { throw ClaudeSession.BrainError.failed("Oversized model error response") }
                    data.append(byte)
                }
            }
            let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
            let message = (json?["error"] as? [String: Any])?["message"] as? String
                ?? (json?["error"] as? String) ?? String(decoding: data.prefix(300), as: UTF8.self)
            if provider == .openai, HTTPRequestBudget.isOversizedTPM(status: http.statusCode, message: message) {
                let current = body["max_completion_tokens"] as? Int ?? HTTPRequestBudget.controlOutputTokens
                guard let smaller = HTTPRequestBudget.reducedOutput(status: http.statusCode, message: message,
                    current: current, alreadyReduced: reducedOutput) else {
                    if !usingCompactSystem, history.count == 1, history[0].user, system == AgentPrompt.system {
                        // Only the known control catalog can be replaced. Keep the user's entire task
                        // and image; no completed action/history exists on this first rejected turn.
                        lock.withLock { compactControlSystem = true }
                        return try await request(history, deadline: deadline, plain: plain, partial: partial)
                    }
                    throw ClaudeSession.BrainError.failed("HTTP 429 from openai: " + message
                        + " Clinqy cannot fit this request by reducing output alone; task instructions and observation were preserved.")
                }
                reducedOutput = true
                body["max_completion_tokens"] = smaller
                lock.withLock { outputTokenLimit = min(outputTokenLimit, smaller) }
                req.httpBody = try JSONSerialization.data(withJSONObject: body)
            } else {
                guard transientRetries < 2 else {
                    throw ClaudeSession.BrainError.failed("HTTP \(http.statusCode) from \(provider.rawValue): \(message)")
                }
                let delay: Double
                if http.statusCode == 429 {
                    guard let retry = HTTPRequestBudget.rateLimitDelay(status: http.statusCode, message: message,
                        retryAfter: http.value(forHTTPHeaderField: "Retry-After"), attempt: transientRetries) else {
                        throw ClaudeSession.BrainError.failed("HTTP 429 from \(provider.rawValue): \(message)")
                    }
                    delay = retry
                } else {
                    // Preserve the existing bounded unavailable-server retry, distinct from token throttling.
                    let requested = http.value(forHTTPHeaderField: "Retry-After").flatMap(Double.init)
                    delay = min(8, max(0.2, requested ?? pow(2, Double(transientRetries))))
                }
                guard ProcessInfo.processInfo.systemUptime + delay < deadline else { throw ClaudeSession.BrainError.timeout }
                transientRetries += 1
                try await Task.sleep(for: .seconds(delay))
            }
            try Task.checkCancellation()
            guard ProcessInfo.processInfo.systemUptime < deadline else { throw ClaudeSession.BrainError.timeout }
            req.timeoutInterval = max(0.1, deadline - ProcessInfo.processInfo.systemUptime)
            received = try await URLSession.shared.bytes(for: req)
        }
        let (bytes, response) = received
        let expiry = DispatchWorkItem { bytes.task.cancel() }
        DispatchQueue.global().asyncAfter(deadline: .now() + max(0, deadline - ProcessInfo.processInfo.systemUptime), execute: expiry)
        defer { expiry.cancel(); bytes.task.cancel() }
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        let isStream = response.mimeType?.contains("event-stream") == true || response.mimeType?.contains("ndjson") == true
        if (200..<300).contains(status), isStream {
            var events = ServerEvents(), stream = ModelStream()
            var lastDelivery = DispatchTime.now().uptimeNanoseconds
            var wireBytes = 0
            for try await byte in bytes {
                if wireBytes % 4_096 == 0 { try Task.checkCancellation() }
                wireBytes += 1
                guard wireBytes <= 4_000_000 else { throw ClaudeSession.BrainError.failed("Model stream exceeded the response budget") }
                if let event = try events.byte(byte), try stream.consume(event) {
                    let now = DispatchTime.now().uptimeNanoseconds
                    if now - lastDelivery > 20_000_000 { partial?(stream.text); lastDelivery = now }
                }
            }
            if let event = events.flush() { _ = try stream.consume(event) }
            guard stream.finished, !stream.text.isEmpty else { throw ClaudeSession.BrainError.failed("Model stream ended before a complete answer") }
            partial?(stream.text)
            UsageStore.record(provider: provider, model: model, inputTokens: stream.inputTokens, outputTokens: stream.outputTokens)
            return stream.text
        }
        // Compatible servers may ignore streaming. Keep their JSON response path without issuing a second request.
        var data = Data()
        for try await byte in bytes {
            if data.count >= 4_000_000 { throw ClaudeSession.BrainError.failed("Model response exceeded the response budget") }
            data.append(byte)
        }
        let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        guard (200..<300).contains(status) else {
            let error = json?["error"] as? [String: Any]
            let message = error?["message"] as? String ?? (json?["error"] as? String) ?? String(decoding: data.prefix(300), as: UTF8.self)
            throw ClaudeSession.BrainError.failed("HTTP \(status) from \(provider.rawValue): \(message)")
        }
        let text: String?
        switch provider {
        case .anthropic:
            text = (json?["content"] as? [[String: Any]])?.compactMap { $0["text"] as? String }.joined()
        case .gemini:
            let parts = ((json?["candidates"] as? [[String: Any]])?.first?["content"] as? [String: Any])?["parts"] as? [[String: Any]]
            text = parts?.filter { $0["thought"] as? Bool != true }.compactMap { $0["text"] as? String }.joined()
        default:
            let message = (json?["choices"] as? [[String: Any]])?.first?["message"] as? [String: Any]
            text = message?["content"] as? String
        }
        guard let text, !text.isEmpty else {
            throw ClaudeSession.BrainError.failed("Empty reply from \(provider.rawValue) (\(model))")
        }
        let usage = Self.reportedUsage(json, provider: provider)
        UsageStore.record(provider: provider, model: model, inputTokens: usage.input, outputTokens: usage.output)
        return text
    }

    private static func reportedUsage(_ json: [String: Any]?, provider: Provider) -> (input: Int?, output: Int?) {
        guard let json else { return (nil, nil) }
        let usage = json["usage"] as? [String: Any]
        let metadata = json["usageMetadata"] as? [String: Any]
        func int(_ value: Any?) -> Int? { (value as? NSNumber)?.intValue }
        switch provider {
        case .anthropic:
            return (int(usage?["input_tokens"]), int(usage?["output_tokens"]))
        case .gemini:
            return (int(metadata?["promptTokenCount"]), int(metadata?["candidatesTokenCount"]))
        default:
            return (int(usage?["prompt_tokens"]), int(usage?["completion_tokens"]))
        }
    }

    /// Explicit compatibility transport for CLIs without the model-only app-server protocol.
    /// Each turn runs once with the conversation so far; failed app-server turns never enter this path.
    private func runCLI(_ history: [Turn]) async throws -> String {
        guard !requiresToolIsolation else {
            throw AgySession.BrainError.failed("Text-only mode can’t use Codex exec.")
        }
        guard let path = provider.cliPath else { throw ClaudeSession.BrainError.notInstalled }
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("clinqy-\(provider.rawValue)-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let imageURL = dir.appendingPathComponent("screen.jpg")
        let hasImage = history.last?.image.flatMap { Data(base64Encoded: $0) }.map { (try? $0.write(to: imageURL)) != nil } ?? false
        let lastURL = dir.appendingPathComponent("last.txt")

        var transcript = "<instructions>\n\(system)\n</instructions>\n\n"
        for t in history { transcript += t.user ? "<user>\n\(t.text)\n</user>\n\n" : "<assistant>\n\(t.text)\n</assistant>\n\n" }
        transcript += "Write only the assistant's next reply to the last <user> turn, following <instructions>. Don't run commands or edit files."

        var args = ["exec", "--skip-git-repo-check", "--sandbox", "read-only", "--color", "never", "--output-last-message", lastURL.path]
        if hasImage { args += ["--image", imageURL.path] }
        if !model.isEmpty { args += ["--model", model] }
        // Only an explicitly configured effort is forwarded; otherwise the CLI keeps its own default.
        if let level = ModelRoute.codexEffort(requestedEffort) { args += ["-c", "model_reasoning_effort=\"\(level)\""] }
        args.append("-")

        let promptURL = dir.appendingPathComponent("prompt.txt")
        try Data(transcript.utf8).write(to: promptURL, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: promptURL.path)
        // A fixed shell wrapper feeds stdin without putting a long/private transcript in process arguments.
        // exec preserves ProcessRunner's group leader, so cancellation/deadlines terminate CLI descendants too.
        let command = ["-c", "prompt_file=$1; shift; exec \"$@\" < \"$prompt_file\"", "clinqy-model", promptURL.path, path] + args
        let output = await ProcessRunner.run("/bin/sh", command, timeout: 120, outputLimit: 4_000_000, directory: dir,
                                             environment: CLIEnvironment.child(for: path))
        try Task.checkCancellation()
        guard output.status == 0 else { throw ClaudeSession.BrainError.failed("\(provider.rawValue) exited \(output.status): \(output.output.suffix(400))") }
        if let size = try? lastURL.resourceValues(forKeys: [.fileSizeKey]).fileSize, size > 4_000_000 {
            throw ClaudeSession.BrainError.failed("Model response exceeded the response budget")
        }

        let reply = (try? String(contentsOf: lastURL, encoding: .utf8)) ?? output.output
        let text = reply.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { throw ClaudeSession.BrainError.failed("Empty reply from \(provider.rawValue)") }
        UsageStore.record(provider: provider, model: model)
        return text
    }
}
