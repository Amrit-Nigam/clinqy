import CryptoKit
import Darwin
import Foundation

/// Manages only Clinqy's copies in Application Support. Browser profiles may point at
/// other directories, so an extension handshake alone never authorizes replacing files.
enum BundledBrowserExtension {
    struct Preparation {
        let folder: URL
        let changed: Bool
    }

    enum Failure: LocalizedError {
        case missingBundle, unrecognized, customized, changed, replacement(URL)

        var errorDescription: String? {
            switch self {
            case .missingBundle: return "This build doesn’t contain the browser extension."
            case .unrecognized: return "The browser extension contains unexpected files."
            case .customized: return "The Clinqy extension folders contain custom files. Load the extension from this app’s Resources folder."
            case .changed: return "The extension folder changed while it was being prepared. Try again."
            case .replacement(let backup): return "Couldn’t restore the previous extension folder. Its files are still at \(backup.path)."
            }
        }
    }

    private static let marker = ".clinqy-bundled.json"
    private typealias Fingerprints = [String: String]

    static var defaultFolder: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Clinqy/extension", isDirectory: true)
    }

    static func prepare(installMissing: Bool) throws -> Preparation? {
        guard let bundle = Bundle.main.url(forResource: "extension", withExtension: nil) else {
            if installMissing, (try? fingerprints(defaultFolder)) != nil {
                return Preparation(folder: defaultFolder, changed: false)
            }
            if installMissing { throw Failure.missingBundle }
            return nil
        }
        return try prepare(from: bundle, at: defaultFolder, installMissing: installMissing)
    }

    static func prepare(from bundle: URL, at primary: URL, installMissing: Bool) throws -> Preparation? {
        let expected = try fingerprints(bundle)
        let parent = primary.deletingLastPathComponent()
        guard parent.resolvingSymlinksInPath().path == parent.standardizedFileURL.path else { throw Failure.customized }
        let alternate = parent.appendingPathComponent("extension-managed", isDirectory: true)
        var available: URL?
        for folder in [primary, alternate] {
            var info = stat()
            guard lstat(folder.path, &info) == 0 else {
                if available == nil, errno == ENOENT { available = folder }
                continue
            }
            guard info.st_mode & S_IFMT == S_IFDIR, let current = try? fingerprints(folder) else { continue }
            let seal = folder.appendingPathComponent(marker)
            if current == expected {
                if installMissing, !exists(seal) { try JSONEncoder().encode(current).write(to: seal, options: .withoutOverwriting) }
                return Preparation(folder: folder, changed: false)
            }
            guard let saved = try? readSeal(seal), saved == current else { continue }
            return try install(bundle, at: folder, expected: expected, replacing: current)
        }
        guard installMissing else { return nil }
        guard let available else { throw Failure.customized }
        return try install(bundle, at: available, expected: expected, replacing: nil)
    }

    private static func install(_ bundle: URL, at destination: URL, expected: Fingerprints,
                                replacing previous: Fingerprints?) throws -> Preparation {
        let fm = FileManager.default
        let parent = destination.deletingLastPathComponent()
        try fm.createDirectory(at: parent, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        guard parent.resolvingSymlinksInPath().path == parent.standardizedFileURL.path else { throw Failure.customized }
        let temporary = parent.appendingPathComponent(".extension-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: temporary, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        var keepBackup = false
        defer { if !keepBackup { try? fm.removeItem(at: temporary) } }
        let staged = temporary.appendingPathComponent("extension", isDirectory: true)
        try fm.copyItem(at: bundle, to: staged)
        guard try fingerprints(staged) == expected else { throw Failure.changed }
        try JSONEncoder().encode(expected).write(to: staged.appendingPathComponent(marker))

        if let previous, try fingerprints(destination) != previous { throw Failure.changed }
        let flags = previous == nil ? UInt32(RENAME_EXCL) : UInt32(RENAME_SWAP)
        guard renameatx_np(AT_FDCWD, staged.path, AT_FDCWD, destination.path, flags) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        if let previous, (try? fingerprints(staged)) != previous {
            guard renameatx_np(AT_FDCWD, staged.path, AT_FDCWD, destination.path, UInt32(RENAME_SWAP)) == 0 else {
                keepBackup = true
                throw Failure.replacement(staged)
            }
            throw Failure.changed
        }
        return Preparation(folder: destination, changed: true)
    }

    private static func exists(_ url: URL) -> Bool {
        var info = stat()
        return lstat(url.path, &info) == 0
    }

    private static func readSeal(_ url: URL) throws -> Fingerprints {
        let values = try url.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey, .isSymbolicLinkKey])
        guard values.isRegularFile == true, values.isSymbolicLink != true, let bytes = values.fileSize, bytes <= 16_384 else {
            throw Failure.unrecognized
        }
        return try JSONDecoder().decode(Fingerprints.self, from: Data(contentsOf: url))
    }

    private static func fingerprints(_ root: URL) throws -> Fingerprints {
        let fm = FileManager.default
        let keys: Set<URLResourceKey> = [.isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]
        let rootValues = try root.resourceValues(forKeys: keys)
        guard rootValues.isDirectory == true, rootValues.isSymbolicLink != true else { throw Failure.unrecognized }
        var result: Fingerprints = [:]
        var inspected = 0
        var remainingBytes = 10_000_000
        func scan(_ directory: URL, prefix: String, depth: Int) throws {
            guard depth <= 4 else { throw Failure.unrecognized }
            for url in try fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: Array(keys)) {
                inspected += 1
                guard inspected <= 64 else { throw Failure.unrecognized }
                let name = url.lastPathComponent
                if prefix.isEmpty, name == marker { continue }
                let path = prefix + name
                let values = try url.resourceValues(forKeys: keys)
                guard values.isSymbolicLink != true else { throw Failure.unrecognized }
                if values.isDirectory == true {
                    // Seal directory entries too, including empty folders.
                    result[path + "/"] = ""
                    try scan(url, prefix: path + "/", depth: depth + 1)
                } else {
                    guard values.isRegularFile == true, let bytes = values.fileSize, (0...remainingBytes).contains(bytes) else {
                        throw Failure.unrecognized
                    }
                    remainingBytes -= bytes
                    let data = try Data(contentsOf: url)
                    result[path] = SHA256.hash(data: data).description
                }
            }
        }
        try scan(root, prefix: "", depth: 0)
        guard result["manifest.json"] != nil, result["bridge.js"] != nil, result["page.js"] != nil else {
            throw Failure.unrecognized
        }
        return result
    }
}
