import AppKit

/// Adds Clinqy as an MCP server to coding agents, keeping their other servers (the setup window and `Clinqy connect`).
enum AgentConnect {
    static let ids = ["claude", "codex", "agy", "cursor", "gemini", "windsurf"]

    static var exe: String {
        // The installed app, not a build folder that may move.
        let installed = "/Applications/Clinqy.app/Contents/MacOS/Clinqy"
        if let own = Bundle.main.executablePath, own.hasPrefix("/Applications/") { return own }
        return FileManager.default.isExecutableFile(atPath: installed) ? installed : (Bundle.main.executablePath ?? installed)
    }

    /// Connects one agent and says what was done.
    @discardableResult
    static func connect(_ id: String) throws -> String {
        switch id {
        case "claude", "claude-code", "claudecode":
            guard let claude = AgySession.claudePath else { throw fail("Claude Code isn't installed") }
            try run(claude, ["mcp", "add", "clinqy", "-s", "user", "--", exe, "mcp"], okIfContains: "already exists")
            return "Claude Code: added (claude mcp add clinqy)"
        case "agy", "antigravity":
            guard let agy = AgySession.agyPath else { throw fail("agy isn't installed") }
            try run(agy, ["mcp", "add", "clinqy", "--", exe, "mcp"], okIfContains: "already exists")
            return "agy: added (agy mcp add clinqy)"
        case "cursor":
            try addJSONServer(".cursor/mcp.json")
            return "Cursor: added to ~/.cursor/mcp.json"
        case "gemini", "gemini-cli":
            try addJSONServer(".gemini/settings.json")
            return "Gemini CLI: added to ~/.gemini/settings.json"
        case "windsurf":
            try addJSONServer(".codeium/windsurf/mcp_config.json")
            return "Windsurf: added to ~/.codeium/windsurf/mcp_config.json"
        case "codex":
            try addCodexServer()
            return "Codex: added to ~/.codex/config.toml"
        default:
            throw fail("I don't know the agent \(id.debugDescription). Choices: \(ids.joined(separator: ", "))")
        }
    }

    /// Explicit --skill installs the bundled entrypoint. Preserve an existing customized skill unless
    /// --replace-skill was requested; MCP connection itself never overwrites personal instructions.
    static func installSkill(_ id: String, replace: Bool) throws -> String {
        let directory: String
        switch id {
        case "claude", "claude-code", "claudecode": directory = ".claude/skills/clinqy"
        case "codex": directory = ".codex/skills/clinqy"
        default: throw fail("Skill installation supports claude and codex")
        }
        let file = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(directory + "/SKILL.md")
        if FileManager.default.fileExists(atPath: file.path) && !replace { return "Existing skill preserved at " + file.path + " (use --replace-skill to update it)" }
        let source = Bundle.main.resourceURL?.appendingPathComponent("skills/clinqy/SKILL.md")
        guard let source, let data = try? Data(contentsOf: source) else { throw fail("Bundled skill is unavailable; build the app with ./build.sh --bundle-only") }
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: file, options: .atomic)
        return "Installed skill at " + file.path
    }

    private static func fail(_ s: String) -> NSError { NSError(domain: "Clinqy", code: 1, userInfo: [NSLocalizedDescriptionKey: s]) }

    private static func run(_ path: String, _ args: [String], okIfContains: String) throws {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: path)
        p.arguments = args
        let out = Pipe()
        p.standardOutput = out
        p.standardError = out
        try p.run()
        p.waitUntilExit()
        let text = String(data: out.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        if p.terminationStatus != 0 && !text.contains(okIfContains) {
            throw fail(text.split(separator: "\n").first.map(String.init) ?? "Failed")
        }
    }

    /// Adds Clinqy under "mcpServers", keeping every other server and setting in the file.
    private static func addJSONServer(_ relative: String) throws {
        let url = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(relative)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        var root: [String: Any] = [:]
        if let data = try? Data(contentsOf: url), !data.isEmpty {
            guard let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                throw fail("\(relative) isn't a JSON object; left it alone")
            }
            root = obj
        }
        var servers = root["mcpServers"] as? [String: Any] ?? [:]
        servers["clinqy"] = ["command": exe, "args": ["mcp"]]
        root["mcpServers"] = servers
        let data = try JSONSerialization.data(withJSONObject: root, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
        try data.write(to: url, options: .atomic)
    }

    private static func addCodexServer() throws {
        let url = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".codex/config.toml")
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let old = (try? String(contentsOf: url, encoding: .utf8)) ?? ""
        if old.contains("[mcp_servers.clinqy]") { return }
        let block = "\n[mcp_servers.clinqy]\ncommand = \"\(exe)\"\nargs = [\"mcp\"]\n"
        try (old + block).write(to: url, atomically: true, encoding: .utf8)
    }
}

/// `Clinqy model | connect | settings | permissions | extension install | doctor`: setting Clinqy up from a terminal,
/// the same steps as the setup window. This is what the one-prompt install has a coding agent run.
@MainActor
enum SetupCommands {
    nonisolated static let names: Set<String> = ["model", "models", "connect", "settings", "config", "permissions", "doctor", "check", "extension", "update"]

    static func run(_ command: String, _ args: [String]) -> Never {
        if ["permissions", "doctor", "check", "extension"].contains(command),
           let issue = DesktopLaunch.relayIssue { exit(failed(issue)) }
        let code: Int32
        switch command {
        case "model", "models": code = model(args)
        case "connect": code = connect(args)
        case "settings", "config": code = settings(args)
        case "permissions": code = permissions()
        case "update": code = update(args)
        case "extension": code = args.first == "install" ? extensionInstall(args.dropFirst().first) : extensionOther(args)
        default: code = doctor()
        }
        exit(code)
    }

    // ── Model ──

    /// The names `Clinqy model <name>` takes, as in the setup window.
    private static let choices: [(name: String, choice: ModelChoice, what: String)] = [
        ("claude", .claude, "Claude Code (your Claude login)"),
        ("codex", .codex, "Codex CLI (your ChatGPT login)"),
        ("agy", .agy, "Antigravity CLI (your Google login)"),
        ("ollama", .ollama, "a local model with Ollama"),
        ("anthropic", .anthropic, "Anthropic API key"),
        ("openai", .openai, "OpenAI API key"),
        ("gemini", .gemini, "Gemini API key"),
        ("openrouter", .openrouter, "OpenRouter API key"),
        ("compatible", .compatible, "an OpenAI-compatible server"),
    ]

    private static var isAuto: Bool { Config.value("PROVIDER") == nil && Config.value("USE_AGY") == nil }

    private static func name(_ p: Provider) -> String { choices.first { $0.choice.provider == p }?.name ?? p.rawValue }

    /// nil when ready to try; otherwise what to do first.
    private static func notReady(_ p: Provider) -> String? {
        switch p {
        case .claudeCLI, .codexCLI, .agyCLI:
            guard p.cliPath != nil else { return "\(name(p)) isn't installed (or set \(name(p).uppercased())_PATH in the settings file)" }
            if p.login == .signedOut {
                return "\(p.displayName) isn't signed in. Run \(p == .codexCLI ? "codex login" : "claude auth login") in Terminal."
            }
            return p.login.ready ? nil : "Couldn't confirm the \(p.displayName) login. Check \(name(p)) \(p == .codexCLI ? "login status" : "auth status") in Terminal."
        case .ollama:
            let has = ["/opt/homebrew/bin/ollama", "/usr/local/bin/ollama", "/Applications/Ollama.app"].contains { FileManager.default.fileExists(atPath: $0) }
            return has ? nil : "Ollama isn't installed: https://ollama.com/download, then ollama pull qwen3-vl"
        case .compatible:
            return p.configuredBaseURL == nil ? "set OPENAI_COMPATIBLE_BASE_URL and LOCAL_MODEL in the settings file (Clinqy settings)" : nil
        default:
            return p.key == nil ? "no API key yet: run `Clinqy settings` and paste it after the \(ModelChoice.from(p).keyName ?? "key")= line" : nil
        }
    }

    private static func model(_ args: [String]) -> Int32 {
        Provider.refreshLogins()
        let first = args.first?.lowercased()
        let provider: Provider
        switch first {
        case nil:
            let p = Provider.current
            print("Clinqy uses: \(name(p)) (\(p.label)), model \(Brain.defaultModel(for: p))"
                  + (isAuto ? " — picked automatically (Clinqy model <name> to choose)" : ""))
            print("\nChoices (Clinqy model <name> [model-id], or Clinqy model auto):")
            for c in choices {
                let state = c.choice.provider.isCLI ? c.choice.provider.login.rawValue
                    : (notReady(c.choice.provider) == nil ? "ready" : "needs setup")
                print("  \(c.choice.provider == p ? "*" : " ") \(c.name.padding(toLength: 11, withPad: " ", startingAt: 0)) \(c.what.padding(toLength: 38, withPad: " ", startingAt: 0)) \(state)")
            }
            return 0
        case "test":
            provider = Provider.current
        case "auto":
            do { try Config.write(["PROVIDER": nil, "USE_AGY": nil]) } catch { return failed("couldn't save the settings file: \(error.localizedDescription)") }
            provider = Provider.current
            print("Clinqy picks what this Mac has (Claude Code, then Codex, then agy, then an API key): \(name(provider)).")
        case let n?:
            guard let c = choices.first(where: { $0.name == n })?.choice ?? ModelChoice(rawValue: n)
                    ?? Provider(rawValue: n).map(ModelChoice.from) else {
                return failed("I don't know the model \(n.debugDescription). Choices: \(choices.map(\.name).joined(separator: ", ")), auto")
            }
            var s: [String: String?] = ["PROVIDER": c.provider.rawValue, "USE_AGY": c == .agy ? "1" : nil]
            let id = args.count > 1 ? args[1] : nil
            if let id { s[c.provider.modelSetting] = id }
            if c == .ollama {
                s["LOCAL_MODEL"] = id ?? Config.value("LOCAL_MODEL") ?? "qwen3-vl"
                s[c.provider.baseURLSetting] = c.provider.baseURL
            }
            do { try Config.write(s) } catch { return failed("couldn't save the settings file: \(error.localizedDescription)") }
            provider = c.provider
            print("Clinqy now uses \(name(provider)) (saved in \(Config.fileURL.path)).")
        }
        if let fix = notReady(provider) {
            print("✗ Not ready: \(fix)\n  Then run: Clinqy model test")
            return 1
        }
        let modelID = Brain.defaultModel(for: provider)
        print("Checking that \(name(provider)) answers (model \(modelID))…")
        let started = Date()
        switch answers(provider, modelID) {
        case .success:
            print(String(format: "✓ It works (%.1f s).", Date().timeIntervalSince(started)))
            // A running Clinqy read the old setting when it started.
            if first != "test", appRunning { restartAppIfRunning() }
            return 0
        case .failure(let error):
            print("✗ It didn't answer: \(error.localizedDescription)")
            if provider.isCLI { print("  If you haven't yet, run `\(name(provider))` once in a terminal and log in, then: Clinqy model test") }
            return 1
        }
    }

    /// One real request through the provider, the same way a task sends one (90 s at most).
    private static func answers(_ p: Provider, _ model: String) -> Result<String, Error> {
        let sem = DispatchSemaphore(value: 0)
        nonisolated(unsafe) var result: Result<String, Error> = .failure(NSError(domain: "Clinqy", code: 1, userInfo: [NSLocalizedDescriptionKey: "no reply after 90 seconds"]))
        Task.detached {
            do {
                let s = try AgySession(system: "You are checking a connection. Reply with exactly one word: OK.", model: model, provider: p)
                defer { s.close() }
                let reply = try await s.send("Reply with OK.")
                result = .success(reply)
            } catch { result = .failure(error) }
            sem.signal()
        }
        _ = sem.wait(timeout: .now() + 90)
        return result
    }

    private static func restartAppIfRunning() {
        guard let app = DesktopLaunch.running else { return }
        guard !DesktopLaunch.isPreview, DesktopLaunch.matches(app.bundleURL), app.isFinishedLaunching else {
            print("Restart the running copy of Clinqy to use the new model.")
            return
        }
        guard app.terminate() else { print("Restart Clinqy to use the new model."); return }
        for _ in 0..<30 where !app.isTerminated { usleep(100_000) }
        guard app.isTerminated else { print("Reopen Clinqy after it finishes quitting."); return }
        openApp()
    }

    // ── Coding agents ──

    private static func connect(_ args: [String]) -> Int32 {
        let ids = args.filter { !$0.hasPrefix("--") }.flatMap { $0.split(separator: ",") }.map { $0.trimmingCharacters(in: .whitespaces).lowercased() }.filter { !$0.isEmpty }
        guard !ids.isEmpty else { return failed("usage: Clinqy connect <\(AgentConnect.ids.joined(separator: "|"))> ...") }
        var code: Int32 = 0
        for id in ids {
            do {
                print("✓ \(try AgentConnect.connect(id))")
                if args.contains("--skill") || args.contains("--replace-skill") {
                    print("✓ \(try AgentConnect.installSkill(id, replace: args.contains("--replace-skill")))")
                }
            } catch {
                print("✗ \(id): \(error.localizedDescription)")
                code = 1
            }
        }
        if code == 0 { print("Restart those agents to see Clinqy’s task and direct control tools (observe, act, wait, verify, release).") }
        return code
    }

    // ── Settings ──

    private static func settings(_ args: [String]) -> Int32 {
        let url = Config.fileURL
        if !FileManager.default.fileExists(atPath: url.path) {
            try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            let template = Bundle.main.url(forResource: "env", withExtension: "example").flatMap { try? String(contentsOf: $0, encoding: .utf8) }
            try? (template ?? "# Clinqy settings: KEY=value lines (see env.example in the repo)\n").write(to: url, atomically: true, encoding: .utf8)
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        }
        print(url.path)
        if !args.contains("--path") { NSWorkspace.shared.open(url) }
        return 0
    }

    // ── The running app: permissions and the browser extension ──

    private static func openApp() {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        p.arguments = DesktopLaunch.openArguments()
        do { try p.run() } catch { return }
        p.waitUntilExit()
    }

    private static var appRunning: Bool {
        DesktopLaunch.running != nil
    }

    /// Opens a clinqy:// link in the running app (starting it first), with the token only local programs can read.
    private static func link(_ host: String, _ query: [String: String] = [:]) -> Bool {
        guard DesktopLaunch.relayIssue == nil else { return false }
        if !appRunning {
            guard !DesktopLaunch.isPreview else { return false }
            openApp()
            for _ in 0..<50 where !appRunning { usleep(100_000) }
            usleep(1_500_000)
        }
        guard appRunning, DesktopLaunch.relayIssue == nil else { return false }
        let tokenURL = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".config/clinqy/cli-token")
        guard let token = try? String(contentsOf: tokenURL, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines) else { return false }
        var c = URLComponents()
        c.scheme = "clinqy"
        c.host = host
        c.queryItems = query.map { URLQueryItem(name: $0.key, value: $0.value) } + [URLQueryItem(name: "token", value: token)]
        guard let url = c.url else { return false }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        p.arguments = DesktopLaunch.openArguments(url: url)
        do { try p.run() } catch { return false }
        p.waitUntilExit()
        return p.terminationStatus == 0
    }

    /// The app's own view of its permissions and the extension (this process's permissions would be the terminal's).
    private static func status() -> [String: Any]? {
        let originalPID = DesktopLaunch.running?.processIdentifier
        let id = "s\(getpid())-\(Int.random(in: 1000...9999))"
        guard link("status", ["id": id]) else { return nil }
        let file = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("Clinqy/cli/\(id).json")
        for poll in 0..<60 {
            if let data = try? Data(contentsOf: file), let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                try? FileManager.default.removeItem(at: file)
                return obj
            }
            if DesktopLaunch.retryStatus(poll: poll, preview: DesktopLaunch.isPreview, originalPID: originalPID,
                                         currentPID: DesktopLaunch.running?.processIdentifier) {
                _ = link("status", ["id": id])
            }
            usleep(250_000)
        }
        return nil
    }

    private static func missing(_ s: [String: Any]) -> [String] {
        ((s["permissions"] as? [[String: Any]]) ?? []).filter { $0["granted"] as? Bool != true }.compactMap { $0["name"] as? String }
    }

    private static func permissions() -> Int32 {
        guard let s = status() else { return failed(DesktopLaunch.noStatusMessage) }
        let lacking = missing(s)
        if lacking.isEmpty { print("✓ All permissions are on."); return 0 }
        guard link("permissions") else { return failed(DesktopLaunch.noStatusMessage) }
        print("Clinqy needs: \(lacking.joined(separator: ", ")).")
        print("I asked macOS for them: turn each one on for Clinqy in System Settings → Privacy & Security.")
        if lacking.contains("Screen Recording") {
            print("If macOS requests a restart, reopen this copy of Clinqy and run its permissions check again.")
        }
        return 1
    }

    private static func extensionOther(_ args: [String]) -> Int32 {
        if args.first == "reload" { return link("reload-extension") ? 0 : 1 }
        print("usage: Clinqy extension install [chrome|arc|brave|edge]")
        return 2
    }

    /// Clinqy loads its own extension (extensions page → Developer mode → Load unpacked), then waits until it connects.
    private static func extensionInstall(_ browser: String?) -> Int32 {
        guard let s = status() else { return failed(DesktopLaunch.noStatusMessage) }
        func connected(_ status: [String: Any]) -> Bool {
            guard let browser else { return status["extension"] as? Bool == true }
            let names = ["chrome": "Google Chrome", "arc": "Arc", "brave": "Brave Browser", "edge": "Microsoft Edge"]
            let name = names[browser.lowercased()] ?? browser
            return (status["browserConnections"] as? [String] ?? []).contains { $0.caseInsensitiveCompare(name) == .orderedSame }
        }
        if connected(s) { print("✓ The browser extension is already connected."); return 0 }
        let lacking = missing(s).filter { $0 != "Automation (System Events)" }
        guard lacking.isEmpty else {
            return failed("Clinqy needs these permissions before it can add the extension: \(lacking.joined(separator: ", ")). Run: Clinqy permissions")
        }
        print("Clinqy is adding its extension to \(browser ?? "your browser"): it moves the mouse for a minute, so hands off.")
        guard link("extension-install", browser.map { ["browser": $0] } ?? [:]) else { return failed("couldn't reach Clinqy") }
        for _ in 0..<60 {
            sleep(3)
            if let now = status() {
                if connected(now) { print("✓ The browser extension is connected."); return 0 }
                if let err = now["extensionInstall"] as? String, !err.isEmpty { return failedExtension(err, s) }
            }
        }
        return failedExtension("it didn't connect within 3 minutes", s)
    }

    private static func failedExtension(_ why: String, _ s: [String: Any]) -> Int32 {
        let folder = s["extensionFolder"] as? String ?? "~/Library/Application Support/Clinqy/extension"
        print("✗ Couldn't add the extension by itself (\(why)). By hand: open your browser's extensions page (chrome://extensions),")
        print("  turn on Developer mode, click Load unpacked and pick this folder: \(folder)")
        return 1
    }

    // ── Updates ──

    /// `Clinqy update [--check]`: is a newer Clinqy for Mac out? Without --check, installs it and reopens Clinqy.
    private static func update(_ args: [String]) -> Int32 {
        guard !DesktopLaunch.isPreview || args.contains("--check") else {
            return failed("Local previews can only check for updates. Use the installed app to update Clinqy.")
        }
        let sem = DispatchSemaphore(value: 0)
        nonisolated(unsafe) var found: Result<Updater.Release?, Error> = .success(nil)
        Task.detached { do { found = .success(try await Updater.newestRelease()) } catch { found = .failure(error) }; sem.signal() }
        sem.wait()
        let release: Updater.Release
        switch found {
        case .failure(let e): return failed("couldn't check for updates: \(e.localizedDescription)")
        case .success(let r?) where Updater.isNewer(r.version, than: Updater.current): release = r
        case .success(let r): print("✓ Clinqy \(Updater.current) is the newest\(r.map { " (latest release: \($0.version))" } ?? "")."); return 0
        }
        print("Clinqy \(release.version) is out (this is \(Updater.current)): \(release.page.absoluteString)")
        if args.contains("--check") { return 0 }
        let target = URL(fileURLWithPath: args.firstIndex(of: "--to").flatMap { args.indices.contains($0 + 1) ? args[$0 + 1] : nil }
                         ?? "/Applications/Clinqy.app")
        let runningTarget = NSRunningApplication.runningApplications(withBundleIdentifier: "com.amritnigam.clinqy")
            .first { $0.processIdentifier != getpid() && $0.bundleURL == target }
        if runningTarget != nil {
            guard let current = status() else { return failed("the running app could not confirm it is idle; finish its tasks and quit it before updating") }
            let jobs = current["backgroundJobs"] as? [[String: Any]] ?? []
            guard current["foregroundRunning"] as? Bool != true, jobs.isEmpty else {
                return failed("Clinqy is running tasks. Finish or stop them before installing the update.")
            }
        }
        print("Downloading…")
        nonisolated(unsafe) var staged: Result<URL, Error> = .failure(NSError(domain: "Clinqy", code: 1))
        Task.detached { do { staged = .success(try await Updater.download(release)) } catch { staged = .failure(error) }; sem.signal() }
        sem.wait()
        switch staged {
        case .failure(let e): return failed("the update failed: \(e.localizedDescription)")
        case .success(let app):
            let running = NSRunningApplication.runningApplications(withBundleIdentifier: "com.amritnigam.clinqy").first { $0.processIdentifier != getpid() && $0.bundleURL == target }
            // The download may outlast a new task starting; check again before terminating the app.
            if running != nil {
                guard let current = status(), current["foregroundRunning"] as? Bool != true,
                      (current["backgroundJobs"] as? [[String: Any]] ?? []).isEmpty else {
                    try? FileManager.default.removeItem(at: app.deletingLastPathComponent())
                    return failed("Clinqy is no longer idle. The installed app was left unchanged; finish its tasks before updating.")
                }
            }
            do { try Updater.swapInAndReopen(app, replacing: target, waitingFor: running?.processIdentifier, reopen: running != nil) } catch {
                try? FileManager.default.removeItem(at: app.deletingLastPathComponent())
                return failed("couldn't install it: \(error.localizedDescription)")
            }
            running?.terminate()
            // The swap runs once the old app has quit; wait for it so this command ends with the new version in place.
            for _ in 0..<150 {
                usleep(200_000)
                let v = NSDictionary(contentsOf: target.appendingPathComponent("Contents/Info.plist"))?["CFBundleShortVersionString"] as? String
                if v == release.version { print("✓ Installed Clinqy \(release.version) at \(target.path)\(running != nil ? " and reopened it" : "").") ; return 0 }
            }
            return failed("the new version didn't land at \(target.path) within 30 s")
        }
    }

    // ── Doctor ──

    private static func doctor() -> Int32 {
        Provider.refreshLogins()
        var ok = true
        let p = Provider.current
        if let fix = notReady(p) { ok = false; print("✗ Model: \(name(p)): \(fix)") } else {
            print("✓ Model: \(name(p)), model \(Brain.defaultModel(for: p))\(isAuto ? " (picked automatically)" : "") — `Clinqy model test` checks it answers")
        }
        if var s = status() {
            // Just started (or restarted): the extension takes a few seconds to reconnect.
            for _ in 0..<5 where s["extension"] as? Bool != true {
                sleep(2)
                s = status() ?? s
            }
            let lacking = missing(s)
            if lacking.isEmpty { print("✓ Permissions: all on") } else { ok = false; print("✗ Permissions missing: \(lacking.joined(separator: ", ")) — run: Clinqy permissions") }
            if s["backgroundUsesExtension"] as? Bool == true,
               s["backgroundBrowserConnected"] as? Bool != true {
                ok = false
                let browser = s["backgroundBrowser"] as? String ?? "configured browser"
                print("✗ Background browser: connect the Clinqy extension in \(browser). A connection in another browser does not satisfy this route.")
            }
            for permission in s["permissions"] as? [[String: Any]] ?? [] where permission["granted"] as? Bool != true {
                if let purpose = permission["purpose"] as? String {
                    print("  · " + (permission["name"] as? String ?? "Permission") + " enables: " + purpose)
                }
            }
            let extensionStates = s["extensionStatuses"] as? [[String: Any]] ?? []
            for state in extensionStates {
                let browser = state["browser"] as? String ?? "Browser"
                if state["compatible"] as? Bool == true {
                    print("✓ " + browser + " extension: compatible (" + (state["version"] as? String ?? "?") + ")")
                } else {
                    ok = false
                    let have = state["build"] as? String ?? "Unknown"
                    let expected = state["expectedBuild"] as? String ?? "current app build"
                    print("✗ " + browser + " extension build: " + have + "; expected " + expected + ". Reload Clinqy in this browser's extensions page. If it stays outdated, reinstall the extension bundled with this app.")
                }
            }
            if let error = s["taskStorageError"] as? String, !error.isEmpty { ok = false; print("✗ Task recovery: " + error) }
            if let count = s["recoveryTasks"] as? Int, count > 0 { print("· \(count) interrupted or restored tasks are available in Tasks & Recovery.") }
            if s["nativeBackgroundEnabled"] as? Bool == true {
                print(s["nativeBackgroundInputAvailable"] as? Bool == true
                    ? "· Native background input is enabled for supported targets; application compatibility still varies."
                    : "· Native background input is enabled but unavailable on this macOS; unsupported operations require foreground access.")
            }
            if s["extension"] as? Bool == true { if extensionStates.isEmpty { print("✓ Browser extension: connected (build details unavailable)") } } else {
                ok = false
                print("✗ Browser extension: not connected — run: Clinqy extension install")
            }
        } else {
            ok = false
            print("✗ Clinqy app: " + DesktopLaunch.noStatusMessage)
        }
        let onPath = FileManager.default.isExecutableFile(atPath: FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".local/bin/clinqy").path)
        print(onPath ? "✓ The clinqy command: ~/.local/bin/clinqy" : "· The clinqy command: not on the PATH yet (Clinqy installs it when it starts)")
        print(ok ? "Everything's ready. Tap ⌃⌥ (Control + Option) and ask something." : "Fix the ✗ lines above, then run: Clinqy doctor")
        return ok ? 0 : 1
    }

    private static func failed(_ s: String) -> Int32 {
        print("✗ \(s)")
        return 1
    }
}
