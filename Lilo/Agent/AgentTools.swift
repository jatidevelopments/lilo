import CryptoKit
import Foundation
import WebKit

/// The tools an agent sees, named and shaped like Claude in Chrome's so agents need nothing new.
@MainActor
enum AgentTools {
    static let definitions: [[String: Any]] = tabAndPageDefinitions + AgentInteractionTools.definitions + AgentDevTools.definitions + AgentFlows.definitions + AgentBrowserConfig.definitions
    static let toolNames = Set(definitions.compactMap { $0["name"] as? String })

    private static let tabAndPageDefinitions: [[String: Any]] = [
        // janis: Browser-wide discovery uses the same visibility rules as tab lookups.
        tool("notes_search", "Search Markdown paths and contents in the configured Vault.",
             ["query": prop("string", "Text to find."),
              "limit": prop("integer", "Result limit, 20 by default, clamped to 1–100.")], required: ["query"]),
        tool("note_read", "Read a Markdown note from the configured Vault.",
             ["path": prop("string", "Vault-relative Markdown path.")], required: ["path"]),
        tool("note_write", "Create a new Markdown note or append to an existing one after approval.",
             ["path": prop("string", "Vault-relative Markdown path."),
              "text": prop("string", "Markdown to write."),
              "operationId": prop("string", "UUID to reuse when retrying the same write."),
              "mode": ["type": "string", "enum": ["create", "append"]]],
             required: ["path", "text", "operationId", "mode"]),
        tool("reports_search", "Search indexed Reports titles and text in Reports CLI order.", [
            "query": prop("string", "Search words."), "limit": prop("integer", "Result limit, 15 by default.")
        ], required: ["query"]),
        tool("report_open", "Open a report in a Lilo document tab.",
             ["id": prop("string", "Report family ID from reports_search.")], required: ["id"]),
        tool("report_status", "Read a report status or mark it opened or done with approval.", [
            "id": prop("string", "Report family ID from reports_search."),
            "status": ["type": "string", "enum": ["opened", "done"], "description": "Omit to read the current status."]
        ], required: ["id"]),
        tool("report_comment", "Add a comment to a report with approval.", [
            "id": prop("string", "Report family ID from reports_search."), "body": prop("string", "Comment text."),
            "page": prop("integer", "One-based page, 1 by default."),
            "operationId": prop("string", "Caller-generated negative signed 64-bit decimal ID. Reuse it for retries.")
        ], required: ["id", "body", "operationId"]),
        tool("report_share_link", "Read the active share link for the displayed report version.",
             ["id": prop("string", "Report family ID from reports_search.")], required: ["id"]),
        tool("folder_create", "Create a folder in a Space.",
             ["spaceId": prop("string", "Space ID."), "name": prop("string", "Folder name.")], required: ["spaceId", "name"]),
        tool("folder_rename", "Rename a folder.",
             ["spaceId": prop("string", "Space ID."), "folderId": prop("string", "Folder ID."), "name": prop("string", "New folder name.")], required: ["spaceId", "folderId", "name"]),
        tool("folder_delete", "Delete an empty folder.",
             ["spaceId": prop("string", "Space ID."), "folderId": prop("string", "Folder ID.")], required: ["spaceId", "folderId"]),
        tool("tabs_dedupe", "Close older duplicate URLs in one Space, ignoring fragments.", [
            "spaceId": prop("string", "Space ID.")
        ], required: ["spaceId"]),
        tool("browser_import", "Import bookmarks, tabs, history or cookies from another browser after the user allows it.", [
            "source": prop("string", "Browser ID, browseros by default."),
            "kinds": ["type": "array", "items": ["type": "string"], "description": "bookmarks, tabs, history, cookies; default the first three."],
            "again": prop("boolean", "Repeat a BrowserOS import that already ran.")
        ]),
        tool("rules_explain", "Explain the first matching sorting rule and any later matches.",
             ["url": prop("string", "Tab URL."), "title": prop("string", "Tab title.")], required: ["url"]),
        tool("rules_apply", "Apply the first matching sorting rule as a structure batch.",
             ["tabId": prop("integer", "Target tab ID.")], required: ["tabId"]),
        tool("checkpoint_create", "Save a structure checkpoint for a persistent profile.",
             ["profileId": prop("string", "Persistent profile ID.")], required: ["profileId"]),
        tool("checkpoint_list", "List structure checkpoints for a persistent profile.",
             ["profileId": prop("string", "Persistent profile ID.")], required: ["profileId"]),
        tool("checkpoint_restore", "Restore a structure checkpoint and archive newer tabs.",
             ["profileId": prop("string", "Persistent profile ID."), "checkpointId": prop("string", "Checkpoint ID.")],
             required: ["profileId", "checkpointId"]),
        tool("batch_undo", "Undo a structure batch from this connection.", [
            "batchId": prop("string", "The committed batch ID.")
        ], required: ["batchId"]),
        tool("structure_batch", "Apply an ordered batch of tab and folder operations within one profile.", [
            "steps": ["type": "array", "items": ["type": "object", "properties": [
                "name": ["type": "string", "enum": ["tabs_move", "folder_create", "folder_rename", "folder_delete",
                                                    "tabs_close", "tabs_archive", "tabs_dedupe"]],
                "input": prop("object", "Arguments for the named operation.")
            ], "required": ["name", "input"]]]
        ], required: ["steps"]),
        tool("tabs_archive", "Archive tabs within one profile.", [
            "tabIds": ["type": "array", "items": ["type": "integer"]]
        ], required: ["tabIds"]),
        tool("tabs_close", "Close tabs within one profile.", [
            "tabIds": ["type": "array", "items": ["type": "integer"]]
        ], required: ["tabIds"]),
        tool("tabs_move", "Move tabs within a profile.", [
            "tabIds": ["type": "array", "items": ["type": "integer"]],
            "spaceId": prop("string", "Destination Space ID."),
            "folderId": prop("string", "Optional destination folder ID.")
        ], required: ["tabIds", "spaceId"]),
        tool("context_summary", "Summarize the active Space, visible open tabs and up to ten recent public page visits.", [:]),
        tool("tabs_list", "List accessible Spaces, profiles and tabs.", [:]),
        // janis: Export via the same AppKit print operation as Print Page.
        tool("download", "Download an HTTP(S) file using the target tab’s profile.", [
            "tabId": prop("integer", "Target tab ID."), "url": prop("string", "File URL.")
        ], required: ["tabId", "url"]),
        tool("page_pdf", "Save the target page as an A4 PDF in Downloads/lilo.", ["tabId": prop("integer", "Target tab ID.")], required: ["tabId"]),
        tool("tabs_context_mcp", """
            Get context information about your tab group in Lilo's Agents space. Returns all tab IDs inside the group if it \
            exists. You must get the context at least once before using other browser tools so you know what tabs exist. \
            Each new conversation should create its own new tab (using tabs_create_mcp) rather than reusing existing tabs, \
            unless the user explicitly asks to use an existing tab. Each title gets its own group: conversations and subagents \
            sharing one connection stay apart by passing their own title, and come back to their group with the same title. \
            Use only the tabs you created or were given. The user's private tabs are never listed nor reachable. An error starting with [needs_user] means only the user can unblock it: ask them.
            """, [
                "createIfEmpty": prop("boolean", "Creates your tab group with an empty tab if none exists."),
                "title": prop("string", "What you are working on, in 2 to 4 words (\"Signup flow\", \"CSV export bug\"): your group's name the user sees, and which group is listed.")
            ]),
        tool("tabs_create_mcp", """
            Creates a new empty tab in your tab group, in the background. Tabs you create are yours to clean up: \
            close each one with tabs_close_mcp as soon as you no longer need it.
            """, [
                "title": prop("string", "What you are working on, in 2 to 4 words: your group's name the user sees, and which group the tab goes in."),
                "isolated": prop("boolean", """
                    True to open a tab in your connection's disposable Space even if another profile is selected. \
                    Its cookie and storage data are discarded when you disconnect.
                    """)
            ]),
        tool("tabs_close_mcp", "Closes a tab of your tab group.", ["tabId": prop("number", "The tab to close.")], required: ["tabId"]),
        tool("navigate", """
            Navigate a tab to a URL, go "back" or "forward" in its history, or "reload". Waits for redirects, \
            script ones included, and for the page to settle (loaded, no request in flight, DOM still), then gives the \
            final URL and title.
            A JSON or plain text response comes back in the reply.
            """, [
                "url": prop("string", "The URL to load (the scheme defaults to https://), or \"back\", \"forward\" or \"reload\"."),
                "tabId": prop("number", "The tab to navigate.")
            ], required: ["url", "tabId"]),
        tool("read_page", """
            Get an accessibility tree of the page: each element as role, name and a ref like [ref_N] that the other \
            tools accept. Use filter "interactive" for clickable and typable elements only. Iframes follow the page, \
            their refs prefixed by their frame (f1a2b3_ref_N). viewport: true keeps only the elements on or near \
            the screen, each with its box.
            """, [
                "tabId": prop("number", "The tab to read."),
                "filter": ["type": "string", "enum": ["interactive", "all"], "description": "\"all\" (default) or \"interactive\"."],
                "ref_id": prop("string", "Read only this element's subtree."),
                "depth": prop("number", "Maximum tree depth (default 15)."),
                "max_chars": prop("number", "Maximum characters of output (default 50000)."),
                "viewport": prop("boolean", "Only elements on or within 100 px of the screen's edge, each line ending in box=\"x,y,w,h\" in viewport pixels.")
            ], required: ["tabId"]),
        tool("find", "Find elements whose role, name or text contains `query`, case-insensitively. Returns up to 20 refs, of shown elements only.", [
            "query": prop("string", "Text to look for."), "tabId": prop("number", "The tab to search.")
        ], required: ["query", "tabId"]),
        tool("wait_for", """
            Wait until a text or an element shows, until it is gone, until a control is enabled, or until the tab \
            is at a URL: an upload finishing, a reply appearing, a Post button turning active, a redirect after \
            sign-in. Use it instead of sleeping or polling with javascript_tool. Takes one of text, selector, role \
            or url. Text, selector and role are checked in the page (not its frames) at once, then after each DOM \
            change, at most every 100 ms; url is checked at once, then when the tab's URL or loading state changes.
            """, [
                "text": prop("string", "Text that must show, case-insensitively."),
                "selector": prop("string", "A CSS selector, instead of text."),
                "role": prop("string", "An element's role as read_page gives it (button, link, textbox, heading...), instead of text."),
                "name": prop("string", "With role: part of the element's name as read_page gives it, case-insensitively."),
                "url": prop("string", "Part of the tab's URL, or with * for any run of characters a pattern for the whole URL (*/orders/*), case-sensitively. Takes no state."),
                "state": ["type": "string", "enum": ["visible", "hidden", "enabled"],
                          "description": "visible (default): until it shows; hidden: until it is gone; enabled: until the selector's or role's element shows, not disabled."],
                "timeout": prop("number", "Seconds, 10 by default, up to 50."),
                "tabId": prop("number", "The tab.")
            ], required: ["tabId"]),
        tool("get_page_text", "Extract the visible text of the page, article or main content first.", [
            "tabId": prop("number", "The tab to read."), "max_chars": prop("number", "Maximum characters of output (default 50000).")
        ], required: ["tabId"]),
        tool("form_input", """
            Set the value of a form element (input, textarea, select, checkbox, contenteditable) by ref. A native date, time \
            or color picker draws outside the page and never shows in a screenshot: set those inputs here instead of clicking. \
            The reply gives what the element holds right after its input and change events, with a warning when the page \
            changed or rejected the value; for a password, card or one-time code field, only whether it holds the value. \
            The reply also lists the page's structure changes the set caused.
            """, [
            "ref": prop("string", "The element's ref from read_page or find."),
            "value": ["type": ["string", "boolean", "number"], "description": "The value; a boolean for a checkbox."],
            "tabId": prop("number", "The tab.")
        ], required: ["ref", "value", "tabId"]),
        tool("javascript_tool", """
            Execute JavaScript in the page. Top-level await works, and the value of the last expression is returned. \
            It runs once, in the page as it is: for code that runs before the page's own scripts on every load, \
            like a guard or a stub, use emulate initScript. The user's approval covers clicks, Enter and fetch, not \
            this code: never use it to do what the user denied or has not allowed yet.
            """, [
                "action": ["type": "string", "enum": ["javascript_exec"], "description": "Always \"javascript_exec\"."],
                "text": prop("string", "The JavaScript code to run."),
                "timeout": prop("number", "Seconds before the call is stopped, 55 by default, up to 600: for a long fetch or wait. Past 60 s your MCP client may stop waiting first, unless it takes progress notifications."),
                "tabId": prop("number", "The tab.")
            ], required: ["action", "text", "tabId"]),
        tool("fetch", """
            Send an HTTP request from a tab, as its page would with fetch(): from its origin, under its CORS rules, \
            with its profile's cookies (credentials). A relative URL resolves against the page. Returns status, final \
            URL, response headers (never Set-Cookie or Authorization) and the body, cut at maxBytes with truncated: true. \
            Requests with write methods require approval and are unavailable on personal tabs.
            """, [
                "url": prop("string", "The URL to request."),
                "method": prop("string", "GET by default."),
                "headers": ["type": "object", "description": "Request headers by name. The browser sets Cookie itself."],
                "body": ["type": ["string", "object", "array"], "description": "The request body: a string, or JSON for an object."],
                "credentials": ["type": "string", "enum": ["same-origin", "include", "omit"],
                                "description": "Which requests carry cookies, as fetch's option: same-origin by default, include for a cross-origin API that allows them."],
                "responseType": ["type": "string", "enum": ["text", "json", "base64"], "description": "How the body comes back: text (default), parsed json, or base64 for binary."],
                "maxBytes": prop("number", "Most bytes of the body read, 1048576 (1 MB) by default, up to 10485760."),
                "tabId": prop("number", "The tab whose page sends the request.")
            ], required: ["url", "tabId"])
    ]

    static func call(
        _ name: String, arguments: [String: Any], session: AgentSession, control: AgentControl
    ) async throws -> [AgentContent] {
        // janis: Batch, run and flow steps re-enter this boundary for each nested tool.
        try Task.checkCancellation()
        guard !control.janisStopped, !session.janisStopped, !session.connection.isClosed else {
            throw AgentToolError("Agent actions are stopped", code: "needs_user")
        }
        let level = try JanisAgentPolicy.level(name, arguments)
        if ["notes_search", "note_read", "note_write"].contains(name) {
            do {
                return try await noteTool(name, arguments: arguments, level: level, session: session, control: control)
            } catch let failure as JanisNotes.Failure {
                let nextStep = switch failure {
                case .conflict: "Choose the version to save."
                case .tooLarge: "Choose a note smaller than 2 MB."
                case .notLocal: "Download the note from iCloud first."
                default: "Choose an available note."
                }
                throw AgentToolError(failure.rawValue, code: failure.rawValue, nextStep: nextStep.localized)
            }
        }
        if ["reports_search", "report_open", "report_status", "report_comment", "report_share_link"].contains(name) {
            guard arguments["tabId"] == nil else { throw AgentToolError("Use a report family ID", code: "unsupported") }
            do {
                return try await reportTool(name, arguments: arguments, level: level, session: session, control: control)
            } catch let failure as ReportsIndex.Failure {
                throw AgentToolError(failure.rawValue, code: failure.rawValue, nextStep: failure.nextStep.localized)
            }
        }
        let target = control.janisTarget(arguments["tabId"], session: session)
        if let (space, tab, owned) = target {
            let profile = control.janisProfile(of: space)
            AgentCallSent.current?.profile = profile.rawValue
            try JanisAgentPolicy.check(name, level: level, arguments: arguments, profile: profile, own: owned)
            await control.wake(tabNumber: control.number(for: tab.id))
            try Task.checkCancellation()
            guard let resolved = control.janisTarget(arguments["tabId"], session: session),
                  resolved.0.id == space.id, resolved.1.id == tab.id, resolved.2 == owned,
                  !session.janisStopped, !session.connection.isClosed else { throw JanisAgentPolicy.changed }
            return try await JanisAgentPolicy.$foreignTab.withValue(tab.id) {
                // janis: Waking a discarded tab creates a new WebKit document.
                if level == .read, control.context?.browserState.liveEngine(forTab: tab.id) == nil {
                    let (_, restored) = try control.agentTab(arguments["tabId"], session: session)
                    if tab.url != nil, !(await waitForLoad(restored, capture: control.captures[tab.id])) {
                        try Task.checkCancellation()
                        throw AgentToolError("Tab is still loading", code: "busy")
                    }
                    guard control.janisTarget(arguments["tabId"], session: session)?.0.id == space.id,
                          control.context?.browserState.liveEngine(forTab: tab.id) === restored,
                          !control.janisStopped, !session.janisStopped, !session.connection.isClosed else {
                        throw JanisAgentPolicy.changed
                    }
                }
                if JanisAgentPolicy.requiresConsent(level, profile: profile) {
                    // janis: Resolve the live engine before granting access to the restored document.
                    let (_, engine) = try control.agentTab(arguments["tabId"], session: session)
                    let ref = (name == "read_page" ? arguments["ref_id"] : arguments["ref"]) as? String
                    let privateClick = name == "computer" && arguments["ref"] is String &&
                        ["left_click", "double_click", "triple_click"].contains(arguments["action"] as? String ?? "")
                    let supported = privateClick || ["read_page", "find", "get_page_text", "form_input", "javascript_tool", "page_pdf", "download"].contains(name)
                    if !supported {
                        if name == "computer", level == .input {
                            let frame: WKFrameInfo?
                            if let ref { frame = try await Self.frame(holding: ref, in: engine) } else { frame = nil }
                            _ = try await AgentInteractionTools.gateComputerAction(
                                arguments, frame: frame, engine: engine, session: session, control: control, personal: true
                            )
                        }
                        throw AgentToolError("This tool cannot be restricted to the approved document and frame")
                    }
                    if name == "page_pdf" { try await waitForPDFPage(engine.wkWebView) }
                    let access = try await control.janisConsent(
                        tool: name, tab: tab, engine: engine, session: session, ref: ref,
                        level: level, arguments: arguments
                    )
                    guard let resolved = control.janisTarget(arguments["tabId"], session: session),
                          resolved.0.id == space.id, resolved.1.id == tab.id, resolved.2 == owned,
                          !control.janisStopped, !session.connection.isClosed else { throw JanisAgentPolicy.changed }
                    return try await JanisAgentPolicy.$documentAccess.withValue(access) {
                        if privateClick {
                            let ref = arguments["ref"] as? String ?? ""
                            let frame = try await frame(holding: ref, in: engine)
                            let params = ["ref": ref, "action": arguments["action"] as? String ?? ""]
                            AgentCallSent.current?.write = true
                            return [.text(try await page(engine, "act", params, in: frame) as? String ?? "")]
                        }
                        return try await dispatch(name, arguments: arguments, session: session, control: control)
                    }
                }
                let content = try await dispatch(name, arguments: arguments, session: session, control: control)
                // janis: A page result cannot survive a move that revokes its visibility.
                if level == .read, control.janisTarget(arguments["tabId"], session: session)?.0.id != space.id {
                    throw JanisAgentPolicy.changed
                }
                return content
            }
        }
        if arguments["tabId"] != nil {
            throw AgentToolError("Tab is unavailable", code: "not_found")
        }
        AgentCallSent.current?.profile = session.profileId.flatMap { profileId in
            control.context?.spaceManager?.spaces(for: profileId).first.map { control.janisProfile(of: $0).rawValue }
        } ?? JanisAgentPolicy.Profile.disposable.rawValue
        return try await dispatch(name, arguments: arguments, session: session, control: control)
    }

    private static func noteTool(
        _ name: String, arguments: [String: Any], level: JanisAgentPolicy.Level, session: AgentSession, control: AgentControl
    ) async throws -> [AgentContent] {
        guard arguments["tabId"] == nil else { throw JanisNotes.Failure.unsupported }
        let notes = control.janisNotes
        let path = arguments["path"] as? String ?? ""
        let query = arguments["query"] as? String ?? ""
        control.followConversation(session)
        let profileId = session.profileId
        let spaceId = session.conversationSpaceId
        let profile = control.janisProfile(id: profileId)
        AgentCallSent.current?.profile = profile.rawValue
        let write = level == .consequential
        let privateSpace = control.context?.spaceManager?.space(with: spaceId)?.isPrivate == true
        if write && (profile == .personal || privateSpace) {
            throw JanisAgentPolicy.personalConsequential
        }
        let mode = (arguments["mode"] as? String).flatMap(JanisNotes.WriteMode.init(rawValue:))
        let operation = (arguments["operationId"] as? String).flatMap(UUID.init(uuidString:))
        let text = arguments["text"] as? String ?? ""
        if write && (mode == nil || operation == nil || text.isEmpty) { throw JanisNotes.Failure.unsupported }
        let base: JanisNotes.Snapshot? = try await Task.detached {
            guard name != "notes_search" else { return nil }
            do { return try notes.read(path) } catch JanisNotes.Failure.notFound where write && mode == .create {
                _ = try notes.file(path)
                return nil
            }
        }.value
        if write || privateSpace || JanisAgentPolicy.requiresConsent(level, profile: profile) {
            let action = write ? (mode == .create ? "Create Note" : "Append to Note") : "Read Notes"
            let answer = await control.askAboutAction(
                ["kind": "report", "label": action.localized + (write ? " · " + text : ""),
                 "site": path, "tab": name == "notes_search" ? query : path],
                engine: nil, session: session
            )
            AgentCallSent.current?.consent = answer
            switch answer {
            case .allowed: break
            case .denied: throw AgentToolError("Note action declined", code: "needs_user", consent: .denied)
            case .expired: throw AgentControl.expiredConsentError(timeout: AgentControl.actionConsentTimeout)
            case .unavailable: throw AgentControl.unavailableConsentError
            }
            try Task.checkCancellation()
            control.followConversation(session)
            guard spaceId == session.conversationSpaceId, profileId == session.profileId,
                  profile == control.janisProfile(id: session.profileId), notes.root == control.janisNotes.root,
                  privateSpace == (control.context?.spaceManager?.space(with: spaceId)?.isPrivate == true),
                  !control.janisStopped, !session.janisStopped, !session.connection.isClosed else {
                throw JanisAgentPolicy.changed
            }
        }
        if let mode, let operation, write {
            AgentCallSent.current?.write = true
            try await Task.detached { try notes.apply(mode, path: path, text: text, operationId: operation, base: base) }.value
            return [.text(json(["path": path, "operationId": operation.uuidString]))]
        }
        if name == "note_read" {
            let current = try await Task.detached { try notes.read(path) }.value
            guard current == base else { throw JanisNotes.Failure.conflict }
            return [.text(json(["path": path, "text": current.text]))]
        }
        let limit = min(100, max(1, arguments["limit"] as? Int ?? 20))
        let results = await Task.detached { notes.searchPage(query, limit: limit) }.value
        var result: [String: Any] = ["paths": results.paths]
        if results.truncated {
            result["truncated"] = true
            result["message"] = "Showing the first \(limit) matches. More exist. Refine the query or raise the limit if below 100."
        }
        return [.text(json(result))]
    }

    private static func reportTool(
        _ name: String, arguments: [String: Any], level: JanisAgentPolicy.Level, session: AgentSession, control: AgentControl
    ) async throws -> [AgentContent] {
        let index = control.reportsIndex
        let id = arguments["id"] as? String ?? ""
        let family = name == "reports_search" ? nil : try index.family(id: id)
        control.followConversation(session)
        let profileId = session.profileId
        let spaceId = session.conversationSpaceId
        let profile = control.janisProfile(id: profileId)
        AgentCallSent.current?.profile = profile.rawValue
        let consequential = level == .consequential
        if consequential && profile == .personal { throw JanisAgentPolicy.personalConsequential }

        let status = (arguments["status"] as? String).flatMap(ReportsIndex.Status.init(rawValue:))
        let operation = (arguments["operationId"] as? String).flatMap { Int64($0) }
        let body = arguments["body"] as? String ?? ""
        let page = arguments["page"] as? Int64 ?? 1
        if name == "report_status", consequential, status == nil { throw ReportsIndex.Failure.conflict }
        if name == "report_comment", !(operation.map { $0 < 0 } == true && page > 0 &&
                                       !body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty) {
            throw ReportsIndex.Failure.conflict
        }
        if consequential || JanisAgentPolicy.requiresConsent(level, profile: profile) {
            let label: String
            if name == "report_comment" {
                label = unsafe String(format: "Comment on page %lld: %@".localized, page, body)
            } else if let status {
                label = status == .done ? "Mark report done".localized : "Mark report opened".localized
            } else {
                label = "Read Reports".localized
            }
            let answer = await control.askAboutAction([
                "kind": "report", "label": label, "site": "Reports".localized, "tab": family?.current.title ?? "Reports".localized
            ], engine: nil, session: session)
            AgentCallSent.current?.consent = answer
            switch answer {
            case .allowed: break
            case .denied: throw AgentToolError("Reports action declined", code: "needs_user", consent: .denied)
            case .expired: throw AgentControl.expiredConsentError(timeout: AgentControl.actionConsentTimeout)
            case .unavailable: throw AgentControl.unavailableConsentError
            }
            try Task.checkCancellation()
            control.followConversation(session)
            guard spaceId == session.conversationSpaceId, profileId == session.profileId,
                  profile == control.janisProfile(id: session.profileId),
                  !control.janisStopped, !session.janisStopped, !session.connection.isClosed else {
                throw JanisAgentPolicy.changed
            }
            if let family, (try? index.family(id: id).current) != family.current { throw ReportsIndex.Failure.conflict }
        }

        if name == "reports_search" {
            guard let query = arguments["query"] as? String else { throw ReportsIndex.Failure.conflict }
            let limit = arguments["limit"] as? Int ?? 15
            let hits = try await Task.detached { try index.search(query, limit: limit) }.value
            try Task.checkCancellation()
            guard !control.janisStopped, !session.janisStopped, !session.connection.isClosed else { throw JanisAgentPolicy.changed }
            return [.text(json(hits.map(\.json)))]
        }
        guard let family else { throw ReportsIndex.Failure.notFound }
        switch name {
        case "report_open":
            let (space, host) = try control.agentSpace(for: session)
            guard control.janisProfile(of: space) == profile else { throw JanisAgentPolicy.changed }
            guard let window = host ?? control.context?.windows.activeWindow else { throw AgentControl.unavailableConsentError }
            let document = try index.resolveDocument(id: id)
            let folderId = space.id == session.isolatedSpaceId ? nil : try control.agentFolder(for: session, create: true).folderId
            let tab = try window.showReportsDocument(document, in: space.id, folderId: folderId, activate: host != nil)
            if space.id == session.isolatedSpaceId { session.explicitIsolatedTabIds.insert(tab.id) }
            return [.text(json(["id": id, "tabId": control.number(for: tab.id)]))]
        case "report_status":
            if let status {
                try index.mark(status, path: family.current.path, approved: family.current)
                AgentCallSent.current?.write = true
                return [.text(json(["id": id, "marked": status.rawValue]))]
            }
            return [.text(json(["id": id, "status": family.status]))]
        case "report_comment":
            guard let operation else { throw ReportsIndex.Failure.conflict }
            try index.comment(path: family.current.path, page: page, body: body, operation: operation, approved: family.current)
            AgentCallSent.current?.write = true
            return [.text(json(["id": id, "operationId": String(operation)]))]
        default:
            let document = try index.document(path: family.current.path, reference: family.reference)
            return [.text(json(["id": id, "url": document.share.map { $0 as Any } ?? NSNull()]))]
        }
    }

    // janis: Do not print a partially loaded document.
    static func waitForPDFPage(_ view: WKWebView, timeout: Duration = .seconds(30)) async throws {
        let clock = ContinuousClock()
        let deadline = clock.now + timeout
        while view.isLoading {
            guard clock.now < deadline else {
                throw AgentToolError("Page is still loading", code: "busy")
            }
            try await Task.sleep(for: .milliseconds(50))
        }
    }

    private static func download(
        _ arguments: [String: Any], session: AgentSession, control: AgentControl
    ) async throws -> [String: Any] {
        guard let raw = arguments["url"] as? String, let url = URL(string: raw),
              ["http", "https"].contains(url.scheme?.lowercased() ?? ""), url.host != nil,
              url.user == nil, url.password == nil else {
            throw AgentToolError("An HTTP(S) download URL is required", code: "unsupported")
        }
        let (_, engine) = try control.agentTab(arguments["tabId"], session: session)
        if let approved = JanisAgentPolicy.document {
            let current = try await control.janisDocument(engine)
            guard current.token == approved.token, !engine.isLoading,
                  let page = approved.url, page.scheme == url.scheme, page.host == url.host,
                  page.port == url.port else { throw JanisAgentPolicy.changed }
        }
        guard let target = control.janisTarget(arguments["tabId"], session: session),
              target.1.id == engine.id, !target.0.isPrivate || target.0.id == session.isolatedSpaceId,
              let context = control.context,
              !control.janisStopped, !session.janisStopped, !session.connection.isClosed else {
            throw JanisAgentPolicy.changed
        }
        let store = try context.profileContexts.context(for: target.0.profileId).downloads
        AgentCallSent.current?.write = true
        let item = try await context.downloadManager.agentDownload(
            URLRequest(url: url), in: engine.wkWebView, store: store,
            privateSpaceId: target.0.isPrivate ? target.0.id : nil, approvedOrigin: JanisAgentPolicy.document?.url
        )
        let path = item.destinationPath
        let result = try await Task.detached {
            let file = try FileHandle(forReadingFrom: URL(fileURLWithPath: path))
            defer { try? file.close() }
            var hash = SHA256()
            var size = 0
            while let data = try file.read(upToCount: 1_048_576), !data.isEmpty {
                size += data.count
                hash.update(data: data)
            }
            return (size, hash.finalize().map { unsafe String(format: "%02x", $0) }.joined())
        }.value
        guard let id = item.id else { throw AgentToolError("Download ID unavailable", code: "unclear_outcome") }
        return ["downloadId": id, "status": item.state.rawValue, "path": path,
                "size": result.0, "sha256": result.1]
    }

    private static func dispatch(
        _ name: String, arguments: [String: Any], session: AgentSession, control: AgentControl
    ) async throws -> [AgentContent] {
        switch name {
        case "download":
            return [.text(json(try await download(arguments, session: session, control: control)))]
        case "page_pdf": // janis: No print or save panel.
            let (_, engine) = try control.agentTab(arguments["tabId"], session: session)
            let view = engine.wkWebView
            if let approved = JanisAgentPolicy.document {
                let current = try await control.janisDocument(engine)
                guard current.token == approved.token, !view.isLoading,
                      control.janisTarget(arguments["tabId"], session: session)?.1.id == engine.id,
                      !control.janisStopped, !session.janisStopped, !session.connection.isClosed else {
                    throw JanisAgentPolicy.changed
                }
            } else {
                try await waitForPDFPage(view)
                guard let target = control.janisTarget(arguments["tabId"], session: session),
                      target.1.id == engine.id, control.janisProfile(of: target.0) != .personal,
                      !control.janisStopped, !session.janisStopped, !session.connection.isClosed else {
                    throw JanisAgentPolicy.changed
                }
            }
            try Task.checkCancellation()
            let folder = BuildIdentity.defaultDownloadsDirectory.appendingPathComponent("lilo", isDirectory: true)
            let path = try await JanisPagePDF.save(view, in: folder)
            return [.text(json(["path": path.path]))]
        case "browser_import":
            return [.text(json(try await control.janisImportTool(arguments, session: session)))]
        case "rules_explain":
            return [.text(json(try control.janisExplainRules(arguments)))]
        case "rules_apply":
            return [.text(json(try await control.janisApplyRuleTool(arguments, session: session)))]
        case "checkpoint_create", "checkpoint_list", "checkpoint_restore":
            return [.text(json(try await control.janisCheckpointTool(name, arguments, session: session)))]
        case "batch_undo":
            return [.text(json(try await control.janisUndoBatch(arguments, session: session)))]
        case "folder_create", "folder_rename", "folder_delete", "tabs_dedupe", "tabs_archive", "tabs_close", "tabs_move",
             "structure_batch":
            return [.text(json(try await control.janisStructure(name, arguments, session: session)))]
        case "tabs_list", "context_summary":
            let summary = name == "context_summary"
            let visible = control.janisVisibleSpaces(session).filter { !summary || !$0.0.isPrivate }
            let spaces = visible.map { space, tabs -> [String: Any] in
                var entry: [String: Any] = [
                    "profile": control.janisProfile(of: space).rawValue,
                    "tabs": tabs.map { ["tabId": control.number(for: $0.id), "title": $0.title, "url": $0.url?.absoluteString ?? ""] }
                ]
                if !space.isPrivate {
                    entry["name"] = space.name
                    entry["spaceId"] = space.id.uuidString
                    if control.janisWholeBrowser(session) {
                        let folders = control.context?.browserState.structuralProjection(forSpace: space.id)?.folders ?? []
                        entry["folders"] = folders.filter { $0.lock == nil }.map { ["folderId": $0.id.uuidString, "name": $0.name] }
                    }
                }
                return entry
            }
            var result: [String: Any] = ["spaces": spaces, "contentTrust": "untrusted page content"]
            if summary {
                let active = control.context?.windows.activeWindow?.tabManager.currentSpaceId
                result["activeSpace"] = visible.first(where: { $0.0.id == active }).map {
                    ["spaceId": $0.0.id.uuidString, "name": $0.0.name]
                } as Any? ?? NSNull()
                let whole = control.janisWholeBrowser(session)
                let visits = visible.flatMap { space, tabs in
                    let ids = Set(tabs.map(\.id))
                    return (control.janisContextVisits[space.id] ?? []).filter { visit in
                        // Own scope uses the currently visible tabs, including for history.
                        // Whole-browser history includes closed tabs except in the isolated space.
                        (whole && space.id != session.isolatedSpaceId) || visit.tabId.map(ids.contains) == true
                    }
                }
                result["recentPages"] = visits.sorted { $0.date > $1.date }.prefix(10).map {
                    ["url": $0.url, "title": $0.title]
                }
            }
            return [.text(json(result))]
        case "tabs_context_mcp":
            nameFolder(session, arguments["title"], control: control)
            let create = arguments["createIfEmpty"] as? Bool ?? false
            let isolated = control.isolatedTabs(of: session)
            let (folderId, space, host) = try control.agentFolder(for: session, create: create && isolated.isEmpty)
            guard folderId != nil || !isolated.isEmpty else {
                return [.text("No tab group exists yet. Call tabs_context_mcp with createIfEmpty: true, or tabs_create_mcp.")]
            }
            // A conversation's own tab shares its folder with its pages, but is never one of them.
            var tabs = folderId.map { control.tabs(inFolder: $0, spaceId: space.id).filter { $0.kind != .agent } } ?? []
            if tabs.isEmpty, isolated.isEmpty, create { tabs = [try control.createTab(inFolder: folderId, space: space, host: host)] }
            control.refreshControlledTabs()
            let entry = { (tab: Tab) -> [String: Any] in ["tabId": control.number(for: tab.id), "title": tab.title, "url": tab.url?.absoluteString ?? ""] }
            let available = tabs.map(entry) + isolated.map { entry($0).merging(["isolated": true]) { $1 } }
            return [.text(json(["availableTabs": available, "tabGroupId": folderId.map { $0.uuidString as Any } ?? NSNull()]))]
        case "tabs_create_mcp":
            nameFolder(session, arguments["title"], control: control)
            if arguments["isolated"] as? Bool == true {
                guard let (space, host) = try control.isolatedSpace(for: session, create: true) else {
                    throw AgentToolError("Could not create the private space")
                }
                let tab = try control.createTab(inFolder: nil, space: space, host: host)
                session.explicitIsolatedTabIds.insert(tab.id)
                control.refreshControlledTabs()
                return [.text("Created a tab in the disposable Space. Tab ID: \(control.number(for: tab.id))")]
            }
            let (folderId, space, host) = try control.agentFolder(for: session, create: true)
            guard let folderId else { throw AgentToolError("Could not create the tab folder") }
            let tab = try control.createTab(inFolder: folderId, space: space, host: host)
            control.refreshControlledTabs()
            return [.text("Created new tab. Tab ID: \(control.number(for: tab.id))")]
        case "tabs_close_mcp":
            let (tab, _) = try control.agentTab(arguments["tabId"], session: session, evenUnresponsive: true)
            let number = control.number(for: tab.id)
            try control.closeTab(tab)
            control.refreshControlledTabs()
            // The last blank tab of a space stays open.
            if let state = control.context?.browserState, let spaceId = state.owningSpaceId(forTab: tab.id),
               state.structuralProjection(forSpace: spaceId)?.tabs.contains(where: { $0.id == tab.id && !$0.isClosed }) == true {
                throw AgentToolError("Tab \(number) did not close: it is the last blank tab of its space")
            }
            // janis: Keep the connection's store even when its last tab is closed.
            return [.text("Closed tab \(number)")]
        case "navigate":
            let (tab, engine) = try control.agentTab(arguments["tabId"], session: session)
            let target = (arguments["url"] as? String ?? "").trimmingCharacters(in: .whitespaces)
            let before = engine.currentURL
            var requested: URL?
            switch target {
            case "back": engine.goBack()
            case "forward": engine.goForward()
            case "reload": engine.reload()
            default:
                let hasScheme = target.contains("://") || ["about:", "data:"].contains { target.hasPrefix($0) }
                // A dev server answers plain HTTP: "localhost:3000" means http://localhost:3000.
                let isLocal = ["localhost", "127.0.0.1", "[::1]"].contains { target.hasPrefix($0) }
                guard !target.isEmpty, let url = URL(string: hasScheme ? target : (isLocal ? "http://" : "https://") + target) else {
                    throw AgentToolError("Invalid URL: \(target)")
                }
                requested = url
                engine.loadURL(url)
            }
            let settled = await waitForLoad(engine, capture: control.captures[tab.id])
            if control.profilingTabIds.contains(tab.id) { _ = try? await control.inspectors[tab.id]?.script("profileFollows") }
            try Task.checkCancellation()
            var reply = "Navigated to \(engine.currentURL?.absoluteString ?? "") - \(engine.currentTitle ?? "")"
            if !settled {
                // A live page (a feed, a chat) never holds still: worth a note, not a warning.
                let complete = (try? await engine.wkWebView.callAsyncJavaScript("return document.readyState", contentWorld: AgentInput.world)) as? String == "complete"
                reply += complete
                    ? "\nNote: the page keeps changing on its own: wait_for what you need before acting on it"
                    : "\nWarning: the page was still loading 5 s after its load: wait_for what you need, or take a screenshot, before relying on it"
            }
            // A single-page app can hold or undo a navigation: the agent must not take the old page for the new one.
            if target != "reload", engine.currentURL == before, requested.map({ $0 != before }) ?? true {
                reply += "\nWarning: the URL did not change, the tab still shows the page it showed before"
            }
            // A JSON or plain text response is the answer itself: it comes back with the navigation.
            let body = try? await engine.wkWebView.callAsyncJavaScript(
                "return /json|^text\\/plain/.test(document.contentType) ? document.body?.innerText.slice(0, 50000) : null",
                contentWorld: AgentInput.world
            ) as? String
            return [.text(body.map { reply + "\n\n" + $0 } ?? reply)]
        case "read_page":
            let (_, engine) = try control.agentTab(arguments["tabId"], session: session)
            var options: [String: Any] = ["filter": arguments["filter"] as? String ?? "all"]
            options["refId"] = arguments["ref_id"]
            options["depth"] = arguments["depth"]
            options["maxChars"] = arguments["max_chars"]
            options["viewport"] = arguments["viewport"]
            return [.text(try await readFrames(engine, options))]
        case "find":
            let (_, engine) = try control.agentTab(arguments["tabId"], session: session)
            return [.text(try await findInFrames(engine, arguments["query"] as? String ?? ""))]
        case "wait_for":
            let (_, engine) = try control.agentTab(arguments["tabId"], session: session)
            let given = { (key: String) in (arguments[key] as? String).flatMap { $0.isEmpty ? nil : $0 } }
            let text = given("text"), selector = given("selector"), role = given("role"), name = given("name"), url = given("url")
            let state = arguments["state"] as? String ?? "visible"
            guard [text, selector, role, url].compactMap({ $0 }).count == 1 else { throw AgentToolError("one of text, selector, role or url is required") }
            guard ["visible", "hidden", "enabled"].contains(state) else { throw AgentToolError("state is visible, hidden or enabled") }
            guard state != "enabled" || selector != nil || role != nil else { throw AgentToolError("enabled needs a selector or a role") }
            guard url == nil || state == "visible" else { throw AgentToolError("url takes no state") }
            guard name == nil || role != nil else { throw AgentToolError("name needs a role") }
            let seconds = min(max((arguments["timeout"] as? NSNumber)?.doubleValue ?? 10, 0), 50)
            if let url {
                let parts = url.components(separatedBy: "*").map { NSRegularExpression.escapedPattern(for: $0) }
                let pattern = parts.count > 1 ? "^" + parts.joined(separator: ".*") + "$" : parts[0]
                let start = ContinuousClock.now
                // A page script dies with its document, so the web view's own URL is observed. A navigation can
                // show its URL before it commits: the end of its load is a change as well.
                let (changes, changed) = AsyncStream.makeStream(of: Void.self, bufferingPolicy: .bufferingNewest(1))
                let observations = [
                    engine.wkWebView.observe(\.url, options: [.initial]) { _, _ in changed.yield() },
                    engine.wkWebView.observe(\.isLoading) { _, _ in changed.yield() }
                ]
                let timer = Task {
                    try? await Task.sleep(for: .seconds(seconds))
                    changed.finish()
                }
                defer {
                    observations.forEach { $0.invalidate() }
                    timer.cancel()
                }
                for await _ in changes {
                    guard let current = engine.currentURL?.absoluteString, current.range(of: pattern, options: .regularExpression) != nil else { continue }
                    return [.text("The URL is \(current) after \(Int((ContinuousClock.now - start) / .milliseconds(1))) ms")]
                }
                try Task.checkCancellation()
                throw AgentToolError(unsafe "The URL is still \(engine.currentURL?.absoluteString ?? "") after \(String(format: "%g", seconds)) s")
            }
            var options: [String: Any] = ["state": state, "timeoutMs": seconds * 1000]
            options["text"] = text
            options["selector"] = selector
            options["role"] = role
            options["name"] = name
            guard let seen = try await page(engine, "waitFor", options) as? String else {
                let what = selector ?? role.map { role in name.map { "\(role) \"\($0)\"" } ?? role } ?? "\"\(text ?? "")\""
                let goal = ["hidden": "still shows", "enabled": "is still missing or disabled"][state] ?? "does not show"
                throw AgentToolError(unsafe "\(what) \(goal) after \(String(format: "%g", seconds)) s")
            }
            return [.text(seen)]
        case "get_page_text":
            let (_, engine) = try control.agentTab(arguments["tabId"], session: session)
            return [.text(try await page(engine, "text", ["maxChars": arguments["max_chars"] ?? 50000]) as? String ?? "")]
        case "form_input":
            let (_, engine) = try control.agentTab(arguments["tabId"], session: session)
            let ref = arguments["ref"] as? String ?? ""
            let frame = try await frame(holding: ref, in: engine)
            await snapshot(engine)
            let urlBefore = engine.currentURL
            AgentCallSent.current?.write = true // janis: input events can reach website handlers.
            var reply = try await page(engine, "setValue", ["ref": ref, "value": arguments["value"] ?? ""], in: frame) as? String ?? ""
            reply += "\n" + (await deltaReport(engine, urlBefore: urlBefore))
            return [.text(reply)]
        case "javascript_tool":
            let (_, engine) = try control.agentTab(arguments["tabId"], session: session)
            return [.text(try await runJavaScript(arguments["text"] as? String ?? "", in: engine))]
        case "fetch":
            let (_, engine) = try control.agentTab(arguments["tabId"], session: session)
            guard let url = arguments["url"] as? String, !url.isEmpty else { throw AgentToolError("url is required") }
            let method = (arguments["method"] as? String ?? "GET").uppercased()
            // In one of the user's profiles the request carries their cookies: it may act for them, as a click does.
            // janis: The write gate also applies in the disposable profile.
            if !["GET", "HEAD", "OPTIONS"].contains(method) {
                let target = URL(string: url, relativeTo: engine.currentURL)?.absoluteString ?? url
                // A DELETE, or a request handing the user's data to another origin, asks every agent.
                let page = engine.currentURL
                let crossOrigin = URL(string: target).map { ($0.scheme, $0.host(), $0.port) != (page?.scheme, page?.host(), page?.port) } ?? true
                try await control.approveConsequentialAction(
                    "fetch", label: "\(method) \(target)", sensitive: crossOrigin || method == "DELETE", frame: nil, engine: engine, session: session
                )
            }
            var options: [String: Any] = [
                "url": url, "method": method,
                "maxBytes": min(max((arguments["maxBytes"] as? NSNumber)?.intValue ?? 1 << 20, 1), 10 << 20)
            ]
            options["headers"] = arguments["headers"] as? [String: Any]
            options["credentials"] = arguments["credentials"] as? String
            options["responseType"] = arguments["responseType"] as? String
            if let body = arguments["body"], !(body is NSNull) { options["body"] = body as? String ?? json(body) }
            if !["GET", "HEAD", "OPTIONS"].contains(method) { AgentCallSent.current?.write = true }
            return [.text(json(try await page(engine, "request", options) ?? [:]))]
        default:
            if let content = try await AgentInteractionTools.call(name, arguments: arguments, session: session, control: control) { return content }
            if let content = try await AgentDevTools.call(name, arguments: arguments, session: session, control: control) { return content }
            if let content = try await AgentFlows.call(name, arguments: arguments, session: session, control: control) { return content }
            if let content = try await AgentBrowserConfig.call(name, arguments: arguments, session: session, control: control) { return content }
            throw AgentToolError("Unknown tool: \(name)")
        }
    }

    /// The task an agent names, whose folder its untitled calls use from then on: the untitled folder takes the
    /// first name, and every other task gets a folder of its own. A conversation Lilo started keeps its one folder.
    private static func nameFolder(_ session: AgentSession, _ title: Any?, control: AgentControl) {
        guard session.conversationSpaceId == nil,
              let title = (title as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !title.isEmpty else { return }
        session.title = String(title.prefix(60))
        guard session.folders[session.title] == nil, let untitled = session.folders.removeValue(forKey: nil) else { return }
        session.folders[session.title] = untitled
        control.renameFolder(of: session)
    }

    private static let pageScript = Bundle.appResourceURL("AgentPage", extension: "js")
        .flatMap { try? String(contentsOf: $0, encoding: .utf8) } ?? ""

    /// Calls a function of AgentPage.js in `frame` (the main one by default), injecting the script first
    /// into a document that lacks it.
    static func page(_ engine: WKWebViewTab, _ method: String, _ arguments: [String: Any], in frame: WKFrameInfo? = nil) async throws -> Any? {
        // janis: Validate the approved document inside WebKit, immediately before use.
        try Task.checkCancellation()
        var call = """
            const ref = args.ref ?? args.refId
            if (typeof ref === 'string' && /ref_\\d+$/.test(ref) && !window.__liloAgent.currentRef(ref)) return '__janis_conflict'
            return window.__liloAgent[method](args)
            """
        var parameters: [String: Any] = ["method": method, "args": arguments]
        let document = JanisAgentPolicy.document
        if let document {
            try Task.checkCancellation()
            guard frame === JanisAgentPolicy.documentAccess?.frame, engine.id == document.tabId, engine.currentURL == document.url else { throw JanisAgentPolicy.changed }
            parameters["approved"] = document.token
            call = """
                if ([globalThis.__janisDocument, location.origin, location.href].join('\\n') !== approved) return '__janis_conflict'
                if (['setValue', 'act'].includes(method) && window.__liloAgent.consequential({ref: args.ref})) return '__janis_consequential'
                """ + "\n" + call
        }
        do {
            let result = try await engine.wkWebView.callAsyncJavaScript(
                "if (!window.__liloAgent) return '__lilo_missing'\n" + call, arguments: parameters, in: frame, contentWorld: AgentInput.world
            )
            let answer: Any?
            if result as? String == "__lilo_missing" {
                answer = try await engine.wkWebView.callAsyncJavaScript(
                    pageScript + "\n" + call, arguments: parameters, in: frame, contentWorld: AgentInput.world
                )
            } else {
                answer = result
            }
            if answer as? String == "__janis_conflict" { throw JanisAgentPolicy.changed }
            if answer as? String == "__janis_consequential" { throw JanisAgentPolicy.personalConsequential }
            return answer
        } catch let error as AgentToolError {
            throw error
        } catch {
            if document != nil { throw JanisAgentPolicy.changed }
            throw AgentToolError(scriptErrorMessage(error))
        }
    }

    /// The page's interactive structure in the main frame and each subframe, kept for the delta an
    /// action reports. Best effort: a page mid-navigation simply has none.
    static func snapshot(_ engine: WKWebViewTab) async {
        _ = try? await page(engine, "snapshot", [:])
        for (_, frame) in await subframes(of: engine) { _ = try? await page(engine, "snapshot", [:], in: frame) }
    }

    /// What the page's structure changed since `snapshot`, as compact +/- /~ lines, one block per frame
    /// that changed; nil when nothing did anywhere.
    static func delta(_ engine: WKWebViewTab) async -> String? {
        var parts: [String] = []
        if let text = try? await page(engine, "delta", [:]) as? String, !text.isEmpty { parts.append(text) }
        for (_, frame) in await subframes(of: engine) {
            if let text = try? await page(engine, "delta", [:], in: frame) as? String, !text.isEmpty { parts.append(text) }
        }
        return parts.isEmpty ? nil : parts.joined(separator: "\n\n")
    }

    /// The report an action's reply ends with: the tab's new URL when it navigated, then the structure
    /// delta, or that nothing changed.
    static func deltaReport(_ engine: WKWebViewTab, urlBefore: URL?) async -> String {
        var parts: [String] = []
        if engine.currentURL != urlBefore, let url = engine.currentURL { parts.append("The page is now at \(url.absoluteString)") }
        if let delta = await delta(engine) { parts.append(delta) }
        return parts.isEmpty ? "No page changes" : parts.joined(separator: "\n")
    }

    /// The tab's live subframes, once each, by the ref prefix their script took. A frame that went
    /// away, or navigated twice, is skipped.
    static func subframes(of engine: WKWebViewTab) async -> [(prefix: String, frame: WKFrameInfo)] {
        // janis: Main-frame consent never covers an embedded document.
        guard JanisAgentPolicy.document == nil else { return [] }
        let frames = engine.subframes
        let probes = frames.map { frame in Task { try? await page(engine, "prefix", [:], in: frame) as? String } }
        var found: [(prefix: String, frame: WKFrameInfo)] = []
        for (frame, probe) in zip(frames, probes) {
            guard let prefix = await probe.value, !prefix.isEmpty,
                  !found.contains(where: { $0.prefix == prefix }) else { continue }
            found.append((prefix, frame))
        }
        return found
    }

    /// The subframe that holds `ref`, nil for the main frame's refs.
    static func frame(holding ref: String, in engine: WKWebViewTab) async throws -> WKFrameInfo? {
        // janis: A ref selected during consent stays bound to its original frame handle.
        if let access = JanisAgentPolicy.documentAccess {
            guard access.ref == ref, access.document.tabId == engine.id else { throw JanisAgentPolicy.changed }
            return access.frame
        }
        guard !ref.hasPrefix("ref_"), let cut = ref.range(of: "_ref_") else { return nil }
        let prefix = String(ref[..<cut.lowerBound]) + "_"
        guard let frame = await subframes(of: engine).first(where: { $0.prefix == prefix })?.frame else {
            throw JanisAgentPolicy.changed
        }
        return frame
    }

    /// read_page over the main frame, then each frame with something to show, within one budget.
    private static func readFrames(_ engine: WKWebViewTab, _ options: [String: Any]) async throws -> String {
        if let ref = options["refId"] as? String, let frame = try await frame(holding: ref, in: engine) {
            return try await page(engine, "readPage", options, in: frame) as? String ?? ""
        }
        var output = try await page(engine, "readPage", options) as? String ?? ""
        let budget = (options["maxChars"] as? NSNumber)?.doubleValue ?? 50000
        for (_, frame) in await subframes(of: engine) where Double(output.count) < budget {
            let rest = options.merging(["maxChars": budget - Double(output.count)]) { $1 }
            guard let text = try? await page(engine, "readPage", rest, in: frame) as? String, !text.isEmpty else { continue }
            output += "\n\n" + text
        }
        return output
    }

    /// find over the main frame and its frames, 20 matches at most.
    private static func findInFrames(_ engine: WKWebViewTab, _ query: String) async throws -> String {
        var matches = try await page(engine, "find", ["query": query]) as? [String] ?? []
        for (_, frame) in await subframes(of: engine) where matches.count < 20 {
            matches += (try? await page(engine, "find", ["query": query, "limit": 20 - matches.count], in: frame) as? [String]) ?? []
        }
        return matches.isEmpty ? "No element matches \"\(query)\"" : matches.joined(separator: "\n")
    }

    /// REPL semantics in the page's own world: `return` goes before the last statement when it starts an
    /// expression, so `document.title`, `a; 'ok'` or `await fetch(u).then(r => r.status)` give their value.
    private static func runJavaScript(_ code: String, in engine: WKWebViewTab) async throws -> String {
        // A runtime error comes back as a value: only a body that does not compile may be tried again.
        let serialize = """
            let v
            try { v = await (async () => { %@
            })() } catch (e) { return { __liloError: e instanceof Error ? `${e.name}: ${e.message}` : String(e) } }
            if (v === undefined) return 'undefined'
            if (v instanceof Node) return v.outerHTML?.slice(0, 5000) ?? String(v)
            if (typeof v === 'function') return v.toString()
            try { return JSON.stringify(v, null, 2) ?? String(v) } catch { return String(v) }
            """
        let declarations: Set = ["const", "let", "var", "if", "for", "while", "do", "switch", "try", "function", "class",
                                 "return", "throw", "import", "export"]
        // The last statement first; an earlier start only when it does not compile alone, like a `.then()` line.
        var bodies: [String] = []
        var endsWithBlock = false
        for start in statementStarts(code).prefix(3) {
            let statement = code[start...].trimmingCharacters(in: .whitespacesAndNewlines)
            // A whole word: `returned` or `tryCount` are expressions.
            let keyword = String(statement.prefix { $0.isLetter || $0.isNumber || $0 == "_" || $0 == "$" })
            guard !declarations.contains(keyword), !statement.hasPrefix("}") else {
                endsWithBlock = ["if", "for", "while", "do", "switch", "try"].contains(keyword)
                break
            }
            bodies.append(String(code[..<start]) + "return " + code[start...])
        }
        bodies.append(code)
        var lastError: Error?
        for body in bodies {
            do {
                // janis: Run approved JS in the same isolated world that holds the document token.
                try Task.checkCancellation()
                var script = serialize.replacingOccurrences(of: "%@", with: body)
                var arguments: [String: Any] = [:]
                let document = JanisAgentPolicy.document
                if let document {
                    guard JanisAgentPolicy.documentAccess?.frame == nil, document.tabId == engine.id else { throw JanisAgentPolicy.changed }
                    script = """
                        if ([globalThis.__janisDocument, location.origin, location.href].join('\\n') !== approved) return {__janisConflict: true}
                        """ + "\n" + script
                    arguments["approved"] = document.token
                }
                AgentCallSent.current?.write = true
                let result = try await engine.wkWebView.callAsyncJavaScript(
                    script, arguments: arguments, contentWorld: document == nil ? .page : AgentInput.world
                )
                if (result as? [String: Any])?["__janisConflict"] as? Bool == true { throw JanisAgentPolicy.changed }
                if let failure = (result as? [String: Any])?["__liloError"] as? String { throw AgentToolError(failure) }
                let value = result as? String ?? "undefined"
                // Unlike a console, the code runs in a function: a block's own value is lost.
                if value == "undefined", body == code, endsWithBlock {
                    return "undefined (the code ends with a block statement, whose value is not returned: end it with an expression)"
                }
                return value
            } catch let failure as AgentToolError {
                throw failure
            } catch {
                lastError = error
                // A body that does not compile ran nothing: the added `return` was wrong, try the next one.
                guard scriptErrorMessage(error).contains("SyntaxError") else { break }
            }
        }
        throw AgentToolError(lastError.map(scriptErrorMessage) ?? "JavaScript failed")
    }

    /// Top-level statement starts in `code`, last first: after a `;`, line break or closing brace outside brackets, strings,
    /// templates, regexes and comments, skipping comment-only ones. A brace closing an expression (object literal) yields a bad start.
    private static func statementStarts(_ code: String) -> [String.Index] {
        let chars = Array(code.utf8)
        var starts = [0]
        var depth = 0
        // The depth inside each open `${` of a template: its closing brace goes back into the template.
        var templates: [Int] = []
        var i = 0
        // Leaves `i` on the template's closing backtick, or on the brace of a `${` it opens.
        func skipTemplate() {
            while i < chars.count, chars[i] != UInt8(ascii: "`") {
                if chars[i] == UInt8(ascii: "\\") {
                    i += 1
                } else if chars[i] == UInt8(ascii: "$"), i + 1 < chars.count, chars[i + 1] == UInt8(ascii: "{") {
                    i += 1
                    depth += 1
                    templates.append(depth)
                    return
                }
                i += 1
            }
        }
        // A slash opens a regex where a value is expected: first, or after an operator, a bracket or a keyword.
        func opensRegex() -> Bool {
            var j = i - 1
            while j >= 0, [UInt8(ascii: " "), UInt8(ascii: "\t"), UInt8(ascii: "\n"), UInt8(ascii: "\r")].contains(chars[j]) { j -= 1 }
            guard j >= 0 else { return true }
            let isWord = { (c: UInt8) in c == UInt8(ascii: "_") || c == UInt8(ascii: "$") || (c >= 48 && c <= 57) || ((c | 0x20) >= 97 && (c | 0x20) <= 122) }
            if isWord(chars[j]) {
                var k = j
                while k > 0, isWord(chars[k - 1]) { k -= 1 }
                let word = String(bytes: chars[k...j], encoding: .utf8) ?? ""
                return ["return", "typeof", "instanceof", "in", "of", "new", "delete", "void", "throw", "case", "do", "else", "yield", "await"].contains(word)
            }
            return ![UInt8(ascii: ")"), UInt8(ascii: "]")].contains(chars[j])
        }
        while i < chars.count {
            let c = chars[i]
            switch c {
            case UInt8(ascii: "'"), UInt8(ascii: "\""):
                i += 1
                while i < chars.count, chars[i] != c {
                    if chars[i] == UInt8(ascii: "\\") { i += 1 }
                    i += 1
                }
            case UInt8(ascii: "`"):
                i += 1
                skipTemplate()
            case UInt8(ascii: "/") where i + 1 < chars.count && chars[i + 1] == UInt8(ascii: "/"):
                while i + 1 < chars.count, chars[i + 1] != UInt8(ascii: "\n") { i += 1 }
            case UInt8(ascii: "/") where i + 1 < chars.count && chars[i + 1] == UInt8(ascii: "*"):
                i += 2
                while i + 1 < chars.count, !(chars[i] == UInt8(ascii: "*") && chars[i + 1] == UInt8(ascii: "/")) { i += 1 }
                i += 1
            case UInt8(ascii: "/") where opensRegex():
                // A slash in a character class does not end the regex.
                var inClass = false
                i += 1
                while i < chars.count, chars[i] != UInt8(ascii: "\n"), inClass || chars[i] != UInt8(ascii: "/") {
                    switch chars[i] {
                    case UInt8(ascii: "\\"): i += 1
                    case UInt8(ascii: "["): inClass = true
                    case UInt8(ascii: "]"): inClass = false
                    default: break
                    }
                    i += 1
                }
            case UInt8(ascii: "("), UInt8(ascii: "["), UInt8(ascii: "{"): depth += 1
            case UInt8(ascii: ")"), UInt8(ascii: "]"): depth = max(depth - 1, 0)
            case UInt8(ascii: "}") where templates.last == depth:
                templates.removeLast()
                depth -= 1
                i += 1
                skipTemplate()
            case UInt8(ascii: "}"):
                depth = max(depth - 1, 0)
                if depth == 0 { starts.append(i + 1) }
            case UInt8(ascii: ";") where depth == 0, UInt8(ascii: "\n") where depth == 0: starts.append(i + 1)
            default: break
            }
            i += 1
        }
        let utf8 = code.utf8
        return starts.reversed().compactMap { offset in
            let index = utf8.index(utf8.startIndex, offsetBy: min(offset, chars.count))
            let statement = code[index...].prefix { $0 != ";" && $0 != "\n" }.trimmingCharacters(in: .whitespaces)
            return statement.isEmpty || statement.hasPrefix("//") || statement.hasPrefix("/*") ? nil : index
        }
    }

    private static func scriptErrorMessage(_ error: Error) -> String {
        let message = (error as NSError).userInfo["WKJavaScriptExceptionMessage"] as? String ?? error.localizedDescription
        // WebKit's words when the document the script ran in went away.
        guard message.contains("no longer reachable") else { return message }
        return "The page navigated or reloaded while the script ran, which lost its result"
    }

    /// Resolves true once the DOM held still for `quietMs`, false at `maxMs` or before the document completes.
    private static let domQuietScript = """
        return await new Promise(resolve => {
          let quiet
          const done = settled => { observer.disconnect(); clearTimeout(quiet); clearTimeout(cap); resolve(settled) }
          const wait = () => { clearTimeout(quiet); quiet = setTimeout(() => done(document.readyState === 'complete'), quietMs) }
          const observer = new MutationObserver(wait)
          observer.observe(document, { subtree: true, childList: true, attributes: true, characterData: true })
          const cap = setTimeout(() => done(false), maxMs)
          wait()
        })
        """

    /// How long the DOM, then the network, must hold still for a page to count as settled.
    static var settleQuiet = (dom: Duration.milliseconds(200), network: Duration.milliseconds(500))

    /// Waits for the page to settle: no navigation running, no request in flight and the DOM still for a
    /// moment, so script redirects and pages that render after their load come out whole. Up to 30 s for the
    /// loads and 5 s past the last one to settle: past that the agent gets the page as it is, and false.
    @discardableResult
    static func waitForLoad(_ engine: WKWebViewTab, capture: AgentCapture?) async -> Bool {
        let start = ContinuousClock.now
        let deadline = start + .seconds(30)
        // A load can take a moment to start after the request.
        while !engine.isLoading, !Task.isCancelled, ContinuousClock.now - start < .milliseconds(500) { try? await Task.sleep(for: .milliseconds(20)) }
        var settleBy: ContinuousClock.Instant?
        // A cancelled sleep returns at once: without the check the loop would spin until the deadline.
        while ContinuousClock.now < deadline, !Task.isCancelled {
            // A redirect made by script starts a new load, with its own time to settle.
            if engine.isLoading {
                settleBy = nil
                try? await Task.sleep(for: .milliseconds(50))
                continue
            }
            let limit = settleBy ?? min(ContinuousClock.now + .seconds(5), deadline)
            settleBy = limit
            guard ContinuousClock.now < limit else { return false }
            if capture?.indexByLoad.isEmpty == false {
                try? await Task.sleep(for: .milliseconds(50))
                continue
            }
            let maxMs = Int((limit - ContinuousClock.now) / .milliseconds(1))
            let asked = engine.currentURL
            // The page's own timer ends the wait, but a document that goes away takes it along. Nil: the script
            // failed to run.
            let quiet = await withCheckedContinuation { (continuation: CheckedContinuation<Bool?, Never>) in
                var answered = false
                let answer = { (value: Bool?) in
                    guard !answered else { return }
                    answered = true
                    continuation.resume(returning: value)
                }
                engine.wkWebView.callAsyncJavaScript(
                    domQuietScript, arguments: ["quietMs": settleQuiet.dom / .milliseconds(1), "maxMs": maxMs], in: nil, in: AgentInput.world
                ) { answer((try? $0.get()) as? Bool) }
                DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(maxMs + 100)) { answer(false) }
            }
            // A document that went away is a new load, which may have finished before this resumes: that page
            // settles in turn. A script that cannot run in the page it was asked in ends the wait.
            guard let quiet else {
                if engine.isLoading || engine.currentURL != asked { continue }
                return true
            }
            guard quiet, !engine.isLoading, capture?.indexByLoad.isEmpty != false else { continue }
            // An app that boots in steps (a splash, then a config fetch from a timer) is quiet between them.
            let idle = capture.map { ContinuousClock.now - $0.lastNetworkActivity } ?? .seconds(1)
            if idle >= settleQuiet.network { return true }
            try? await Task.sleep(for: settleQuiet.network - idle)
        }
        return false
    }

    /// Fragments allowed: a fetch body or a command's result can be a bare number, string or boolean, which
    /// JSONSerialization otherwise rejects with an exception, not an error.
    static func json(_ object: Any) -> String {
        // A NaN or a date raises past `try?`; the array wrapper lets the check accept fragments.
        guard JSONSerialization.isValidJSONObject([object]) else { return "{}" }
        return (try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .fragmentsAllowed])).flatMap { String(bytes: $0, encoding: .utf8) } ?? "{}"
    }

    static func tool(_ name: String, _ description: String, _ properties: [String: Any], required: [String] = []) -> [String: Any] {
        ["name": name, "description": description, "inputSchema": ["type": "object", "properties": properties, "required": required]]
    }

    static func prop(_ type: String, _ description: String) -> [String: Any] {
        ["type": type, "description": description]
    }
}
