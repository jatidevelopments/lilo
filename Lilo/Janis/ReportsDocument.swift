import CryptoKit
import Foundation

struct ReportsDocument {
    struct Version {
        let hash: String
        let date: Double
        let title: String
    }

    struct Reference: Equatable {
        let id: String
        let path: String
        let version: String

        init(id: String, path: String, version: String) {
            self.id = id
            self.path = path
            self.version = version
        }

        init?(url: URL?) {
            guard let url, url.scheme == "lilo-report",
                  let parts = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems,
                  let id = parts.first(where: { $0.name == "id" })?.value,
                  let path = parts.first(where: { $0.name == "path" })?.value,
                  let version = parts.first(where: { $0.name == "version" })?.value else { return nil }
            self.init(id: id, path: path, version: version)
        }

        var url: URL? {
            var parts = URLComponents()
            parts.scheme = "lilo-report"
            parts.host = "document"
            parts.queryItems = [.init(name: "id", value: id), .init(name: "path", value: path), .init(name: "version", value: version)]
            return parts.url
        }
    }

    let reference: Reference
    let version: Version
    let file: URL
    let snapshot: Bool
    let status: String
    let comments: [String]
    let share: String?
}

extension ReportsIndex {
    static func project(path: String, home: String = NSHomeDirectory()) -> (String, String?) {
        let containers = ["Documents/Projects/ACTIVE", "Documents/Projects/ARCHIVE", "Documents/Projects/RESEARCH",
                          "Documents/Projects", "Projects", "Developer", "dev", "src", "code", "repos", "drafts"]
        var parts: [String] = []
        if path.hasPrefix(home + "/") {
            var relative = String(path.dropFirst(home.count + 1))
            if let container = containers.first(where: { relative.hasPrefix($0 + "/") }) {
                relative = String(relative.dropFirst(container.count + 1))
            }
            parts = relative.split(separator: "/").dropLast().map(String.init)
            if let index = parts.firstIndex(where: { $0 == "drafts" || $0 == "reports" }) {
                parts = Array(parts.prefix(index))
            }
            if path.hasPrefix(home + "/.claude/") { parts = ["Claude"] }
        }
        let folders = ["Documents": "Dokumente", "Desktop": "Schreibtisch"]
        let top = parts.first ?? "Weitere"
        let second = parts.dropFirst().first ?? ""
        return (folders[top] ?? top, second == top || second.isEmpty ? nil : second)
    }

    static func reportID(path: String, home: String = NSHomeDirectory()) -> String {
        let (project, subproject) = project(path: path, home: home)
        let file = URL(fileURLWithPath: path)
        let stem = file.deletingPathExtension().lastPathComponent
        let generic = ["report", "index", "out", "output", "final", "bericht", "document", "print"]
        var name = (generic.contains(stem.lowercased()) ? file.deletingLastPathComponent().lastPathComponent : stem).lowercased()
        name = name.replacingOccurrences(of: #"^\d{4}-\d{2}-\d{2}[-_ ]*"#, with: "", options: .regularExpression)
        let suffixes = [#"[-_ .]+(v|ver|version|rev)[-_ .]?\d+$"#, #"\s*\(\d+\)$"#,
                        #"[-_ ]+(final|draft|entwurf|neu|new|copy|kopie|alt|old|fixed|updated|korrigiert)$"#]
        var prior: String
        repeat {
            prior = name
            for suffix in suffixes {
                let trimmed = name.replacingOccurrences(of: suffix, with: "", options: .regularExpression)
                if !trimmed.isEmpty { name = trimmed }
            }
        } while prior != name
        name = name.replacingOccurrences(of: #"[-_ ]+"#, with: "-", options: .regularExpression)
        return "\(project)|\(subproject ?? "")|\(name)"
    }

    func document(path: String, reference: ReportsDocument.Reference? = nil, preferredFamily: String? = nil) throws -> ReportsDocument {
        try access { db in
            try document(path: path, reference: reference, preferredFamily: preferredFamily, db: db)
        }
    }

    func document(path: String, reference: ReportsDocument.Reference?, preferredFamily: String? = nil,
                  db: borrowing Connection) throws -> ReportsDocument {
            guard let family = try families(db).first(where: {
                if let id = reference?.id ?? preferredFamily { return $0.id == id }
                return $0.paths.contains(path)
            }) else { throw reference == nil ? Failure.notFound : Failure.conflict }
            let live = try Self.rows(db, "SELECT path,hash FROM docs WHERE shown=1") {
                (Self.string($0, 0), Self.string($0, 1))
            }
            let entries: [Entry]
            if let reference {
                entries = family.entries.filter { $0.hash == reference.version && (!$0.hash.isEmpty || $0.path == reference.path) }
            } else {
                let key = live.first(where: { $0.0 == path })?.1
                let preferred = family.entries.first { $0.hash == key && (!$0.hash.isEmpty || $0.path == path) }
                entries = (preferred.map { [$0] } ?? []) + family.entries.filter { $0 != preferred }
            }
            let selection = entries.compactMap { entry -> (Entry, URL, Bool)? in
                let candidates = [path, entry.path] + family.paths
                for candidate in candidates where live.contains(where: {
                    $0.0 == candidate && $0.1 == entry.hash && (!entry.hash.isEmpty || candidate == entry.path)
                }) {
                    let file = URL(fileURLWithPath: candidate)
                    if Self.isFile(file), Self.matchesVersion(file, hash: entry.hash) { return (entry, file, false) }
                }
                if let file = snapshotURL(entry.hash), Self.isFile(file), Self.matchesVersion(file, hash: entry.hash) { return (entry, file, true) }
                return nil
            }.first
            guard let (entry, file, snapshot) = selection else {
                throw reference == nil ? Failure.notFound : Failure.conflict
            }
            let version = ReportsDocument.Version(hash: entry.hash, date: entry.date, title: entry.title)
            let id = family.id
            let status = family.status(at: entry.date)
            let marks = family.paths.map { _ in "?" }.joined(separator: ",")
            let arguments = family.paths.map(Value.text)
            let comments = try Self.rows(db, "SELECT substr(body,1,length(body)) FROM comments WHERE path IN (\(marks)) ORDER BY created,id", arguments) {
                Self.string($0, 0)
            }
            let share = try Self.rows(db, "SELECT id,key,mode FROM shares WHERE family=? AND hash=? AND revoked=0",
                                      [.text(id), .text(version.hash)]) { row in
                let token = Self.string(row, 0)
                return Self.string(row, 2) == "bundle" ? "https://share.neuralune.com/p/\(token)/index.html"
                    : "https://share.neuralune.com/v#\(token).\(Self.string(row, 1))"
            }.first
            return .init(reference: .init(id: id, path: reference?.path ?? (snapshot ? entry.path : file.path), version: version.hash), version: version,
                         file: file, snapshot: snapshot, status: status, comments: comments, share: share)
    }

    static func matchesVersion(_ data: Data, hash: String) -> Bool {
        guard hash.count == 64 else { return true }
        return SHA256.hash(data: data).map { unsafe String(format: "%02x", $0) }.joined() == hash
    }

    static func matchesVersion(_ file: URL, hash: String) -> Bool {
        guard hash.count == 64 else { return true }
        guard let data = try? Data(contentsOf: file) else { return false }
        return matchesVersion(data, hash: hash)
    }

    func snapshotURL(_ hash: String) -> URL? {
        guard hash.count >= 2, hash.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else { return nil }
        return url.deletingLastPathComponent().appendingPathComponent("versions/\(hash.prefix(2))/\(hash).pdf")
    }

    static func isFile(_ url: URL) -> Bool {
        (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true
    }
}
