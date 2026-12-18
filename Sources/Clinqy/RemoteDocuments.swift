import Foundation
import CryptoKit
import Darwin

/// The phone can supply words, never a filesystem path. Every component comes from a directory listing.
enum RemoteDocuments {
    static let byteLimit = 20_000_000
    static let types: Set<String> = ["pdf", "txt", "md", "rtf", "csv", "docx", "xlsx", "pptx", "png", "jpg", "jpeg"]
    struct Grant: Codable, Equatable, Sendable {
        let id: UUID
        let folder: URL
        let device: Int32
        let inode: UInt64
        let recipient: String
    }
    struct Candidate: Equatable, Sendable {
        let components: [String]
        let inode: UInt64
        let size: Int64
        let seconds: Int
        let nanos: Int
        let changedSeconds: Int
        let changedNanos: Int
        var modified: Date { Date(timeIntervalSince1970: Double(seconds) + Double(nanos) / 1e9) }
        var name: String { components.last ?? "" }
        var label: String { (["Work"] + components).joined(separator: " / ") }
        var detail: String {
            label + "\n" + String(size) + " bytes · " + modified.formatted(date: .abbreviated, time: .shortened)
        }
    }
    struct Snapshot: Sendable {
        let item: Candidate
        let data: Data
        let digest: String
    }
    enum Failure: LocalizedError {
        case folder, changed, tooMany, size, empty, invalid
        var errorDescription: String? {
            switch self {
            case .folder: return "Work is unavailable. Choose an accessible local folder in Clinqy → Telegram on your Mac."
            case .changed: return "That file changed or became unavailable. Request it again for a fresh preview."
            case .tooMany: return "This folder is too large to search safely. Choose a smaller Work folder on your Mac."
            case .size: return "This file is empty or exceeds the 20 MB limit. Choose a smaller file."
            case .empty: return "No matching documents in Work. Try a shorter name or file type, like /file pdf."
            case .invalid: return "Use a name or file type, for example /file project brief. Paths aren’t accepted."
            }
        }
    }

    static func hash(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
    static func identity(chat: Int64, token: String) -> String { hash(Data("\(chat):\(token)".utf8)) }

    private static let directoryFlags = O_RDONLY | O_CLOEXEC | O_DIRECTORY | O_NOFOLLOW
    static func grant(_ folder: URL, recipient: String) throws -> Grant {
        let root = folder
        guard folder.isFileURL, !recipient.isEmpty, root.pathComponents.count > 2,
              root.standardizedFileURL.path != FileManager.default.homeDirectoryForCurrentUser.standardizedFileURL.path,
              !root.pathComponents.contains(where: { $0.hasPrefix(".") || $0 == "Library" }) else { throw Failure.folder }
        let fd = open(root.path, O_RDONLY | O_CLOEXEC | O_DIRECTORY | O_NOFOLLOW_ANY)
        guard fd >= 0 else { throw Failure.folder }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0 else { throw Failure.folder }
        return Grant(id: UUID(), folder: root, device: info.st_dev, inode: info.st_ino, recipient: recipient)
    }

    private static func rootFD(_ grant: Grant) throws -> Int32 {
        let fd = open(grant.folder.path, O_RDONLY | O_CLOEXEC | O_DIRECTORY | O_NOFOLLOW_ANY)
        guard fd >= 0 else { throw Failure.folder }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_dev == grant.device, info.st_ino == grant.inode else {
            close(fd)
            throw Failure.folder
        }
        return fd
    }

    private static func visible(_ name: String) -> Bool {
        !name.isEmpty && !name.hasPrefix(".") && !name.hasPrefix("~") && name.utf8.count <= 180 &&
        name.rangeOfCharacter(from: .controlCharacters.union(.newlines).union(CharacterSet(charactersIn: "/\\:\""))) == nil &&
        name.unicodeScalars.allSatisfy { $0.properties.generalCategory != .format } &&
        Secrets.mask(name) == name
    }

    private static func eligible(_ info: stat, device: Int32) -> Bool {
        info.st_dev == device && (info.st_flags & UInt32(UF_HIDDEN | SF_DATALESS)) == 0
    }

    private static func file(_ info: stat, components: [String], device: Int32) -> Candidate? {
        guard eligible(info, device: device), info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1,
              let name = components.last, types.contains((name as NSString).pathExtension.lowercased()) else { return nil }
        return Candidate(components: components, inode: info.st_ino, size: info.st_size,
                         seconds: info.st_mtimespec.tv_sec, nanos: info.st_mtimespec.tv_nsec,
                         changedSeconds: info.st_ctimespec.tv_sec, changedNanos: info.st_ctimespec.tv_nsec)
    }

    static func search(_ query: String, grant: Grant) throws -> [Candidate] {
        guard query.count <= 120, !query.contains(".."), !query.contains("/"), !query.contains("\\"),
              query.rangeOfCharacter(from: .controlCharacters) == nil else { throw Failure.invalid }
        let phrase = query.lowercased().split(whereSeparator: \.isWhitespace).joined(separator: " ")
        let suffix = phrase.replacingOccurrences(of: #" (?:from|in) work$"#, with: "", options: .regularExpression)
        let name = suffix.replacingOccurrences(of: #"^(?:the )?(?:latest|newest|most recent)(?: |$)"#, with: "", options: .regularExpression)
        let latest = name != suffix
        let terms = name.split(separator: " ").map(String.init).filter { !["the", "file", "document"].contains($0) }
        guard !terms.isEmpty || latest else { throw Failure.invalid }
        let exactName = types.contains((name as NSString).pathExtension) ? name : nil
        let root = try rootFD(grant)
        defer { close(root) }
        var budget = 4_000
        var matches = [Candidate]()
        var unsupportedSize = false
        func scan(_ parent: Int32, path: [String]) throws {
            let copy = dup(parent)
            guard copy >= 0 else { throw Failure.folder }
            guard let stream = fdopendir(copy) else { close(copy); throw Failure.folder }
            defer { closedir(stream) }
            while true {
                errno = 0
                guard let entry = readdir(stream) else {
                    if errno != 0 { throw Failure.folder }
                    return
                }
                budget -= 1
                guard budget >= 0 else { throw Failure.tooMany }
                let name = withUnsafeBytes(of: entry.pointee.d_name) { bytes in
                    String(bytes: bytes.prefix(Int(entry.pointee.d_namlen)), encoding: .utf8)
                }
                guard let name, visible(name) else { continue }
                let full = path + [name]
                guard full.joined(separator: "/").utf8.count <= 420 else { continue }
                var info = stat()
                guard fstatat(parent, name, &info, AT_SYMLINK_NOFOLLOW) == 0, eligible(info, device: grant.device) else { continue }
                if info.st_mode & S_IFMT == S_IFDIR, path.count < 3, (name as NSString).pathExtension.isEmpty {
                    let next = openat(parent, name, directoryFlags)
                    guard next >= 0 else { continue }
                    defer { close(next) }
                    var actual = stat()
                    guard fstat(next, &actual) == 0, actual.st_ino == info.st_ino, eligible(actual, device: grant.device) else { continue }
                    try scan(next, path: full)
                } else if let item = file(info, components: full, device: grant.device) {
                    let label = full.joined(separator: " ")
                    let type = (name as NSString).pathExtension.lowercased()
                    let matchesName = exactName.map { name.lowercased() == $0 } ?? terms.allSatisfy { word in
                        let requestedType = word.hasPrefix(".") ? String(word.dropFirst()) : word
                        return types.contains(requestedType) ? type == requestedType : label.localizedStandardContains(word)
                    }
                    guard matchesName else { continue }
                    if (1...Int64(byteLimit)).contains(item.size) { matches.append(item) }
                    else { unsupportedSize = true }
                }
            }
        }
        try scan(root, path: [])
        guard !matches.isEmpty else { throw unsupportedSize ? Failure.size : Failure.empty }
        matches.sort { ($0.seconds, $0.nanos, $0.label) > ($1.seconds, $1.nanos, $1.label) }
        if latest, let first = matches.first {
            matches = matches.filter { $0.seconds == first.seconds && $0.nanos == first.nanos }
        }
        return Array(matches.prefix(5))
    }

    /// Read exactly one bounded, normal file. The immutable bytes used for SHA-256 are the ones uploaded.
    static func snapshot(_ item: Candidate, grant: Grant) throws -> Snapshot {
        guard !item.components.isEmpty, item.components.allSatisfy(visible), item.components.count <= 4 else { throw Failure.invalid }
        guard item.size > 0, item.size <= byteLimit else { throw Failure.size }
        var parent = try rootFD(grant)
        defer { close(parent) }
        for component in item.components.dropLast() {
            let child = openat(parent, component, directoryFlags)
            guard child >= 0 else { throw Failure.changed }
            close(parent)
            parent = child
            var directory = stat()
            guard fstat(child, &directory) == 0, eligible(directory, device: grant.device) else { throw Failure.changed }
        }
        let fd = openat(parent, item.name, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
        guard fd >= 0 else { throw Failure.changed }
        defer { close(fd) }
        func unchanged() -> Bool {
            var info = stat()
            return fstat(fd, &info) == 0 && file(info, components: item.components, device: grant.device) == item
        }
        guard unchanged() else { throw Failure.changed }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
        var bytes = Data()
        while bytes.count < Int(item.size) {
            guard let chunk = try? handle.read(upToCount: min(262_144, Int(item.size) - bytes.count)), !chunk.isEmpty else { throw Failure.changed }
            bytes.append(chunk)
        }
        guard unchanged() else { throw Failure.changed }
        return Snapshot(item: item, data: bytes, digest: hash(bytes))
    }
}

extension RemoteDocuments {
    /// Reserve a narrow set of file requests. A malformed /file command must never become an agent prompt.
    static func query(_ text: String) -> String? {
        let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let parts = value.split(maxSplits: 1, whereSeparator: \.isWhitespace)
        if let command = parts.first?.lowercased().split(separator: "@").first, command == "/file" {
            return parts.count > 1 ? String(parts[1]) : ""
        }
        let request = value.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: ".?!"))
        guard let prefix = request.range(of: #"^(?:please )?(?:get|fetch|find|send|bring)(?: me)? (?:the )?"#, options: .regularExpression) else { return nil }
        let words = String(request[prefix.upperBound...])
        if words.hasSuffix(" from work") || words.hasSuffix(" in work") { return words }
        if words.range(of: #"^(latest|newest|most recent) (?:[\p{L}\d_-]+ ){0,4}(?:brief|pdf|spreadsheet|document|file|docx|xlsx|csv|pptx|report|invoice)$"#, options: .regularExpression) != nil { return words }
        return nil
    }
}

/// A completed task may wait behind other Telegram replies. Pin its output identity at
/// completion and read from one checked descriptor, never a later file with the same name.
struct TelegramTaskDocument: Equatable, Sendable {
    let url: URL
    let device: Int32
    let inode: UInt64
    let bytes: Int64
    let modified: Int
    let modifiedFraction: Int
    let changed: Int
    let changedFraction: Int

    var isImage: Bool {
        ["png", "jpg", "jpeg", "gif", "webp", "heic", "tif", "tiff", "bmp", "avif"].contains(url.pathExtension.lowercased())
    }

    private init?(url: URL, info: stat) {
        guard info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1,
              info.st_size > 0, info.st_size <= 50 * 1024 * 1024,
              info.st_flags & UInt32(UF_HIDDEN) == 0, !url.lastPathComponent.hasPrefix(".") else { return nil }
        self.url = url
        device = info.st_dev
        inode = info.st_ino
        bytes = info.st_size
        modified = info.st_mtimespec.tv_sec
        modifiedFraction = info.st_mtimespec.tv_nsec
        changed = info.st_ctimespec.tv_sec
        changedFraction = info.st_ctimespec.tv_nsec
    }

    static func eligible(_ files: [URL], excluding inputs: [URL], images: Bool) -> [Self] {
        var seen = Set(inputs.map { $0.standardizedFileURL.path })
        var result = [Self]()
        for url in files {
            var info = stat()
            guard url.isFileURL, !url.path.contains("\0"), seen.insert(url.standardizedFileURL.path).inserted,
                  lstat(url.path, &info) == 0, let item = Self(url: url, info: info), images || !item.isImage else { continue }
            result.append(item)
            if result.count == 5 { break }
        }
        return result
    }

    func read() -> Data? {
        let descriptor = open(url.path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
        guard descriptor >= 0 else { return nil }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        defer { try? handle.close() }
        func matches() -> Bool {
            var info = stat()
            return fstat(descriptor, &info) == 0 && Self(url: url, info: info) == self
        }
        guard !Task.isCancelled, matches(), let data = try? handle.read(upToCount: Int(bytes) + 1),
              data.count == bytes, matches() else { return nil }
        return data
    }
}
