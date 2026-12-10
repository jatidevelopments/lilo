import Foundation
import SQLite3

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

    func document(path: String, reference: ReportsDocument.Reference? = nil) throws -> ReportsDocument {
        try access { db in
            let argument: [Value] = [.text(path)]
            let readVersion: (OpaquePointer) -> ReportsDocument.Version = {
                .init(hash: Self.string($0, 0), date: unsafe sqlite3_column_double($0, 1), title: Self.string($0, 2))
            }
            let original = URL(fileURLWithPath: path)
            let live = try Self.rows(db, "SELECT hash,mtime,title FROM docs WHERE path=? AND shown=1", argument, read: readVersion).first
            let aliases = try Self.rows(db, """
                SELECT path,hash FROM docs WHERE shown=1 ORDER BY mtime,length(path),path
                """) { (Self.string($0, 0), Self.string($0, 1)) }
            let canonicalPath = live.flatMap { version in
                version.hash.isEmpty ? nil : aliases.first(where: { $0.1 == version.hash })?.0
            } ?? path
            let id = reference?.id ?? Self.reportID(path: canonicalPath)
            var file = original
            var snapshot = false
            let version: ReportsDocument.Version
            if let live, Self.isFile(original) {
                version = live
            } else {
                let history = try Self.rows(db, "SELECT hash,mtime,title FROM versions WHERE path=? ORDER BY mtime DESC",
                                            argument, read: readVersion)
                guard let saved = history.first(where: { if let url = snapshotURL($0.hash) { Self.isFile(url) } else { false } }),
                      let url = snapshotURL(saved.hash) else { throw Failure.notFound }
                file = url
                snapshot = true
                version = saved
            }
            let historyPaths = try Self.rows(db, "SELECT path,hash FROM versions") {
                (Self.string($0, 0), Self.string($0, 1))
            }
            let indexedPaths = aliases + historyPaths
            let family = indexedPaths.filter { Self.reportID(path: $0.0) == id }
            let hashes = Set(family.map(\.1).filter { !$0.isEmpty })
            let paths = Set(family.map(\.0) + indexedPaths.filter { hashes.contains($0.1) }.map(\.0) + [path])
            let marks = paths.map { _ in "?" }.joined(separator: ",")
            let arguments = paths.map(Value.text)
            let state = try Self.rows(db, "SELECT MAX(opened),MAX(done) FROM state WHERE path IN (\(marks))", arguments) { row in
                (unsafe sqlite3_column_double(row, 0), unsafe sqlite3_column_double(row, 1))
            }.first ?? (0, 0)
            let baseline = UserDefaults(suiteName: "local.reports.viewer")?.double(forKey: "baseline") ?? 0
            let status = state.1 >= version.date ? "done" : ((state.0 == 0 ? baseline : state.0) < version.date ? "unread" : "read")
            let comments = try Self.rows(db, "SELECT body FROM comments WHERE path IN (\(marks)) ORDER BY created,id", arguments) {
                Self.string($0, 0)
            }
            let share = try Self.rows(db, "SELECT id,key,mode FROM shares WHERE family=? AND hash=? AND revoked=0",
                                      [.text(id), .text(version.hash)]) { row in
                let token = Self.string(row, 0)
                return Self.string(row, 2) == "bundle" ? "https://share.neuralune.com/p/\(token)/index.html"
                    : "https://share.neuralune.com/v#\(token).\(Self.string(row, 1))"
            }.first
            return .init(reference: .init(id: id, path: path, version: version.hash), version: version,
                         file: file, snapshot: snapshot, status: status, comments: comments, share: share)
        }
    }

    func snapshotURL(_ hash: String) -> URL? {
        guard hash.count >= 2, hash.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else { return nil }
        return url.deletingLastPathComponent().appendingPathComponent("versions/\(hash.prefix(2))/\(hash).pdf")
    }

    static func isFile(_ url: URL) -> Bool {
        (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true
    }
}
