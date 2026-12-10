import CryptoKit
import Foundation

struct JanisNotes: Sendable {
    enum Failure: String, Error {
        case notFound = "not_found"
        case conflict, unsupported
    }

    struct Snapshot: Codable, Equatable, Sendable {
        let text: String
        let device: UInt64
        let inode: UInt64
        let size: UInt64
        let modified: Date
    }

    let root: URL

    init(root: URL = URL(fileURLWithPath:
        UserDefaults.standard.string(forKey: "janisVaultRoot") ?? NSHomeDirectory() + "/Vault", isDirectory: true)) {
        self.root = root.resolvingSymlinksInPath().standardizedFileURL
    }

    func file(_ path: String) throws -> URL {
        let components = path.split(separator: "/", omittingEmptySubsequences: false)
        guard components.allSatisfy({ !$0.isEmpty && $0 != ".." && $0 != "." }),
              !path.contains("\0"), path.lowercased().hasSuffix(".md") else { throw Failure.unsupported }
        let candidate = root.appendingPathComponent(path)
        let parent = candidate.deletingLastPathComponent().resolvingSymlinksInPath().standardizedFileURL
        let file = parent.appendingPathComponent(candidate.lastPathComponent).resolvingSymlinksInPath().standardizedFileURL
        guard file.path.hasPrefix(root.path + "/"), file.pathExtension.lowercased() == "md",
              parent.path == root.path || parent.path.hasPrefix(root.path + "/"),
              (try? FileManager.default.destinationOfSymbolicLink(atPath: file.path)) == nil else { throw Failure.unsupported }
        return file
    }

    func read(_ path: String) throws -> Snapshot {
        try readFile(file(path))
    }

    private func readFile(_ file: URL) throws -> Snapshot {
        let manager = FileManager.default
        func identity(_ text: String) throws -> Snapshot {
            guard let attrs = try? manager.attributesOfItem(atPath: file.path),
                  attrs[.type] as? FileAttributeType == .typeRegular,
                  let device = (attrs[.systemNumber] as? NSNumber)?.uint64Value,
                  let inode = (attrs[.systemFileNumber] as? NSNumber)?.uint64Value,
                  let size = (attrs[.size] as? NSNumber)?.uint64Value,
                  let modified = attrs[.modificationDate] as? Date else { throw Failure.notFound }
            return Snapshot(text: text, device: device, inode: inode, size: size, modified: modified)
        }
        let before = try identity("")
        let text = try String(contentsOf: file, encoding: .utf8)
        guard try identity("") == before else { throw Failure.conflict }
        return Snapshot(text: text, device: before.device, inode: before.inode, size: before.size, modified: before.modified)
    }

    func save(_ text: String, path: String, base: Snapshot) throws -> Snapshot {
        try write(path) { file in
            guard (try? readFile(file)) == base else { throw Failure.conflict }
            try Data(text.utf8).write(to: file, options: .atomic)
            return try readFile(file)
        }
    }

    enum WriteMode: String, Sendable {
        case create, append
    }

    func apply(_ mode: WriteMode, path: String, text: String, operationId: UUID, base: Snapshot?) throws {
        let prefix = "<!-- lilo-note-operation \(operationId.uuidString) "
        let digest = SHA256.hash(data: Data((mode.rawValue + "\n" + text).utf8))
        let marker = prefix + digest.description + " -->"
        guard !text.isEmpty, !text.contains("<!-- lilo-note-operation ") else { throw Failure.unsupported }
        try write(path) { file in
            let current: Snapshot?
            do { current = try readFile(file) } catch Failure.notFound { current = nil }
            guard current == base else { throw Failure.conflict }
            if let current, current.text.contains(prefix) {
                guard current.text.split(separator: "\n").contains(Substring(marker)) else { throw Failure.conflict }
                return
            }
            let addition = text + "\n" + marker + "\n"
            switch mode {
            case .create:
                guard current == nil else { throw Failure.conflict }
                let temporary = file.deletingLastPathComponent().appendingPathComponent(".lilo-" + UUID().uuidString)
                defer { try? FileManager.default.removeItem(at: temporary) }
                try Data(addition.utf8).write(to: temporary, options: .withoutOverwriting)
                do { try FileManager.default.linkItem(at: temporary, to: file) } catch CocoaError.fileWriteFileExists { throw Failure.conflict }
            case .append:
                guard let current else { throw Failure.notFound }
                try Data((current.text + "\n" + addition).utf8).write(to: file, options: .atomic)
            }
        }
    }

    func write<T>(_ path: String, operation: (URL) throws -> T) throws -> T {
        let original = try file(path)
        var coordinationError: NSError?
        var result: Result<T, Error> = .failure(Failure.conflict)
        unsafe NSFileCoordinator().coordinate(writingItemAt: original, options: .forReplacing, error: &coordinationError) { coordinated in
            result = Result {
                guard coordinated.standardizedFileURL.path == original.path, try file(path).path == original.path else { throw Failure.conflict }
                return try operation(original)
            }
        }
        if let coordinationError { throw coordinationError }
        return try result.get()
    }

    func search(_ query: String, limit: Int = 20) -> [String] {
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
                  path.localizedCaseInsensitiveContains(term) || (try? read(path).text.localizedCaseInsensitiveContains(term)) == true else { continue }
            paths.append(path)
            if paths.count >= limit { break }
        }
        return paths.sorted()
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
        guard let name = link.split(separator: "#").first.map(String.init), !name.isEmpty else { return nil }
        let target = name.lowercased().hasSuffix(".md") ? name : name + ".md"
        let folder = (path as NSString).deletingLastPathComponent
        let local = folder.isEmpty ? target : folder + "/" + target
        if (try? read(local)) != nil { return local }
        if (try? read(target)) != nil { return target }
        guard !target.contains("/") else { return nil }
        let matches = search(target, limit: .max).filter { ($0 as NSString).lastPathComponent == target }
        return matches.count == 1 ? matches.first : nil
    }
}
