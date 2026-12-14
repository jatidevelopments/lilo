import Foundation

// janis: An agent runs the same import as the Import page, after the user allows it in Lilo's consent drawer.
extension AgentControl {
    static let janisImportKinds: Set<ImportKind> = [.bookmarks, .tabs, .history, .cookies]

    func janisImportTool(_ arguments: [String: Any], session: AgentSession) async throws -> [String: Any] {
        guard let context, context.windows.activeWindow?.janisMakeImporter != nil else {
            throw AgentToolError("No Lilo window is open".localized, code: "busy", nextStep: "Open a window and retry.".localized)
        }
        let sourceId = arguments["source"] as? String ?? "browseros"
        guard let requested = arguments["kinds"] == nil ? ["bookmarks", "tabs", "history"] : arguments["kinds"] as? [String] else {
            throw AgentToolError("kinds must be a list".localized, code: "unsupported")
        }
        let kinds = Set(requested.compactMap(ImportKind.init(rawValue:))).intersection(Self.janisImportKinds)
        guard !kinds.isEmpty, kinds.count == Set(requested).count else {
            throw AgentToolError("Choose among bookmarks, tabs, history and cookies".localized, code: "unsupported")
        }
        let home = FileManager.default.homeDirectoryForCurrentUser
        let sources = await Task.detached { BrowserImportScanner.scan(home: home) }.value
        guard let source = sources.first(where: { $0.id == sourceId }) else {
            throw AgentToolError("Browser is unavailable".localized, code: "not_found",
                                 nextStep: "Choose one of: \(sources.map(\.id).joined(separator: ", "))")
        }
        guard !source.needsFullDiskAccess else {
            throw AgentToolError("Lilo needs Full Disk Access to read this browser".localized, code: "needs_user")
        }
        // A second run adds every bookmark and tab again: only an explicit `again` repeats it.
        if source.id == "browseros", !kinds.isDisjoint(with: [.bookmarks, .tabs]), arguments["again"] as? Bool != true,
           let personal = context.profileManager?.defaultProfile?.id,
           context.spaceManager?.spaces(for: personal).contains(where: { $0.name.hasPrefix("BrowserOS · ") }) == true {
            throw AgentToolError("BrowserOS was already imported".localized, code: "conflict",
                                 nextStep: "Import history only, or pass again: true.".localized)
        }
        let label = unsafe String(format: "Import %@ from %@".localized, kinds.map(\.rawValue).sorted().joined(separator: ", "), source.name)
        let answer = await askAboutAction(["kind": "import", "label": label, "site": source.name, "tab": "Lilo"],
                                          engine: nil, session: session)
        AgentCallSent.current?.consent = answer
        switch answer {
        case .allowed: break
        case .denied: throw AgentToolError("The user declined the import".localized, code: "needs_user", consent: .denied)
        case .expired: throw Self.expiredConsentError(timeout: Self.actionConsentTimeout)
        case .unavailable: throw Self.unavailableConsentError
        }
        try Task.checkCancellation()
        guard !janisStopped, !session.janisStopped, !session.connection.isClosed,
              let makeImporter = context.windows.activeWindow?.janisMakeImporter else { throw JanisAgentPolicy.changed }
        AgentCallSent.current?.write = true
        let selections = source.profiles.map {
            BrowserImporter.Selection(sourceId: source.id, profileId: $0.id, kinds: kinds, extensionIds: [])
        }
        let summary = await makeImporter().run(selections, sources: sources) { _ in }
        return ["summary": summary.map { item in
            var row: [String: Any] = ["profile": item.profileId, "kind": item.kind.rawValue, "imported": item.imported,
                                      "skipped": item.skipped]
            if let error = item.error { row["error"] = error }
            return row
        }]
    }
}
