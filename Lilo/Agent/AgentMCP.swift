import Foundation

/// The MCP subset Lilo serves: the handshake, tool listing and tool calls, over JSON-RPC 2.0.
@MainActor
enum AgentMCP {
    static let supportedProtocolVersions = ["2024-11-05", "2025-03-26", "2025-06-18"]

    /// Tool calls past this many seconds are stopped and answered with an error, before MCP clients give up at 60 s
    /// with a bare timeout.
    static var toolDeadline: TimeInterval = 55
    /// How often a long call tells a client that asked for progress that it still runs.
    static var progressInterval = Duration.seconds(10)

    static func handle(_ message: [String: Any]?, session: AgentSession, control: AgentControl) async -> [String: Any]? {
        guard let message else { return error(id: NSNull(), code: -32700, message: "Parse error") }
        guard let method = message["method"] as? String else {
            // The client answering one of Lilo's own requests.
            if let id = message["id"] as? String, let handle = session.pendingReplies.removeValue(forKey: id) {
                handle(message["result"] as? [String: Any])
            }
            return nil
        }
        let params = message["params"] as? [String: Any] ?? [:]
        guard let id = message["id"] else {
            // Its project folder names its tab folder; the client answers once the handshake is over.
            if method == "notifications/initialized", session.supportsRoots { Task { await fetchProjectName(session, control: control) } }
            if method == "notifications/cancelled", let requestId = params["requestId"] as? AnyHashable { session.requests[requestId]?.cancel() }
            return nil
        }
        session.lastActivity = Date()
        if method.hasPrefix("tools/"), !session.isAuthorized {
            guard session.authorization != nil else { return error(id: id, code: -32002, message: "Call initialize first") }
            if method == "tools/call" {
                if session.isUnanswered { ask(session, control: control) }
                // janis: Program approval failures use the same tool error format and log.
                let name = params["name"] as? String ?? ""
                let message = if session.isRefused {
                    "The user did not allow \(session.clientName) to control Lilo"
                } else if (control.context?.windows.windows.isEmpty ?? true) || control.backgroundHost.isOn {
                    "Lilo asked the user in a notification to allow \(session.clientName)"
                } else {
                    "Lilo is waiting for the user to allow \(session.clientName)"
                }
                let failure = AgentToolError(message, code: "needs_user", consent: session.isRefused ? .denied : nil)
                if control.context?.settingsStore?.get(AgentActionLog.settingKey) != "false" {
                    control.actionLog.record(tool: name, arguments: [:], session: session, host: nil,
                                             ok: false, code: failure.code, possibleCommit: false, startedAt: Date(), consent: failure.consent)
                }
                return result(id: id, failureReply(failure))
            }
        }
        switch method {
        case "initialize":
            if let name = (params["clientInfo"] as? [String: Any])?["name"] as? String, !name.isEmpty { session.clientName = name }
            session.supportsRoots = (params["capabilities"] as? [String: Any])?["roots"] != nil
            // The agent of a conversation Lilo started: the user already chose it, and its tabs go in the conversation.
            if let token = (params["_meta"] as? [String: Any])?["lilo/conversation"] as? String,
               let conversation = control.context?.conversations.conversation(forToken: token),
               let spaceId = conversation.spaceId, let space = control.context?.spaceManager?.space(with: spaceId) {
                session.conversationSpaceId = spaceId
                session.conversationTabId = conversation.tabId
                session.folders[nil] = conversation.folderId
                session.profileId = space.profileId
                control.followConversation(session)
                session.supportsRoots = false
                welcome(session, control: control)
            } else if await control.authorize(session, asking: false) == true {
                welcome(session, control: control)
            } else {
                // Asked once the handshake replied: its tool calls report the wait, so the client never times out.
                ask(session, control: control)
            }
            let requested = params["protocolVersion"] as? String ?? ""
            return result(id: id, [
                "protocolVersion": supportedProtocolVersions.contains(requested) ? requested : supportedProtocolVersions.last ?? "",
                "capabilities": ["tools": [String: Any]()],
                "_meta": ["lilo/toolErrorSchema": ["type": "object", "required": ["lilo/errorCode", "lilo/nextStep"], "properties": [
                    "lilo/errorCode": ["type": "string", "enum": JanisToolCode.allCases.map(\.rawValue)],
                    "lilo/nextStep": ["type": "string"]
                ]]], // janis: Advertise the result metadata contract without changing MCP content types.
                "serverInfo": [
                    "name": "lilo",
                    "version": Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0"
                ]
            ])
        case "ping":
            return result(id: id, [:])
        case "tools/list":
            return result(id: id, ["tools": AgentTools.definitions])
        case "tools/call":
            // Queued behind a freeze, a request whose client cancelled it or left does nothing.
            guard !Task.isCancelled else { return nil }
            let name = params["name"] as? String ?? ""
            let arguments = params["arguments"] as? [String: Any] ?? [:]
            guard JanisAgentPolicy.levels[name] != nil else {
                return result(id: id, failureReply(AgentToolError("Unknown tool: \(name)")))
            }
            guard !control.janisStopped, !session.janisStopped else {
                return result(id: id, failureReply(AgentToolError("Agent actions are stopped", code: "needs_user")))
            }
            QuitSource.noteAgentTool(name)
            session.activeCalls += 1
            let startedAt = Date()
            session.callStartedAt = startedAt
            control.publishActivity()
            control.context?.powerKeeper.browserAgentWorked(session.id)
            defer {
                session.activeCalls -= 1
                // The tabs this call touched keep their dot a moment after it ends, then lose it.
                let now = Date()
                for (id, at) in session.actedOn where at >= startedAt { session.actedOn[id] = now }
                control.publishActivity()
                DispatchQueue.main.asyncAfter(deadline: .now() + AgentControl.actingLinger + 0.1) { [weak control] in control?.publishActivity() }
            }
            // A call the client stopped waiting for still runs: one after it on the same tab runs alongside.
            let tab = (arguments["tabId"] as? NSNumber)?.intValue
            let callId = UUID()
            let overlapping = session.tabCalls.values.filter { $0.tab == tab }.sorted { $0.startedAt < $1.startedAt }
            if let tab { session.tabCalls[callId] = (tab, name, startedAt, AgentCursorView.Mood(tool: name, action: arguments["action"] as? String)) }
            let warning = overlapping.map { call in
                "Warning: \(call.tool), called \(Int(startedAt.timeIntervalSince(call.startedAt))) s ago on this tab, " +
                    "was still running when this call began: both ran at the same time on the page."
            }
            // The call may outlive its reply (a page script that never settles ignores cancellation): its tab
            // stays busy until it really ends.
            let sent = AgentCallSent()
            let work = AgentCallSent.$current.withValue(sent) {
                Task {
                    control.callsInFlight += 1
                    defer {
                        control.callsInFlight -= 1
                        session.tabCalls[callId] = nil
                        control.publishActivity()
                        if let tab { control.sleepWhenIdle(tabNumber: tab) }
                    }
                    // janis: The validated target is woken by agentTab after the policy check.
                    return try await AgentTools.call(name, arguments: arguments, session: session, control: control)
                }
            }
            // A client that asked for progress hears from a long call regularly: MCP clients give up on a quiet
            // request after their own timeout (60 s in the SDKs), well before a script's or a profile wait's.
            let progressToken = (params["_meta"] as? [String: Any])?["progressToken"]
            let heartbeat = progressToken.map { token in
                Task { @MainActor in
                    var beats = 0
                    while true {
                        try? await Task.sleep(for: progressInterval)
                        guard !Task.isCancelled else { return }
                        beats += 1
                        let elapsed = Int(Date().timeIntervalSince(startedAt))
                        let note: [String: Any] = ["jsonrpc": "2.0", "method": "notifications/progress", "params": [
                            "progressToken": token, "progress": beats,
                            "message": session.waitingForUser ? "\(name) waiting for the user's approval in Lilo (\(elapsed) s)" : "\(name) still running after \(elapsed) s"
                        ]]
                        if let line = AgentConnection.line(note) { session.connection.send(line) }
                    }
                }
            }
            defer { heartbeat?.cancel() }
            // A script may ask for its own deadline.
            let takesTimeout = name == "javascript_tool" || name == "run"
            let timeout = takesTimeout ? (arguments["timeout"] as? NSNumber).map { min(max($0.doubleValue, 1), 600) } : nil
            let deadline = timeout ?? toolDeadline
            // Cancelled once the call ends, so it stops holding the call's result.
            var timer: Task<Void, Never>?
            defer {
                timer?.cancel()
                session.janisStops[callId] = nil
            }
            let record = { (ok: Bool, code: String?) in
                guard control.context?.settingsStore?.get(AgentActionLog.settingKey) != "false" else { return }
                control.actionLog.record(
                    tool: name, arguments: arguments, session: session, host: control.actionHost(arguments, session: session),
                    ok: ok, code: code, possibleCommit: sent.write, startedAt: startedAt, consent: sent.consent, profile: sent.profile
                )
            }
            do {
                let content = try await withTaskCancellationHandler {
                    try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<[AgentContent], Error>) in
                        var finished = false
                        let finish = { (outcome: Result<[AgentContent], Error>) in
                            guard !finished else { return }
                            finished = true
                            continuation.resume(with: outcome)
                        }
                        // janis: Stopping does not wait for an in-flight WebKit call.
                        session.janisStops[callId] = {
                            work.cancel()
                            finish(.failure(AgentToolError("Agent actions are stopped", code: sent.write ? "unclear_outcome" : "needs_user")))
                        }
                        if control.janisStopped || session.janisStopped { session.janisStops[callId]?() }
                        Task { finish(await work.result) }
                        timer = Task {
                            try? await Task.sleep(for: .seconds(deadline))
                            guard !Task.isCancelled else { return }
                            work.cancel()
                            finish(.failure(AgentToolError("\(name) did not finish within \(Int(deadline)) s and was stopped: the page may be busy or unresponsive", code: "busy")))
                        }
                    }
                } onCancel: {
                    work.cancel()
                }
                try Task.checkCancellation()
                if control.janisStopped { throw AgentToolError("Agent actions are stopped", code: "needs_user") }
                record(true, nil)
                if session.flow != nil { await AgentFlows.record(name, arguments: arguments, session: session, control: control) }
                // janis: Label at the protocol boundary, including composite calls and images.
                let page = tab != nil || ["run", "browser_batch", "flow_run", "context_summary", "tabs_list", "tabs_context_mcp", "reports_search", "report_share_link", "notes_search", "note_read"].contains(name)
                var reply: [String: Any] = ["content": (warning.map(AgentContent.text) + content).map(\.json)]
                if page {
                    reply["_meta"] = ["lilo/contentTrust": "untrusted page content"]
                    reply["content"] = (warning.map(AgentContent.text) + content).map {
                        $0.json.merging(["_meta": ["lilo/contentTrust": "untrusted page content"]]) { current, _ in current }
                    }
                }
                return result(id: id, reply)
            } catch {
                let source = error as? AgentToolError
                let interrupted = control.janisStopped || Task.isCancelled || source?.code == "busy"
                let code = sent.write && interrupted ? "unclear_outcome" : source?.code ?? "unsupported"
                let failure = AgentToolError(source?.message ?? "The browser could not complete the action", code: code, consent: source?.consent ?? sent.consent, nextStep: code == source?.code ? source?.nextStep : nil)
                record(false, failure.code)
                return result(id: id, failureReply(failure, possibleCommit: sent.write, warnings: warning))
            }
        default:
            return self.error(id: id, code: -32601, message: "Method not found: \(method)")
        }
    }

    // janis: A single machine-readable recovery instruction accompanies each tool error.
    private static func failureReply(_ failure: AgentToolError, possibleCommit: Bool = false, warnings: [String] = []) -> [String: Any] {
        let code = JanisToolCode(rawValue: failure.code ?? "") ?? .unsupported
        var meta = ["lilo/errorCode": code.rawValue, "lilo/nextStep": failure.nextStep ?? code.nextStep]
        if let consent = failure.consent { meta["lilo/consent"] = consent.rawValue }
        var metadata: [String: Any] = meta
        if possibleCommit { metadata["lilo/possibleCommit"] = true }
        return ["content": [AgentContent.text((warnings + ["[\(code.rawValue)] \(failure.message)"]).joined(separator: "\n")).json], "isError": true, "_meta": metadata]
    }

    private static func welcome(_ session: AgentSession, control: AgentControl) {
        session.isAuthorized = true
        control.resumeDroppedSession(into: session)
        control.refreshControlledTabs()
        control.publishActivity()
    }

    /// Only a Deny refuses the session; left unanswered, its next tool call asks again.
    private static func ask(_ session: AgentSession, control: AgentControl) {
        session.isUnanswered = false
        session.authorization = Task { @MainActor in
            switch await control.authorize(session) {
            case true?: welcome(session, control: control)
            case false?: session.isRefused = true
            case nil: session.isUnanswered = !Task.isCancelled
            }
        }
    }

    /// The client's first project folder, asked with `roots/list`; nil when it does not answer within two seconds.
    private static func fetchProjectName(_ session: AgentSession, control: AgentControl) async {
        let id = "lilo-\(session.nextRequestId)"
        session.nextRequestId += 1
        let name = await withCheckedContinuation { (reply: CheckedContinuation<String?, Never>) in
            session.pendingReplies[id] = { result in
                let first = (result?["roots"] as? [[String: Any]])?.first
                reply.resume(returning: first?["name"] as? String ?? (first?["uri"] as? String).flatMap(URL.init(string:))?.lastPathComponent)
            }
            if let line = AgentConnection.line(["jsonrpc": "2.0", "id": id, "method": "roots/list"]) { session.connection.send(line) }
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak session] in session?.pendingReplies.removeValue(forKey: id)?(nil) }
        }
        guard let name, !name.isEmpty else { return }
        session.projectName = name
        control.renameFolder(of: session)
    }

    private static func result(id: Any, _ result: [String: Any]) -> [String: Any] {
        ["jsonrpc": "2.0", "id": id, "result": result]
    }

    private static func error(id: Any, code: Int, message: String, data: [String: Any]? = nil) -> [String: Any] {
        var error: [String: Any] = ["code": code, "message": message]
        error["data"] = data
        return ["jsonrpc": "2.0", "id": id, "error": error]
    }
}

enum AgentContent {
    case text(String)
    /// A PNG, base64 encoded off the main thread.
    case image(String)

    var json: [String: Any] {
        switch self {
        case .text(let text): ["type": "text", "text": text]
        case .image(let base64): ["type": "image", "data": base64, "mimeType": "image/png"]
        }
    }
}

struct AgentToolError: LocalizedError {
    let message: String
    /// Stable and machine-readable, sent as `_meta["lilo/errorCode"]`: "needs_user" when only the user can unblock the call.
    let code: String?
    /// The consent answer behind a `needs_user` refusal, sent as `_meta["lilo/consent"]`.
    let consent: ConsentAnswer?
    let nextStep: String?
    init(_ message: String, code: String? = nil, consent: ConsentAnswer? = nil, nextStep: String? = nil) {
        self.message = message
        self.code = code
        self.consent = consent
        self.nextStep = nextStep
    }
    var errorDescription: String? { message }
}

/// Marks a tool call that sent something that can change the site (a click, Enter, a write request), so its failure
/// tells the agent to read the site back before trying again.
@MainActor
final class AgentCallSent {
    @TaskLocal static var current: AgentCallSent?
    var write = false
    // janis: Recorded per call, even when a session has concurrent tools.
    var consent: ConsentAnswer?
    var profile: String?
    var approval: JanisAgentPolicy.ActionApproval?
}
