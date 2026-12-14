import Foundation
import WebKit

// janis: Capabilities are granted to a target, never inherited from the session's profile.
@MainActor
enum JanisAgentPolicy {
    enum Level: Int { case metadata = 1, read, input, structure, consequential }
    enum Profile: String { case disposable, work, personal }

    static let levels: [String: Level] = [
        "notes_search": .read, "note_read": .read, "note_write": .consequential,
        "reports_search": .read, "report_open": .read, "report_status": .read,
        "report_comment": .consequential, "report_share_link": .read,
        "context_summary": .metadata, "tabs_list": .metadata, "tabs_context_mcp": .metadata, "list_profiles": .metadata,
        "browser_config": .metadata, "list_connected_browsers": .metadata,
        "download": .read, "page_pdf": .read, "read_page": .read, "find": .read, "get_page_text": .read, "wait_for": .read,
        "read_console_messages": .read, "read_network_requests": .read, "network_response": .read,
        "navigate": .input, "form_input": .input, "javascript_tool": .input, "fetch": .input,
        "computer": .input, "resize_window": .input, "file_upload": .input, "upload_image": .input,
        "gif_creator": .input, "devtools_command": .input, "devtools_events": .input,
        "cookies": .input, "network_mock": .input, "emulate": .input, "performance": .input,
        "run": .input, "browser_batch": .input, "flow_start": .input, "flow_save": .input, "flow_run": .input,
        "folder_create": .structure, "folder_rename": .structure, "folder_delete": .structure,
        "rules_explain": .metadata, "rules_apply": .structure, "browser_import": .consequential,
        "checkpoint_create": .structure, "checkpoint_list": .metadata, "checkpoint_restore": .structure,
        "batch_undo": .structure, "structure_batch": .structure, "tabs_archive": .structure, "tabs_dedupe": .structure, "tabs_close": .structure, "tabs_move": .structure, "tabs_create_mcp": .structure, "tabs_close_mcp": .structure, "switch_profile": .structure,
        "reset_profile": .structure, "select_browser": .structure, "switch_browser": .structure
    ]

    static func hasPageEngine(_ tab: Tab) -> Bool { tab.kind == .web }

    static let safeCommands: Set<String> = ["Page.getResourceTree", "DOM.getDocument"]
    static let workKey = "janisWorkProfileId"

    static func level(_ name: String, _ arguments: [String: Any]) throws -> Level {
        guard let level = levels[name] else { throw AgentToolError("Tool is unavailable") }
        if name == "computer", let action = arguments["action"] as? String, ["screenshot", "zoom"].contains(action) { return .read }
        if name == "tabs_context_mcp", arguments["createIfEmpty"] as? Bool == true || arguments["title"] != nil { return .structure }
        if name == "report_status", arguments["status"] != nil { return .consequential }
        return level
    }

    static func check(_ name: String, level: Level, arguments: [String: Any], profile: Profile, own: Bool) throws {
        if profile != .disposable {
            switch name {
            case "cookies", "devtools_events", "network_mock", "performance":
                throw AgentToolError("This tool can expose protected browser data")
            case "devtools_command":
                guard let method = arguments["method"] as? String, safeCommands.contains(method) else {
                    throw AgentToolError("This inspector command is unavailable for protected profiles")
                }
            default: break
            }
        }
        if profile == .personal, name == "fetch",
           !["GET", "HEAD", "OPTIONS"].contains((arguments["method"] as? String ?? "GET").uppercased()) {
            throw personalConsequential
        }
        if !own && name == "network_response", arguments["har"] as? Bool == true {
            throw AgentToolError("HAR export is unavailable outside your own area")
        }
    }

    static func requiresConsent(_ level: Level, profile: Profile) -> Bool {
        profile == .personal && (level == .read || level == .input)
    }

    // The isolated-world check is bound to the selected frame and runs in the same
    // JavaScript invocation as the operation, including across a same-URL reload.
    struct Document {
        let tabId: UUID
        let token: String
        let url: URL?
        let origin: String
    }

    struct ActionApproval {
        let document: Document
        let frame: WKFrameInfo?
        let spaceId: UUID
    }

    struct DocumentAccess {
        let document: Document
        let frame: WKFrameInfo?
        let ref: String?
    }

    @TaskLocal static var documentAccess: DocumentAccess?
    static var document: Document? { documentAccess?.document }
    @TaskLocal static var foreignTab: UUID?
    static let personalConsequential = AgentToolError(
        "Consequential actions are unavailable in the personal profile", code: "needs_user",
        nextStep: "Perform this action yourself in Lilo.".localized
    )
    static let workUnavailable = AgentToolError(
        "The work profile is unavailable", code: "unsupported", nextStep: "Restart Lilo.".localized
    )
    static let changed = AgentToolError("The approved tab, document, frame or origin changed", code: "conflict")
}

enum JanisToolCode: String, CaseIterable {
    case needsUser = "needs_user"
    case notFound = "not_found"
    case conflict, busy, unsupported
    case unclearOutcome = "unclear_outcome"

    var nextStep: String {
        switch self {
        case .needsUser: "Confirm the action in Lilo.".localized
        case .notFound: "Choose an available Space or tab in Lilo.".localized
        case .conflict: "Read the current tab again.".localized
        case .busy: "Retry when the browser is ready.".localized
        case .unsupported: "Choose a supported action.".localized
        case .unclearOutcome: "Check the status on the website.".localized
        }
    }
}

extension AgentControl {
    func janisDisposableStore(_ engine: WKWebViewTab, session: AgentSession) -> Bool {
        guard let spaceId = session.isolatedSpaceId,
              let profiles = context?.profileManager else { return false }
        let store = engine.wkWebView.configuration.websiteDataStore
        return !store.isPersistent && profiles.privateSpaceId(of: store) == spaceId
    }

    func janisProfile(of space: Space) -> JanisAgentPolicy.Profile {
        janisProfile(id: space.profileId)
    }

    func janisProfile(id: UUID?) -> JanisAgentPolicy.Profile {
        guard let id else { return .disposable }
        if context?.settingsStore?.get(Self.agentsProfileKey) == id.uuidString { return .disposable }
        if context?.settingsStore?.get(JanisAgentPolicy.workKey) == id.uuidString { return .work }
        return .personal
    }

    func janisDocument(_ engine: WKWebViewTab, frame: WKFrameInfo? = nil) async throws -> JanisAgentPolicy.Document {
        let source = "return [globalThis.__janisDocument ??= token, location.origin, location.href].join('\\n')"
        let url = engine.currentURL
        let result = try? await engine.wkWebView.callAsyncJavaScript(
            source, arguments: ["token": UUID().uuidString], in: frame, contentWorld: AgentInput.world
        ) as? String
        guard let result, let origin = result.split(separator: "\n").dropFirst().first, engine.currentURL == url else { throw JanisAgentPolicy.changed }
        return .init(tabId: engine.id, token: result, url: url, origin: String(origin))
    }

    func janisValidate(
        _ approval: JanisAgentPolicy.ActionApproval, engine: WKWebViewTab, session: AgentSession
    ) async throws {
        try Task.checkCancellation()
        guard !janisStopped, !session.janisStopped, !session.connection.isClosed else {
            throw AgentToolError("Agent actions are stopped", code: "needs_user")
        }
        let current = try await janisDocument(engine, frame: approval.frame)
        guard current.token == approval.document.token, current.url == approval.document.url,
              current.tabId == approval.document.tabId,
              context?.browserState.owningSpaceId(forTab: engine.id) == approval.spaceId,
              context?.browserState.liveEngine(forTab: engine.id) === engine else { throw JanisAgentPolicy.changed }
        try Task.checkCancellation()
        guard !janisStopped, !session.janisStopped, !session.connection.isClosed else {
            throw AgentToolError("Agent actions are stopped", code: "needs_user")
        }
    }

    func janisConsent(
        tool: String, tab: Tab, engine: WKWebViewTab, session: AgentSession, ref: String?, level: JanisAgentPolicy.Level, arguments: [String: Any]
    ) async throws -> JanisAgentPolicy.DocumentAccess {
        guard let spaceId = context?.browserState.owningSpaceId(forTab: tab.id) else { throw JanisAgentPolicy.changed }
        let frame: WKFrameInfo?
        if let ref { frame = try await AgentTools.frame(holding: ref, in: engine) } else { frame = nil }
        let document = try await janisDocument(engine, frame: frame)
        let approval = JanisAgentPolicy.ActionApproval(document: document, frame: frame, spaceId: spaceId)
        if level == .input, tool == "computer" {
            _ = try await AgentInteractionTools.gateComputerAction(arguments, frame: frame, engine: engine, session: session, control: self, personal: true)
            try await janisValidate(approval, engine: engine, session: session)
        } else if tool == "form_input", ref != nil {
            let classified = try await AgentTools.page(engine, "consequential", ref.map { ["ref": $0] } ?? [:], in: frame)
            if (classified as? [String: Any])?["label"] is String { throw JanisAgentPolicy.personalConsequential }
            try await janisValidate(approval, engine: engine, session: session)
        }
        let origin = document.origin
        let cacheable = level == .read && origin != "null"
        if cacheable, session.janisReadOrigins.contains(origin) {
            try await janisValidate(approval, engine: engine, session: session)
            return .init(document: document, frame: frame, ref: ref)
        }
        let site = origin == "null" ? (frame?.request.url ?? document.url)?.host() ?? "" : origin
        let action = ["kind": tool, "label": ref.map { "\(tool) (\($0))" } ?? tool, "site": site, "tab": engine.currentTitle ?? ""]
        let revision = session.janisReadConsentRevision
        let answer: ConsentAnswer
        if cacheable {
            let question = session.janisReadQuestions[origin] ?? (
                id: UUID(), task: Task { @MainActor in
                    await askAboutAction(action, engine: engine, session: session)
                }
            )
            session.janisReadQuestions[origin] = question
            answer = await question.task.value
            // A denial, stop or disconnect may have invalidated this question while it was presented.
            if session.janisReadConsentRevision != revision {
                try Task.checkCancellation()
                if answer == .denied {
                    throw AgentToolError("Personal tab access was declined", code: "needs_user", consent: answer)
                }
                throw JanisAgentPolicy.changed
            }
            // Keep the resolved question until validation completes so a concurrent reader can reuse it.
            defer {
                if session.janisReadQuestions[origin]?.id == question.id {
                    session.janisReadQuestions[origin] = nil
                }
            }
            try await janisFinishConsent(answer, approval: approval, engine: engine, session: session)
            guard session.janisReadConsentRevision == revision else { throw JanisAgentPolicy.changed }
            session.janisReadOrigins.insert(origin)
        } else {
            answer = await askAboutAction(action, engine: engine, session: session)
            try await janisFinishConsent(answer, approval: approval, engine: engine, session: session)
        }
        return .init(document: document, frame: frame, ref: ref)
    }
    private func janisFinishConsent(
        _ answer: ConsentAnswer, approval: JanisAgentPolicy.ActionApproval, engine: WKWebViewTab, session: AgentSession
    ) async throws {
        AgentCallSent.current?.consent = answer
        try Task.checkCancellation()
        switch answer {
        case .allowed:
            try await janisValidate(approval, engine: engine, session: session)
        case .denied:
            session.invalidateJanisReadConsent()
            throw AgentToolError("Personal tab access was declined", code: "needs_user", consent: answer)
        case .expired:
            throw Self.expiredConsentError(timeout: Self.actionConsentTimeout)
        case .unavailable:
            throw Self.unavailableConsentError
        }
    }
}
