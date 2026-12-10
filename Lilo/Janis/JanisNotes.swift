import CryptoKit
import Darwin
import Foundation

struct JanisNotes: Sendable {
    enum Failure: String, Error {
        case notFound = "not_found"
        case conflict, unsupported
        case tooLarge = "too_large"
        case notLocal = "not_local"
    }

    struct Snapshot: Codable, Equatable, Sendable {
        let text: String
        let device: UInt64
        let inode: UInt64
        let size: UInt64
        let modified: Date
        let digest: Data?
        let hasBOM: Bool?
    }

    let root: URL
    private let journal: URL

    init(root: URL = URL(fileURLWithPath:
        UserDefaults.standard.string(forKey: "janisVaultRoot") ?? NSHomeDirectory() + "/Vault", isDirectory: true),
         journal: URL = URL(fileURLWithPath: BuildIdentity.appSupportDirectory).appendingPathComponent("NoteOperations")) {
        self.root = root.resolvingSymlinksInPath().standardizedFileURL
        self.journal = journal
    }

    private static let maximumBytes = 2 * 1024 * 1024

    private func components(_ path: String) throws -> [String] {
        let parts = path.components(separatedBy: "/")
        guard parts.allSatisfy({ !$0.isEmpty && !$0.hasPrefix(".") }),
              !path.contains("\0"), path.lowercased().hasSuffix(".md") else { throw Failure.unsupported }
        return parts
    }

    private func withParent<T>(_ path: String, _ body: (Int32, String) throws -> T) throws -> T {
        let parts = try components(path)
        var directory = unsafe open(root.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard directory >= 0 else { throw Failure.notFound }
        defer { close(directory) }
        for part in parts.dropLast() {
            let next = unsafe openat(directory, part, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard next >= 0 else { throw Failure.unsupported }
            close(directory)
            directory = next
        }
        return try body(directory, parts[parts.count - 1])
    }

    func file(_ path: String) throws -> URL {
        try withParent(path) { directory, name in
            var info = stat()
            let result = unsafe fstatat(directory, name, &info, AT_SYMLINK_NOFOLLOW)
            guard result == 0 ? (info.st_mode & S_IFMT) == S_IFREG : errno == ENOENT else { throw Failure.unsupported }
            return root.appendingPathComponent(path)
        }
    }

    private func openNote(_ directory: Int32, _ name: String) throws -> FileHandle {
        var info = stat()
        guard unsafe fstatat(directory, name, &info, AT_SYMLINK_NOFOLLOW) == 0 else {
            throw errno == ENOENT ? Failure.notFound : Failure.unsupported
        }
        guard (info.st_flags & UInt32(SF_DATALESS)) == 0 else { throw Failure.notLocal }
        let fd = unsafe openat(directory, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { throw errno == ENOENT ? Failure.notFound : Failure.unsupported }
        return FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    }

    private func snapshot(_ handle: FileHandle) throws -> Snapshot {
        var before = stat()
        guard unsafe fstat(handle.fileDescriptor, &before) == 0,
              (before.st_mode & S_IFMT) == S_IFREG else { throw Failure.unsupported }
        guard (before.st_flags & UInt32(SF_DATALESS)) == 0 else { throw Failure.notLocal }
        try handle.seek(toOffset: 0)
        guard before.st_size <= Self.maximumBytes else { throw Failure.tooLarge }
        let bytes = try handle.read(upToCount: Self.maximumBytes + 1) ?? Data()
        var after = stat()
        guard unsafe fstat(handle.fileDescriptor, &after) == 0,
              before.st_size == after.st_size, bytes.count == after.st_size,
              before.st_mtimespec.tv_sec == after.st_mtimespec.tv_sec,
              before.st_mtimespec.tv_nsec == after.st_mtimespec.tv_nsec else { throw Failure.conflict }
        let bom = bytes.starts(with: [0xEF, 0xBB, 0xBF])
        guard let text = String(data: bom ? bytes.dropFirst(3) : bytes, encoding: .utf8) else { throw Failure.unsupported }
        return Snapshot(text: text, device: UInt64(UInt32(bitPattern: before.st_dev)), inode: before.st_ino,
                        size: UInt64(bytes.count), modified: Date(timeIntervalSince1970: Double(before.st_mtimespec.tv_sec)
                            + Double(before.st_mtimespec.tv_nsec) / 1_000_000_000),
                        digest: Data(SHA256.hash(data: bytes)), hasBOM: bom)
    }

    func read(_ path: String) throws -> Snapshot {
        try withParent(path) { directory, name in
            try snapshot(openNote(directory, name))
        }
    }

    private func contents(_ text: String, base: Snapshot?, normalize: Bool = true) -> Data {
        var bytes = base?.hasBOM == true ? Data([0xEF, 0xBB, 0xBF]) : Data()
        let normalized = normalize && base?.text.contains("\r\n") == true
            ? text.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\n", with: "\r\n") : text
        bytes.append(contentsOf: normalized.utf8)
        return bytes
    }

    @discardableResult
    private func replace(_ bytes: Data, directory: Int32, name: String, base: Snapshot?,
                         beforeSwap: () throws -> Void = {}) throws -> Snapshot {
        guard bytes.count <= Self.maximumBytes else { throw Failure.tooLarge }
        let temp = ".lilo-" + UUID().uuidString + ".md"
        let fd = unsafe openat(directory, temp, O_RDWR | O_CREAT | O_EXCL | O_CLOEXEC, mode_t(0o600))
        guard fd >= 0 else { throw Failure.conflict }
        let output = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var keepDisplaced = false
        defer { if !keepDisplaced { _ = unsafe unlinkat(directory, temp, 0) } }
        try output.write(contentsOf: bytes)
        if let base {
            guard let source = try? openNote(directory, name), try snapshot(source) == base else { throw Failure.conflict }
            var metadata = stat()
            guard unsafe fstat(source.fileDescriptor, &metadata) == 0,
                  fcopyfile(source.fileDescriptor, fd, nil, copyfile_flags_t(COPYFILE_METADATA)) == 0 else {
                throw Failure.conflict
            }
            var attributes = attrlist()
            attributes.bitmapcount = UInt16(ATTR_BIT_MAP_COUNT)
            attributes.commonattr = UInt32(ATTR_CMN_CRTIME)
            var creation = metadata.st_birthtimespec
            guard unsafe fsetattrlist(fd, &attributes, &creation, MemoryLayout<timespec>.size, 0) == 0 else {
                throw Failure.conflict
            }
            try output.synchronize()
            let saved = try snapshot(output)
            guard let latest = try? openNote(directory, name), try snapshot(latest) == base else { throw Failure.conflict }
            try beforeSwap()
            guard unsafe renameatx_np(directory, temp, directory, name, UInt32(RENAME_SWAP)) == 0 else { throw Failure.conflict }
            keepDisplaced = true
            guard let displaced = try? openNote(directory, temp), try snapshot(displaced) == base else {
                throw Failure.conflict
            }
            keepDisplaced = false
            return saved
        }
        try output.synchronize()
        let saved = try snapshot(output)
        guard unsafe linkat(directory, temp, directory, name, 0) == 0 else { throw Failure.conflict }
        return saved
    }

    func save(_ text: String, path: String, base: Snapshot, beforeSwap: () throws -> Void = {}) throws -> Snapshot {
        try withParent(path) { directory, name in
            try replace(contents(text, base: base), directory: directory, name: name, base: base, beforeSwap: beforeSwap)
        }
    }

    func recover(_ text: String, from path: String) throws -> String {
        _ = try components(path)
        let stem = ((path as NSString).lastPathComponent as NSString).deletingPathExtension
        let recovered = stem + " (Recovered " + UUID().uuidString + ").md"
        _ = try withParent(recovered) { directory, name in
            try replace(Data(text.utf8), directory: directory, name: name, base: nil)
        }
        return recovered
    }

    enum WriteMode: String, Sendable {
        case create, append
    }

    private struct Receipt: Codable {
        let path: String
        let request: Data
        let expectedPrefix: Data
        let byteCount: Int
        let original: Data?
        var committed: Bool
        var rejected: Bool?
    }

    func apply(_ mode: WriteMode, path: String, text: String, operationId: UUID, base: Snapshot?) throws {
        guard !text.isEmpty else { throw Failure.unsupported }
        let request = Data(SHA256.hash(data: Data((mode.rawValue + "\n" + text).utf8)))
        let namespace = SHA256.hash(data: Data(root.path.utf8)).description.split(separator: " ").last ?? ""
        let folder = journal.appendingPathComponent(String(namespace))
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let record = folder.appendingPathComponent(operationId.uuidString + ".json")
        let lock = unsafe open(record.path + ".lock", O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW, mode_t(0o600))
        guard lock >= 0 else { throw Failure.conflict }
        defer { close(lock) }
        guard flock(lock, LOCK_EX) == 0 else { throw Failure.conflict }

        try withParent(path) { directory, name in
            let current: Snapshot?
            do { current = try snapshot(openNote(directory, name)) } catch Failure.notFound { current = nil }
            if FileManager.default.fileExists(atPath: record.path) {
                var receipt = try JSONDecoder().decode(Receipt.self, from: Data(contentsOf: record))
                guard receipt.request == request, receipt.path == path, receipt.rejected != true else { throw Failure.conflict }
                if receipt.committed { return }
                if let current {
                    let bytes = contents(current.text, base: current, normalize: false)
                    if bytes.count >= receipt.byteCount,
                       Data(SHA256.hash(data: bytes.prefix(receipt.byteCount))) == receipt.expectedPrefix {
                        receipt.committed = true
                        try JSONEncoder().encode(receipt).write(to: record, options: .atomic)
                        return
                    }
                }
                guard receipt.original == current?.digest else { throw Failure.conflict }
            }
            guard current == base else { throw Failure.conflict }
            let bytes: Data
            switch mode {
            case .create:
                guard current == nil else { throw Failure.conflict }
                bytes = contents(text + "\n", base: nil)
            case .append:
                guard let current else { throw Failure.notFound }
                var existing = contents(current.text, base: current, normalize: false)
                let addition = "\n" + text + "\n"
                let block = current.text.contains("\r\n")
                    ? addition.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\n", with: "\r\n")
                    : addition
                existing.append(contentsOf: block.utf8)
                bytes = existing
            }
            var receipt = Receipt(path: path, request: request, expectedPrefix: Data(SHA256.hash(data: bytes)),
                                  byteCount: bytes.count, original: current?.digest, committed: false)
            try JSONEncoder().encode(receipt).write(to: record, options: .atomic)
            do {
                try replace(bytes, directory: directory, name: name, base: current)
            } catch {
                receipt.rejected = true
                try JSONEncoder().encode(receipt).write(to: record, options: .atomic)
                throw error
            }
            receipt.committed = true
            try JSONEncoder().encode(receipt).write(to: record, options: .atomic)
        }
    }

    func search(_ query: String, limit: Int = 20, includeContents: Bool = true) -> [String] {
        matchingPaths(query, limit: limit, includeContents: includeContents).sorted()
    }

    func searchPage(_ query: String, limit: Int) -> (paths: [String], truncated: Bool) {
        let matches = matchingPaths(query, limit: limit + 1, includeContents: true)
        return (matches.prefix(limit).sorted(), matches.count > limit)
    }

    private func matchingPaths(_ query: String, limit: Int, includeContents: Bool) -> [String] {
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard limit > 0, !term.isEmpty, let files = FileManager.default.enumerator(
            at: root, includingPropertiesForKeys: [.isRegularFileKey], options: [.skipsHiddenFiles, .skipsPackageDescendants]
        ) else { return [] }
        var paths: [String] = []
        for (index, entry) in files.enumerated() {
            if Task.isCancelled || index >= 10_000 { break }
            guard let url = entry as? URL else { continue }
            // The enumerator can return /private/var for a root supplied as /var.
            let depth = files.level
            let path = url.pathComponents.suffix(depth).joined(separator: "/")
            guard url.pathExtension.lowercased() == "md",
                  (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true,
                  (try? file(path)) != nil,
                  path.precomposedStringWithCanonicalMapping.localizedCaseInsensitiveContains(term.precomposedStringWithCanonicalMapping)
                    || (includeContents && (try? read(path).text.localizedCaseInsensitiveContains(term)) == true) else { continue }
            paths.append(path)
            if paths.count >= limit { break }
        }
        return paths
    }

    static func reference(_ path: String) -> URL? {
        var components = URLComponents()
        components.scheme = "lilo-note"
        components.host = "document"
        components.queryItems = [.init(name: "path", value: path)]
        return components.url
    }

    static func path(_ url: URL?) -> String? {
        guard let url, url.scheme == "lilo-note", url.host == "document" else { return nil }
        return URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first(where: { $0.name == "path" })?.value
    }

    func resolveLink(_ link: String, from path: String) -> String? {
        let name = String(link.prefix { $0 != "#" && $0 != "|" }).trimmingCharacters(in: .whitespaces)
        guard !name.isEmpty else { return nil }
        let target = name.lowercased().hasSuffix(".md") ? name : name + ".md"
        let folder = (path as NSString).deletingLastPathComponent
        let local = folder.isEmpty ? target : folder + "/" + target
        guard (try? components(target)) != nil else { return nil }
        func folded(_ path: String) -> String {
            path.precomposedStringWithCanonicalMapping.folding(options: [.caseInsensitive], locale: nil)
        }
        let matches = search(target.components(separatedBy: "/").last ?? target, limit: 10_000, includeContents: false)
        let localMatches = matches.filter { folded($0) == folded(local) }
        if localMatches.count == 1 { return localMatches.first }
        let rootMatches = matches.filter { folded($0) == folded(target) }
        if rootMatches.count == 1 { return rootMatches.first }
        guard !target.contains("/") else { return nil }
        let basenameMatches = matches.filter { folded(($0 as NSString).lastPathComponent) == folded(target) }
        return basenameMatches.count == 1 ? basenameMatches.first : nil
    }
}
