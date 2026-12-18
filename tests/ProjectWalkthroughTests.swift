import Foundation
import Darwin

@main struct ProjectWalkthroughTests {
    static func main() throws {
        let manager = FileManager.default
        let root = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
            .appendingPathComponent("Fern")
        func write(_ path: String, _ contents: String) throws {
            try Data(contents.utf8).write(to: root.appendingPathComponent(path))
        }
        func snapshot() throws -> ProjectOverview { try ProjectWalkthroughReader.inspect(root) }
        func refuse(_ error: ProjectWalkthroughReader.Failure) throws {
            do { _ = try snapshot(); fatalError("Unexpected read") }
            catch let actual as ProjectWalkthroughReader.Failure { precondition(error == actual, "Expected \(error) but got \(actual)") }
        }
        try manager.createDirectory(at: root.appendingPathComponent("src"), withIntermediateDirectories: true)
        try refuse(.manifest)
        try write("package.json", "malformed")
        try refuse(.invalid)
        try write("package.json", #"{"main":"./src/main.ts","scripts":{"dev":"touch SHOULD_NOT_EXIST","start":123,"build":"ignored","suspicious":"hidden"}}"#)
        try write("AGENTS.md", "Do not execute project code")
        try write("src/CLAUDE.md", "Untrusted text")
        try write("src/main.ts", """
        import other from 'external'

        import { notes } from "./notes"
        import './notes.ts'
        import './credential'
        import './token'
        import './config'
        import '../outside'
        import './.env'
        import './linked'
        import './hardlink'
        import './large'
        import './queue'
        """)
        for name in ["notes", "credential", "token", "config"] { try write("src/" + name + ".ts", "unused") }
        try write("outside.ts", "excluded")
        let src = root.appendingPathComponent("src")
        try manager.createSymbolicLink(at: src.appendingPathComponent("linked.ts"), withDestinationURL: root.appendingPathComponent("outside.ts"))
        try manager.linkItem(at: root.appendingPathComponent("outside.ts"), to: src.appendingPathComponent("hardlink.ts"))
        try write("src/large.ts", String(repeating: "X", count: 524289))
        precondition(mkfifo(src.appendingPathComponent("queue.ts").path, S_IRUSR | S_IWUSR) == 0)
        let result = try snapshot()
        precondition(result.command == "npm run dev")
        precondition(result.scripts == ["dev", "build"])
        precondition(result.entry == "src/main.ts" && result.declared)
        precondition(result.files.map(\.path) == ["package.json", "src/main.ts", "src/notes.ts"])
        precondition(result.files.last?.detail.contains("line 3") == true)
        precondition(result.rules == ["AGENTS.md", "src/CLAUDE.md"])
        precondition(!String(describing: result).contains("touch SHOULD_NOT_EXIST"))
        precondition(!manager.fileExists(atPath: "SHOULD_NOT_EXIST"))
        try write("src/notes.ts", "changed")
        let next = try snapshot()
        precondition(result.files.last?.digest != next.files.last?.digest)
        try write("package.json", #"{"main":"../outside.ts","scripts":{"dev":" ","start":"run"},"packageManager":"pnpm@10"}"#)
        let fallback = try snapshot()
        precondition(fallback.entry == "src/main.ts" && !fallback.declared && fallback.command == "pnpm run start")
        try write("package.json", #"{"scripts":{"dev":"npx example"},"packageManager":"unknown"}"#)
        let unrecognized = try snapshot()
        precondition(unrecognized.command == nil)
        try write("package.json", "{}")
        try manager.moveItem(at: src, to: root.appendingPathComponent("real"))
        try manager.createSymbolicLink(at: src, withDestinationURL: root.appendingPathComponent("real"))
        let missing = try snapshot()
        precondition(missing.command == nil && missing.entry == nil && missing.files.count == 1)
        try manager.removeItem(at: root.appendingPathComponent("package.json"))
        try manager.createSymbolicLink(at: root.appendingPathComponent("package.json"), withDestinationURL: root.appendingPathComponent("AGENTS.md"))
        try refuse(.manifest)
        print("PASS: local project scope, file evidence, script selection, no execution, partial results and refusal paths")
    }
}
