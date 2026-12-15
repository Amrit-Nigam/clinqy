import Foundation

/// Finder-launched apps usually lack the PATH set by the user's shell. Resolve launchers
/// without sourcing shell profiles, and use the same environment for probes and actual turns.
enum CLIEnvironment {
    private static let home = FileManager.default.homeDirectoryForCurrentUser.path
    private static let searchPaths: [String] = {
        var paths = (ProcessInfo.processInfo.environment["PATH"] ?? "").split(separator: ":")
            .map(String.init).filter { $0.hasPrefix("/") && !$0.contains("/node_modules/.bin") }
        paths += ["\(home)/.local/bin", "/opt/homebrew/bin", "/usr/local/bin", "\(home)/.npm-global/bin",
                  "\(home)/.bun/bin", "\(home)/.volta/bin", "\(home)/.asdf/shims", "\(home)/.local/share/mise/shims",
                  "\(home)/Library/pnpm", "\(home)/.claude/local", "/usr/bin", "/bin", "/usr/sbin", "/sbin"]
        let nvm = "\(home)/.nvm/versions/node"
        let versions = (try? FileManager.default.contentsOfDirectory(atPath: nvm)) ?? []
        paths += versions.filter { $0.hasPrefix("v") }.sorted {
            $0.compare($1, options: .numeric) == .orderedDescending
        }.map { "\(nvm)/\($0)/bin" }
        var seen = Set<String>()
        return paths.filter { seen.insert($0).inserted }
    }()

    static func resolve(_ name: String, explicit: String?) -> String? {
        func executable(_ path: String) -> Bool {
            var directory: ObjCBool = false
            return path.hasPrefix("/") && FileManager.default.isExecutableFile(atPath: path)
                && FileManager.default.fileExists(atPath: path, isDirectory: &directory) && !directory.boolValue
        }
        if let explicit, !explicit.isEmpty {
            let path = (explicit as NSString).expandingTildeInPath
            return executable(path) ? path : nil
        }
        return searchPaths.lazy.map { "\($0)/\(name)" }.first(where: executable)
    }

    static func child(for executable: String) -> [String: String] {
        var env = ProcessInfo.processInfo.environment
        let parent = URL(fileURLWithPath: executable).deletingLastPathComponent().path
        env["PATH"] = ([parent] + searchPaths.filter { $0 != parent }).joined(separator: ":")
        // Keep HOME, CODEX_HOME and CLAUDE_CONFIG_DIR. HTTP provider credentials and endpoints
        // must not silently override the CLI account selected in Clinqy.
        for name in ["OPENAI_API_KEY", "ANTHROPIC_API_KEY", "ANTHROPIC_AUTH_TOKEN", "CODEX_API_KEY",
                     "OPENAI_BASE_URL", "ANTHROPIC_BASE_URL", "OPENAI_COMPATIBLE_API_KEY", "OPENROUTER_API_KEY",
                     "GEMINI_API_KEY", "GOOGLE_API_KEY", "CLAUDECODE"] {
            env.removeValue(forKey: name)
        }
        return env
    }
}
