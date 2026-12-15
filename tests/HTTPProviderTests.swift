import Foundation
@main struct HTTPProviderTests {
    static func checkLogins() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("clinqy logins \(UUID())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer {
            try? FileManager.default.removeItem(at: directory)
            for name in ["CODEX", "CLAUDE", "PROVIDER"] { unsetenv("CLINQY_FIXTURE_" + name) }
        }
        func fixture(_ name: String, _ body: String) throws {
            let url = directory.appendingPathComponent(name)
            let script = """
            #!/bin/sh
            [ -z "$OPENAI_API_KEY$ANTHROPIC_API_KEY$OPENAI_BASE_URL" ] || exit 3
            [ "$CODEX_HOME" = "fixture-home" ] || exit 4
            \(body)
            """
            try script.write(to: url, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path)
            setenv("CLINQY_FIXTURE_" + name.uppercased(), url.path, 1)
        }
        let saved = ProcessInfo.processInfo.environment
        let fixtures = ["CODEX_HOME": "fixture-home", "OPENAI_API_KEY": "fake", "ANTHROPIC_API_KEY": "fake",
                        "OPENAI_BASE_URL": "http://localhost:4321/v1"]
        for (name, value) in fixtures { setenv(name, value, 1) }
        defer {
            for name in fixtures.keys {
                if let previous = saved[name] { setenv(name, previous, 1) } else { unsetenv(name) }
            }
        }
        setenv("CLINQY_FIXTURE_PROVIDER", "auto", 1)
        try fixture("claude", #"[ "$3 $4 $5" = "auth status --json" ] || exit 2; echo '{"loggedIn":false}'; exit 1"#)
        try fixture("codex", #"[ "$*" = "login status" ] || exit 2; echo 'Logged in using ChatGPT' >&2"#)
        Provider.refreshLogins()
        precondition(Provider.claudeCLI.login == .signedOut && !Provider.claudeCLI.isConfigured)
        precondition(Provider.codexCLI.login == .signedIn && Provider.current == .codexCLI)
        try fixture("claude", #"echo '{"loggedIn":true}'"#)
        Provider.refreshLogins(force: true)
        precondition(Provider.current == .claudeCLI)
        setenv("CLINQY_FIXTURE_PROVIDER", "codex-cli", 1)
        try fixture("claude", #"echo '{"loggedIn":false}'; exit 1"#)
        try fixture("codex", #"echo 'Not logged in' >&2; exit 1"#)
        Provider.refreshLogins(force: true)
        precondition(!Provider.codexCLI.isConfigured && Provider.current == .codexCLI)
        setenv("CLINQY_FIXTURE_PROVIDER", "auto", 1)
        precondition(Provider.current == .openai && Provider.compatible.key == nil)
        precondition(Provider.codexCLI.loginResult(status: 0, output: "Logged in using an API key") == .cliKey)
        precondition(Provider.claudeCLI.loginResult(status: 1, output: "bad configuration") == .unknown)
        precondition(CLIEnvironment.resolve("codex", explicit: directory.path) == nil)
        precondition(Provider.codexCLI.modelSetting == "CODEX_MODEL" && Provider.openai.modelSetting == "OPENAI_MODEL")
        print("PASS: terminal status, refresh, explicit selection, API isolation, auto fallback and model settings")
    }

    static func main() async throws {
        try checkLogins()
        let base = CommandLine.arguments[1]
        setenv("CLINQY_FAKE_TRANSPORT", "exec", 1)
        do {
            _ = try APIChat(provider: .codexCLI, system: "Text only", model: "fixture", requiresToolIsolation: true)
            preconditionFailure("Text-only feature accepted Codex exec")
        } catch { precondition(error.localizedDescription.contains("require Codex app-server")) }
        unsetenv("CLINQY_FAKE_TRANSPORT")
        let restricted = try APIChat(provider: .codexCLI, system: "Text only", model: "fixture", requiresToolIsolation: true)
        do {
            _ = try await restricted.send("Test no fallback", image: nil)
            preconditionFailure("Unverified transport accepted")
        } catch {
            precondition(restricted.effectiveTransport == "app-server")
            precondition(error.localizedDescription.contains("tool restrictions"))
        }
        restricted.close()
        print("PASS: text-only Codex transport rejects exec and never falls back")
        for mode in ["normal", "shrink", "compact", "oversize", "custom", "throttle", "header", "throttle-repeat", "quota"] {
            setenv("OPENAI_BASE_URL", base + "/" + mode, 1)
            let chat = try APIChat(provider: .openai, system: mode == "custom" ? "User-supplied instructions" : AgentPrompt.system, model: "gpt-test")
            let begun = Date()
            do {
                _ = try await chat.send("Preserve this exact task", image: "dGVzdA==")
                precondition(!["oversize", "custom", "throttle-repeat", "quota"].contains(mode), "unexpected success")
                if mode == "throttle" { precondition(Date().timeIntervalSince(begun) >= 0.29) }
                if mode == "header" { precondition(Date().timeIntervalSince(begun) >= 0.49) }
                if mode == "compact" { _ = try await chat.send("Next observation", image: nil) }
            } catch {
                precondition(["oversize", "custom", "throttle-repeat", "quota"].contains(mode), error.localizedDescription)
            }
            chat.close()
        }
        setenv("OPENAI_BASE_URL", base + "/cancel-wait", 1)
        let cancelChat = try APIChat(provider: .openai, system: AgentPrompt.system, model: "gpt-test")
        let waiting = Task { try await cancelChat.send("cancel delay", image: nil) }
        let clock = ContinuousClock()
        let readyBy = clock.now.advanced(by: .seconds(5))
        while true {
            let (body, _) = try await URLSession.shared.data(from: URL(string: base + "/inspect")!)
            let fixture = try JSONSerialization.jsonObject(with: body) as? [String: [[String: Any]]]
            if fixture?["cancel-wait"]?.count == 1 { break }
            precondition(clock.now < readyBy, "fixture did not receive the request")
            try await Task.sleep(for: .milliseconds(20))
        }
        let cancelledAt = Date()
        waiting.cancel()
        do { _ = try await waiting.value; preconditionFailure("retry delay ignored cancellation") }
        catch { precondition(Date().timeIntervalSince(cancelledAt) < 1) }
        cancelChat.close()
        let (data, _) = try await URLSession.shared.data(from: URL(string: base)!)
        let records = try JSONSerialization.jsonObject(with: data) as! [String: [[String: Any]]]
        for mode in ["throttle", "header"] {
            let rows = records[mode]!
            precondition(rows.count == 2)
            precondition(NSDictionary(dictionary: rows[0]).isEqual(to: rows[1]), "retry changed the rejected request")
        }
        precondition(records["throttle-repeat"]!.count == 3, "at most two transient retries")
        precondition(records["cancel-wait"]!.count == 1, "cancelled delay must not send another request")
        precondition(records["quota"]!.count == 1, "quota errors must not be retried")
        precondition(abs(HTTPRequestBudget.rateLimitDelay(status: 429, message: "Rate limit reached. Please try again in 1.602s.", retryAfter: nil, attempt: 0)! - 1.702) < 0.000001)
        precondition(abs(HTTPRequestBudget.rateLimitDelay(status: 429, message: "Rate limit reached. Please try again in 47.256s.", retryAfter: nil, attempt: 0)! - 47.356) < 0.000001)
        precondition(HTTPRequestBudget.rateLimitDelay(status: 429, message: "Rate limit reached. Please try again in 61s.", retryAfter: nil, attempt: 0) == nil)
        precondition(HTTPRequestBudget.rateLimitDelay(status: 429, message: "Rate limit reached", retryAfter: "61", attempt: 0) == nil)
        precondition(records["normal"]!.count == 1)
        precondition(records["normal"]![0]["max_completion_tokens"] as? Int == 2048)
        let shrink = records["shrink"]!
        precondition(shrink.count == 2 && shrink[1]["max_completion_tokens"] as? Int == 920)
        let shrinkBefore = shrink[0]["messages"] as! [[String: Any]], shrinkAfter = shrink[1]["messages"] as! [[String: Any]]
        precondition(NSArray(array: shrinkBefore).isEqual(to: shrinkAfter))
        let compact = records["compact"]!
        precondition(compact.count == 3)
        let first = compact[0]["messages"] as! [[String: Any]], second = compact[1]["messages"] as! [[String: Any]]
        precondition(first[0]["content"] as? String == AgentPrompt.system)
        precondition(second[0]["content"] as? String == AgentPrompt.compactControl)
        precondition(NSDictionary(dictionary: first[1]).isEqual(to: second[1]), "task and image must be preserved exactly")
        precondition((compact[2]["messages"] as! [[String: Any]])[0]["content"] as? String == AgentPrompt.compactControl)
        precondition(records["oversize"]!.count == 2, "only one compact retry")
        precondition(records["custom"]!.count == 1, "never rewrite unknown system instructions")
        precondition(HTTPRequestBudget.reducedOutput(status: 429, message: "Request too large on tokens per min: Limit 10000, Requested 11000", current: 2048, alreadyReduced: true) == nil)
        precondition(HTTPRequestBudget.reducedOutput(status: 429, message: "Rate limit reached", current: 2048, alreadyReduced: false) == nil)
        print("HTTP provider mock: output bounds, one-shot shrinking, compact first-turn retry, preserved evidence, bounded failures, throttle delay/header precedence, and cancellation passed")
    }
}
