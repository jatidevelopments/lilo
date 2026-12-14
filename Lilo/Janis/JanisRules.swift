import Foundation
import os

struct JanisRules {
    struct Placement: Hashable, Sendable {
        let space: String
        let folder: String
    }

    /// The Space and folder pairs the last read rules fill. Tab-state repair runs off the main actor, so this lives here.
    private static let sortingPlacements = OSAllocatedUnfairLock(initialState: Set<Placement>())
    static var placements: Set<Placement> {
        get { sortingPlacements.withLock { $0 } }
        set { sortingPlacements.withLock { $0 = newValue } }
    }
    static var folderNames: Set<String> { Set(placements.map(\.folder)) }

    struct Rule: Equatable {
        let line: Int
        let patterns: [String: String]
        let space: String
        let folder: String?

        func matches(url: String, title: String) -> Bool {
            let host = URLComponents(string: url)?.host ?? ""
            return patterns.allSatisfy { field, pattern in
                let value = field == "title" ? title : (pattern.contains("://") ? url : host)
                let regex = "^" + pattern.components(separatedBy: "*").map(NSRegularExpression.escapedPattern).joined(separator: ".*") + "$"
                return value.range(of: regex, options: [.regularExpression, .caseInsensitive]) != nil
            }
        }
    }

    struct Invalid: Error { let line: Int }

    var rules: [Rule] = []
    private(set) var invalidLine: Int?

    mutating func reload(_ source: String) {
        do {
            rules = try Self.parse(source)
            invalidLine = nil
        } catch let error as Invalid {
            invalidLine = error.line
        } catch {
            invalidLine = 1
        }
    }

    func matches(url: String, title: String) -> [Rule] {
        rules.filter { $0.matches(url: url, title: title) }
    }

    static func parse(_ source: String) throws -> [Rule] {
        var result: [Rule] = []
        var fields: [String: String] = [:]
        var start = 1
        func finish() throws {
            guard let space = fields["space"], fields["url"] != nil || fields["title"] != nil else {
                throw Invalid(line: start)
            }
            result.append(.init(line: start, patterns: fields.filter { $0.key == "url" || $0.key == "title" },
                                space: space, folder: fields["folder"]))
            fields.removeAll()
        }
        for (index, row) in source.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: .newlines).enumerated() {
            let line = index + 1
            let trimmed = row.trimmingCharacters(in: .whitespaces)
            guard !trimmed.isEmpty, !trimmed.hasPrefix("#") else { continue }
            let field: Substring
            if row.hasPrefix("- ") {
                if !fields.isEmpty { try finish() }
                start = line
                field = row.dropFirst(2)
            } else {
                guard row.hasPrefix("  "), !fields.isEmpty else { throw Invalid(line: line) }
                field = row.dropFirst(2)
            }
            let pair = field.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
            guard pair.count == 2, ["url", "title", "space", "folder"].contains(String(pair[0])),
                  fields[String(pair[0])] == nil else { throw Invalid(line: line) }
            let raw = pair[1].trimmingCharacters(in: .whitespaces)
            guard let value = try? JSONDecoder().decode(String.self, from: Data(raw.utf8)),
                  !value.isEmpty else { throw Invalid(line: line) }
            fields[String(pair[0])] = value
        }
        if !fields.isEmpty { try finish() }
        return result
    }
}
