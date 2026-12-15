import Foundation
import CryptoKit
import Darwin

/// A local, deterministic overview. Repository text never becomes instructions, markup,
/// an execution path, a script body on screen or a request to a model.
struct ProjectOverview: Sendable {
    struct Evidence: Sendable {
        let path: String
        let detail: String
        let digest: String
    }

    let folder: URL
    let entry: String?
    let declared: Bool
    let scripts: [String]
    let manager: String?
    let files: [Evidence]
    let rules: [String]
    let limited: Bool

    var command: String? {
        guard let manager, let key = scripts.first(where: { $0 == "dev" || $0 == "start" }) else { return nil }
        return "\(manager) run \(key)"
    }
}

enum ProjectWalkthroughReader {
    enum Failure: String, Error {
        case folder = "Choose a readable local project folder. Linked folders and generated directories are skipped."
        case manifest = "The selected folder needs a readable package.json under 512 KB. Choose the JavaScript or TypeScript package itself."
        case invalid = "The package.json file could not be parsed. Check its JSON and choose the folder again."
        case changed = "The project changed during inspection. Choose the folder again to refresh the overview."
    }

    private static let limit = 512 * 1024
    private static let extensions = ["ts", "tsx", "js", "jsx", "mjs", "cjs"]
    private static let candidates = ["src/main", "src/index", "index", "main"].flatMap { stem in
        extensions.map { stem + "." + $0 }
    }

    private struct File {
        let text: String
        let digest: String
    }

    /// Open relative to the selected directory descriptor. Refuse aliases through
    /// any symlink component and reject hard links, devices and unbounded input.
    private static func read(_ path: String, root: Int32, device: dev_t) throws -> File? {
        try Task.checkCancellation()
        guard !path.hasPrefix("/"), !path.split(separator: "/").contains("..") else { return nil }
        let fd = openat(root, path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW_ANY | O_NONBLOCK)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_dev == device, info.st_nlink == 1,
              info.st_mode & S_IFMT == S_IFREG, info.st_size > 0, info.st_size <= limit else { return nil }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
        guard let bytes = try? handle.read(upToCount: Int(info.st_size)), bytes.count == info.st_size,
              !bytes.contains(0), let text = String(data: bytes, encoding: .utf8) else { return nil }
        var after = stat()
        guard fstat(fd, &after) == 0, after.st_size == info.st_size,
              after.st_ctimespec.tv_sec == info.st_ctimespec.tv_sec,
              after.st_ctimespec.tv_nsec == info.st_ctimespec.tv_nsec else { throw Failure.changed }
        return File(text: text, digest: SHA256.hash(data: bytes).prefix(6).map { String(format: "%02x", $0) }.joined())
    }

    static func inspect(_ folder: URL) throws -> ProjectOverview {
        let excluded = ["node_modules", "dist", "build", "vendor", "coverage"]
        guard folder.isFileURL, folder.host == nil || folder.host == "localhost",
              !folder.pathComponents.contains(where: { $0.hasPrefix(".") || excluded.contains($0.lowercased()) }) else {
            throw Failure.folder
        }
        let root = open(folder.path, O_RDONLY | O_CLOEXEC | O_DIRECTORY | O_NOFOLLOW_ANY)
        guard root >= 0 else { throw Failure.folder }
        defer { close(root) }
        var identity = stat()
        guard fstat(root, &identity) == 0 else { throw Failure.folder }
        func file(_ path: String) throws -> File? {
            try read(path, root: root, device: identity.st_dev)
        }
        guard let manifest = try file("package.json") else { throw Failure.manifest }
        guard let json = try? JSONSerialization.jsonObject(with: Data(manifest.text.utf8)) as? [String: Any] else {
            throw Failure.invalid
        }
        let definitions = json["scripts"] as? [String: Any] ?? [:]
        let scripts = ["dev", "start", "build", "test", "lint", "typecheck"].filter {
            guard let command = definitions[$0] as? String else { return false }
            return !command.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
        let managerName = (json["packageManager"] as? String)?.components(separatedBy: "@").first ?? "npm"
        let manager = ["npm", "pnpm", "yarn", "bun"].contains(managerName) ? managerName : nil
        let names = scripts.isEmpty ? "No standard scripts detected." : "Scripts found · " + scripts.joined(separator: ", ")
        var evidence: [ProjectOverview.Evidence] = [.init(path: "package.json", detail: names, digest: manifest.digest)]
        let declared = (json["main"] as? String).map { $0.hasPrefix("./") ? String($0.dropFirst(2)) : $0 }
        var entry: String?
        var limited = false
        let first = declared.flatMap { candidates.contains($0) ? [$0] : nil } ?? []
        for path in first + candidates where entry == nil {
            guard let source = try file(path) else { continue }
            entry = path
            evidence.append(.init(path: path, detail: declared == path ? "Declared in package.json → main." : "Conventional startup filename. Check the project's build settings.", digest: source.digest))
            let imports = try localImports(source.text)
            let prefix = path.hasPrefix("src/") ? "src/" : ""
            var seen = Set([path])
            for (name, line) in imports.prefix(12) {
                if evidence.count >= 8 { limited = true; break }
                let names = name.contains(".") ? [name] : extensions.map { name + "." + $0 }
                for sibling in names {
                    let target = prefix + sibling
                    guard !seen.contains(target), let dependency = try file(target) else { continue }
                    seen.insert(target)
                    evidence.append(.init(path: target, detail: "Local import in \(path) · line \(line)", digest: dependency.digest))
                    break
                }
            }
            limited = limited || imports.count > 12
        }
        let directories = entry?.hasPrefix("src/") == true ? ["", "src/"] : [""]
        var rules = [String]()
        for directory in directories {
            for name in ["AGENTS.md", "CLAUDE.md"] {
                let path = directory + name
                // Only report presence. The walkthrough performs no operations on behalf of a project.
                let descriptor = openat(root, path, O_RDONLY | O_CLOEXEC | O_NONBLOCK | O_NOFOLLOW_ANY)
                if descriptor >= 0 {
                    defer { close(descriptor) }
                    var info = stat()
                    if fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
                       info.st_dev == identity.st_dev, info.st_nlink == 1 { rules.append(path) }
                }
            }
        }
        return ProjectOverview(folder: folder, entry: entry, declared: entry != nil && entry == declared,
                               scripts: scripts, manager: manager, files: evidence, rules: rules, limited: limited)
    }

    /// Single-line sibling imports only. Never follow hidden files, paths from
    /// other folders, unrecognized extensions or likely credential modules.
    private static func localImports(_ source: String) throws -> [(String, Int)] {
        let pattern = #"^\s*import\s+(?:[^'";\n]*\s+from\s*)?['"]\./([A-Za-z][A-Za-z0-9_-]{0,62}(?:\.(?:ts|tsx|js|jsx|mjs|cjs))?)['"]"#
        let regex = try NSRegularExpression(pattern: pattern)
        let skip = ["secret", "password", "token", "auth", "config", "key", "cert", "private", "env", "credential", "generated", "bundle"]
        var found: [(String, Int)] = []
        var line = 0
        source.enumerateLines { value, stop in
            line += 1
            guard value.utf8.count <= 1024, let match = regex.firstMatch(in: value, range: NSRange(value.startIndex..., in: value)),
                  let range = Range(match.range(at: 1), in: value) else { return }
            let name = String(value[range])
            guard !skip.contains(where: name.lowercased().contains) else { return }
            found.append((name, line))
            stop = found.count >= 13
        }
        return found
    }
}
