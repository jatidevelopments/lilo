import Foundation
import WebKit

// janis: Capabilities are granted to a target, never inherited from the session's profile.
@MainActor
enum JanisAgentPolicy {
    enum Level: Int { case metadata = 1, read, input, structure }
    enum Profile: String { case disposable, work, personal }

    static let levels: [String: Level] = [
        "tabs_list": .metadata, "tabs_context_mcp": .metadata, "list_profiles": .metadata,
        "browser_config": .metadata, "list_connected_browsers": .metadata,
        "read_page": .read, "find": .read, "get_page_text": .read, "wait_for": .read,
        "read_console_messages": .read, "read_network_requests": .read, "network_response": .read,
        "navigate": .input, "form_input": .input, "javascript_tool": .input, "fetch": .input,
        "computer": .input, "resize_window": .input, "file_upload": .input, "upload_image": .input,
        "gif_creator": .input, "devtools_command": .input, "devtools_events": .input,
        "cookies": .input, "network_mock": .input, "emulate": .input, "performance": .input,
        "run": .input, "browser_batch": .input, "flow_start": .input, "flow_save": .input, "flow_run": .input,
        "tabs_create_mcp": .structure, "tabs_close_mcp": .structure, "switch_profile": .structure,
        "reset_profile": .structure, "select_browser": .structure, "switch_browser": .structure
    ]

    static let safeCommands: Set<String> = ["Page.getResourceTree", "DOM.getDocument"]
    static let workKey = "janisWorkProfileId"

    static func level(_ name: String, _ arguments: [String: Any]) throws -> Level {
        guard let level = levels[name] else { throw AgentToolError("Tool is unavailable") }
        if name == "computer", let action = arguments["action"] as? String, ["screenshot", "zoom"].contains(action) { return .read }
        if name == "tabs_context_mcp", arguments["createIfEmpty"] as? Bool == true || arguments["title"] != nil { return .structure }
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
            throw AgentToolError("Consequential actions are unavailable in the personal profile")
        }
        if !own && name == "network_response", arguments["har"] as? Bool == true {
            throw AgentToolError("HAR export is unavailable outside your own area")
        }
        if !own && level.rawValue > Level.read.rawValue {
            throw AgentToolError("Whole Browser access is read-only outside your own area", code: level == .input ? "needs_user" : "unsupported")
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
        if context?.settingsStore?.get(Self.agentsProfileKey) == space.profileId.uuidString { return .disposable }
        if context?.settingsStore?.get(JanisAgentPolicy.workKey) == space.profileId.uuidString { return .work }
        return .personal
    }

    func janisDocument(_ engine: WKWebViewTab, frame: WKFrameInfo? = nil) async throws -> JanisAgentPolicy.Document {
        let source = "return [globalThis.__janisDocument ??= token, location.origin, location.href].join('\\n')"
        let url = engine.currentURL
        let result = try? await engine.wkWebView.callAsyncJavaScript(
            source, arguments: ["token": UUID().uuidString], in: frame, contentWorld: AgentInput.world
        ) as? String
        guard let result, engine.currentURL == url else { throw JanisAgentPolicy.changed }
        return .init(tabId: engine.id, token: result, url: url)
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
    }

    func janisConsent(
        tool: String, tab: Tab, engine: WKWebViewTab, session: AgentSession, ref: String?
    ) async throws -> JanisAgentPolicy.DocumentAccess {
        guard let spaceId = context?.browserState.owningSpaceId(forTab: tab.id) else { throw JanisAgentPolicy.changed }
        let frame: WKFrameInfo?
        if let ref { frame = try await AgentTools.frame(holding: ref, in: engine) } else { frame = nil }
        let document = try await janisDocument(engine, frame: frame)
        let site = (frame?.request.url ?? document.url)?.host() ?? ""
        let answer = await askAboutAction(
            ["kind": tool, "label": ref.map { "\(tool) (\($0))" } ?? tool, "site": site, "tab": engine.currentTitle ?? ""],
            engine: engine, session: session
        )
        AgentCallSent.current?.consent = answer
        try Task.checkCancellation()
        guard answer == .allowed else {
            throw AgentToolError("Personal tab access requires approval", code: "needs_user", consent: answer)
        }
        try await janisValidate(.init(document: document, frame: frame, spaceId: spaceId), engine: engine, session: session)
        return .init(document: document, frame: frame, ref: ref)
    }
}
