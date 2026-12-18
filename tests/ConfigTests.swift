import Foundation

@main struct ConfigTests {
    static func main() throws {
        let fm = FileManager.default
        let directory = fm.temporaryDirectory.appendingPathComponent("clinqy-config-\(UUID())", isDirectory: true)
        defer { try? fm.removeItem(at: directory) }
        let file = directory.appendingPathComponent("env")
        var checks = 0
        func check(_ ok: Bool, _ message: String) { precondition(ok, message); checks += 1 }
        func contents() throws -> String { try String(contentsOf: file, encoding: .utf8) }
        func rejected(_ updates: [String: String?]) -> Bool {
            do { try Config.writeFile(updates, at: file); return false } catch { return true }
        }
        try Config.writeFile(["EXAMPLE": "first"], at: file)
        check(try contents() == "EXAMPLE=first\n", "first run creates the file")
        let attributes = try fm.attributesOfItem(atPath: file.path)
        check((attributes[.posixPermissions] as? NSNumber)?.intValue == 0o600, "settings owner only")
        let old = "# Keep this\r\nTELEGRAM_CHAT_ID=1\r\nTELEGRAM_CHAT_ID=2\r\nOTHER=a=b\r\n  EXAMPLE =old\r\nEXAMPLE=another\r\n"
        try old.write(to: file, atomically: true, encoding: .utf8)
        try Config.writeFile(["TELEGRAM_CHAT_ID": nil, "EXAMPLE": "new", "ADDED": "yes"], at: file)
        let expected = "# Keep this\nOTHER=a=b\nEXAMPLE=new\nADDED=yes\n"
        check(try contents() == expected, "clear all duplicate values and preserve unrelated entries")
        check(rejected(["EXAMPLE": "token\nOTHER=unsafe"]), "reject newline")
        check(rejected(["X=malformed": "value"]), "reject malformed key")
        check(rejected(["EXAMPLE": "a\u{0}b"]), "reject null")
        check(try contents() == expected, "preserve file on validation failure")
        for (provider, scoped) in [("ollama", "OLLAMA_BASE_URL"), ("openai-compatible", "OPENAI_COMPATIBLE_BASE_URL")] {
            let legacy = "PROVIDER=\(provider)\nOPENAI_BASE_URL=http://localhost:1234/v1\nOPENAI_API_KEY=fixture\n"
            try legacy.write(to: file, atomically: true, encoding: .utf8)
            try Config.writeFile(["PROVIDER": "openai"], at: file)
            let migrated = try contents()
            check(!migrated.contains("OPENAI_BASE_URL=") && migrated.contains("\(scoped)=http://localhost:1234/v1"),
                  "legacy local URL stays with its provider")
            check(migrated.contains("OPENAI_API_KEY=fixture"), "switching leaves saved keys alone")
        }
        let broken = Data([255, 255, 225])
        try broken.write(to: file)
        check(rejected(["EXAMPLE": "new"]), "refuse malformed encoding")
        check(try Data(contentsOf: file) == broken, "preserve malformed input")
        let original = directory.appendingPathComponent("original")
        try fm.moveItem(at: file, to: original)
        try fm.createSymbolicLink(at: file, withDestinationURL: original)
        check(rejected(["EXAMPLE": "new"]), "refuse to replace symbolic links")
        check(try Data(contentsOf: original) == broken, "leave link target alone")
        print("PASS: \(checks) settings file checks")
    }
}
