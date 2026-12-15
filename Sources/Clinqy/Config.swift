import Foundation
import Darwin

/// Reads settings from the environment, falling back to ~/.config/clinqy/env (KEY=VALUE lines).
enum Config {
    static let fileURL = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".config/clinqy/env")

    private static let lock = NSLock()
    private static var cached: [String: String]?

    private static var fileValues: [String: String] {
        lock.withLock {
            if let cached { return cached }
            var values = parse((try? String(contentsOf: fileURL, encoding: .utf8)) ?? "")
            if let scoped = legacyLocalAddress(in: values) {
                values[scoped] = values.removeValue(forKey: "OPENAI_BASE_URL")
            }
            cached = values
            return values
        }
    }

    /// Older setup screens saved local server addresses as OPENAI_BASE_URL. Keep that address
    /// with the original provider, so switching to OpenAI never sends its API key there.
    private static func legacyLocalAddress(in settings: [String: String]) -> String? {
        guard settings["OPENAI_BASE_URL"] != nil else { return nil }
        let name: String
        switch settings["PROVIDER"]?.lowercased() {
        case "ollama": name = "OLLAMA_BASE_URL"
        case "compatible", "custom", "openai-compatible": name = "OPENAI_COMPATIBLE_BASE_URL"
        default: return nil
        }
        return settings[name] == nil ? name : nil
    }

    private static func parse(_ text: String) -> [String: String] {
        var values: [String: String] = [:]
        for line in text.split(whereSeparator: \.isNewline) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard !trimmed.hasPrefix("#"), let eq = trimmed.firstIndex(of: "=") else { continue }
            let key = String(trimmed[..<eq]).trimmingCharacters(in: .whitespaces)
            var value = String(trimmed[trimmed.index(after: eq)...])
            value = value.trimmingCharacters(in: CharacterSet(charactersIn: "\"' "))
            values[key] = value
        }
        return values
    }

    static func value(_ key: String) -> String? {
        ProcessInfo.processInfo.environment[key] ?? fileValues[key]
    }

    /// Re-reads the file, after onboarding (or anything else) changed it.
    static func reload() {
        lock.withLock { cached = nil }
    }

    /// Serialize settings updates with cached reads. Never overwrite a file that failed to decode.
    static func write(_ updates: [String: String?]) throws {
        try lock.withLock {
            try writeFile(updates, at: fileURL)
            cached = nil
        }
    }

    /// Kept independent of the user's actual file so failure and migration cases can be tested locally.
    static func writeFile(_ updates: [String: String?], at url: URL) throws {
        guard !updates.isEmpty else { return }
        for (key, value) in updates {
            guard key.range(of: #"^[A-Za-z_][A-Za-z0-9_]*$"#, options: .regularExpression) != nil,
                  key.rangeOfCharacter(from: .newlines) == nil,
                  value?.rangeOfCharacter(from: .newlines.union(.controlCharacters)) == nil else {
                throw NSError(domain: "Clinqy.Config", code: 1, userInfo: [NSLocalizedDescriptionKey: "Each setting must fit on one line."])
            }
        }
        let fm = FileManager.default
        let directory = url.deletingLastPathComponent()
        try fm.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let old: String
        do {
            let attributes = try fm.attributesOfItem(atPath: url.path)
            guard attributes[.type] as? FileAttributeType == .typeRegular else {
                throw CocoaError(.fileWriteUnsupportedScheme)
            }
            old = try String(contentsOf: url, encoding: .utf8)
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            old = ""
        }
        var pending = updates
        if updates.keys.contains("PROVIDER") && !updates.keys.contains("OPENAI_BASE_URL") {
            let previous = parse(old)
            if let scoped = legacyLocalAddress(in: previous) {
                if !pending.keys.contains(scoped) { pending[scoped] = previous["OPENAI_BASE_URL"] }
                pending["OPENAI_BASE_URL"] = .some(nil)
            }
        }
        let changed = Set(pending.keys)
        var lines = [String]()
        for line in old.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n") {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if !trimmed.hasPrefix("#"), let eq = trimmed.firstIndex(of: "=") {
                let key = String(trimmed[..<eq]).trimmingCharacters(in: .whitespaces)
                // Rewrite the first occurrence and drop all later copies, including when
                // disconnecting. A second old value must never become effective again.
                if changed.contains(key) {
                    if let change = pending.removeValue(forKey: key), let value = change {
                        lines.append("\(key)=\(value)")
                    }
                    continue
                }
            }
            lines.append(line)
        }
        while lines.last == "" { lines.removeLast() }
        for (key, value) in pending.sorted(by: { $0.key < $1.key }) {
            if let value { lines.append("\(key)=\(value)") }
        }
        let bytes = Data((lines.joined(separator: "\n") + "\n").utf8)
        let temporary = directory.appendingPathComponent(".env-\(UUID().uuidString)")
        let fd = Darwin.open(temporary.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, S_IRUSR | S_IWUSR)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? fm.removeItem(at: temporary) }
        try handle.write(contentsOf: bytes)
        try handle.synchronize()
        try handle.close()
        guard Darwin.rename(temporary.path, url.path) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
    }
}

/// Shared rules for the files Clinqy keeps about the user (memory, profile, history, skills, replay fixtures):
/// a write that fails is reported to the caller, and a file that exists but can't be read is set aside as
/// `<name>.corrupt-<timestamp>` instead of being replaced by an empty state on the next save.
enum StoreFile {
    /// Writes atomically; nil on success, the error otherwise. Creates the folder when needed.
    @discardableResult
    static func write(_ data: Data, to url: URL) -> Error? {
        do {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: url, options: .atomic)
            return nil
        } catch { return error }
    }

    /// Renames an unreadable file to `<name>.corrupt-<timestamp>` (never overwriting an earlier one); returns where it went.
    @discardableResult
    static func quarantine(_ url: URL) -> URL? {
        let fm = FileManager.default
        guard fm.fileExists(atPath: url.path) else { return nil }
        let stamp = ISO8601DateFormatter().string(from: Date()).replacingOccurrences(of: ":", with: "-")
        var target = url.deletingLastPathComponent().appendingPathComponent(url.lastPathComponent + ".corrupt-" + stamp)
        var n = 2
        while fm.fileExists(atPath: target.path) {
            target = url.deletingLastPathComponent().appendingPathComponent(url.lastPathComponent + ".corrupt-" + stamp + "-\(n)")
            n += 1
        }
        do { try fm.moveItem(at: url, to: target); return target } catch { return nil }
    }

    /// Reads `url` and decodes it with `decode`. `.absent` when there is no file; `.unreadable` when there is one that
    /// can't be read or decoded (the caller should quarantine it before writing anything there).
    enum Loaded<T> { case absent, value(T), unreadable }

    static func load<T>(_ url: URL, decode: (Data) -> T?) -> Loaded<T> {
        guard FileManager.default.fileExists(atPath: url.path) else { return .absent }
        guard let data = try? Data(contentsOf: url), let value = decode(data) else { return .unreadable }
        return .value(value)
    }

    /// True when `url` can be written without losing anything: it is absent or readable, or it was unreadable and has
    /// now been set aside. False when it is unreadable and could not be moved (the write must not go ahead).
    static func clearForWrite(_ url: URL, decodes: (Data) -> Bool) -> Bool {
        switch load(url, decode: { decodes($0) ? true : nil }) {
        case .absent, .value: return true
        case .unreadable: return quarantine(url) != nil
        }
    }
}
