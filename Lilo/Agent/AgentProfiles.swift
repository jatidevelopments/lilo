import Foundation

/// Which profile each conversation works in: by default the agents' own ephemeral "Agents" profile, wiped at
/// launch and once the last agent there leaves; one of the user's profiles when the agent asks and the user
/// allows it. Each profile has its own Agents space, so one agent's switch never moves another's tabs.
extension AgentControl {
    static let agentsProfileKey = "agentsProfileId"
    /// "client|identity|profileId" triples: profiles each client may switch to without asking.
    private static let profileGrantsKey = "agentProfileGrants"

    /// The agents' own profile, created the first time: no cookie, sign-in or history of the user's.
    func agentsProfileId() throws -> UUID {
        guard let context, let profileManager = context.profileManager else { throw AgentToolError("Lilo is not ready yet") }
        let stored = context.settingsStore?.get(Self.agentsProfileKey).flatMap(UUID.init(uuidString:))
        if let id = profileManager.profiles.first(where: { $0.id == stored })?.id { return id }
        let created = try profileManager.createProfile(name: "Disposable".localized) // janis: Dedicated legacy agent-profile identity.
        context.settingsStore?.set(Self.agentsProfileKey, value: created.id.uuidString)
        context.engineFactory.agentsProfileId = created.id
        return created.id
    }

    /// Wipes the agents' profile: what one agent's work left there never reaches the next. Only that
    /// profile, by its id, and never while a space of the user's lives in it.
    @discardableResult
    func wipeAgentsProfile() async -> Bool {
        guard let context, let profileManager = context.profileManager, let spaceManager = context.spaceManager,
              let id = context.settingsStore?.get(Self.agentsProfileKey).flatMap(UUID.init(uuidString:)),
              profileManager.profiles.contains(where: { $0.id == id }) else { return false }
        let agentsSpaces = context.settingsStore?.agentsSpaceIds ?? []
        // A private space keeps its data in memory, never in the profile.
        guard spaceManager.spaces(for: id).allSatisfy({ agentsSpaces.contains($0.id) || $0.isPrivate }) else { return false }
        await profileManager.dataStore(for: id).removeAllData(modifiedSince: .distantPast)
        if let history = try? context.profileContexts.context(for: id).history {
            try? await Task.detached { try history.clearAll() }.value
        }
        return true
    }

    /// An agent starting over discards this connection’s disposable data store.
    func resetProfile(for session: AgentSession) async throws -> String {
        if session.profileId != nil {
            throw AgentToolError("Only disposable profiles can be reset")
        }
        // janis: Dropping this connection's in-memory store cannot reset another agent's site data.
        dropIsolatedSpace(of: session)
        session.folders.removeAll()
        refreshControlledTabs()
        return "The disposable session has been reset."
    }

    /// `space`'s profile is going away: the agents working in it go back to their own ephemeral profile, their
    /// folders to its Agents space, and `space` goes.
    func returnAgents(from space: Space) throws {
        let home = try agentSpace(in: agentsProfileId()).space
        for session in sessions where session.profileId == space.profileId {
            session.profileId = nil
            try moveFolders(of: session, from: space, to: home)
        }
        try context?.spaceManager?.deleteSpace(id: space.id)
        refreshControlledTabs()
        publishActivity()
    }

    /// Profiles for `list_profiles`: which one the session works in, which one the user works in now,
    /// and which one is the agents' ephemeral one.
    func profileList(for session: AgentSession) throws -> [[String: Any]] {
        guard let context, let spaces = context.spaceManager, let profileManager = context.profileManager else {
            throw AgentToolError("Lilo is not ready yet")
        }
        let current = try session.profileId ?? agentsProfileId()
        // A private space's browsing is not the agents' business, not even which profile it is based on.
        let user = context.windows.activeWindow?.tabManager.currentSpaceId.flatMap(spaces.space(with:)).flatMap { $0.isPrivate ? nil : $0.profileId }
        let agents = try agentsProfileId()
        return profileManager.profiles.filter {
            context.janisWorkAvailable || $0.id.uuidString != context.settingsStore?.get(JanisAgentPolicy.workKey)
        }.map {
            // janis: Existing profile IDs survive migration and carry their role by identity.
            let role: JanisAgentPolicy.Profile = if $0.id == agents {
                .disposable
            } else if context.settingsStore?.get(JanisAgentPolicy.workKey) == $0.id.uuidString {
                .work
            } else {
                .personal
            }
            return ["id": $0.id.uuidString, "name": $0.name, "current": $0.id == current, "usedByUser": $0.id == user,
                    "ephemeral": $0.id == agents, "role": role.rawValue]
        }
    }

    /// An agent asking for another profile: the user allows each of their profiles once per client, in
    /// the address-bar drawer, as for the first connection. Back to the agents' own one needs no asking.
    /// Only this conversation's folder moves, to the Agents space of that profile.
    func switchProfile(_ query: String, for session: AgentSession) async throws -> String {
        guard let context, let profileManager = context.profileManager else { throw AgentToolError("Lilo is not ready yet") }
        if !context.janisWorkAvailable,
           ["Work", "Work".localized, "Arbeit"].contains(where: { $0.caseInsensitiveCompare(query) == .orderedSame }) {
            throw JanisAgentPolicy.workUnavailable
        }
        guard let profile = profileManager.profiles.first(where: {
            $0.id.uuidString == query || (query == "Agents" && $0.id.uuidString == context.settingsStore?.get(Self.agentsProfileKey)) || $0.name.compare(query, options: [.caseInsensitive, .diacriticInsensitive]) == .orderedSame
        }) else { throw AgentToolError("No profile \"\(query)\"") }
        let agents = try agentsProfileId()
        if profile.id == context.settingsStore?.get(JanisAgentPolicy.workKey).flatMap(UUID.init(uuidString:)),
           !context.janisWorkAvailable { throw JanisAgentPolicy.workUnavailable }
        let current = session.profileId ?? agents
        guard current != profile.id else { return "Already in the profile \(profile.name)" }
        if profile.id != agents, !grantedProfiles.contains(Self.grantKey(session, profile.id)) {
            let consent = await askConsent(session.clientName, profileName: profile.name)
            AgentCallSent.current?.consent = consent // janis: Profile selection is logged with its grant.
            switch consent {
            case .allowed:
                break
            case .denied:
                throw AgentToolError("The user declined the profile \(profile.name)", code: "needs_user", consent: .denied)
            case .expired:
                throw Self.expiredConsentError(timeout: Self.consentTimeout)
            case .unavailable:
                throw Self.unavailableConsentError
            }
            grantProfile(profile.id, to: session)
        }
        // janis: Changing the destination for new tabs never transfers a tab across profiles.
        try Task.checkCancellation()
        guard session.profileId ?? agents == current, !session.connection.isClosed else { throw JanisAgentPolicy.changed }
        session.folders.removeAll()
        session.profileId = profile.id == agents ? nil : profile.id
        refreshControlledTabs()
        publishActivity()
        return "Selected profile \(profile.name) for new tabs."
    }

    private var grantedProfiles: Set<String> {
        Set(context?.settingsStore?.get(Self.profileGrantsKey).flatMap { try? JSONDecoder().decode([String].self, from: Data($0.utf8)) } ?? [])
    }

    private func grantProfile(_ profileId: UUID, to session: AgentSession) {
        saveProfileGrants(grantedProfiles.union([Self.grantKey(session, profileId)]))
    }

    func forgetProfileGrants(of clientName: String) {
        saveProfileGrants(grantedProfiles.filter { !$0.hasPrefix(clientName + "|") })
    }

    private func saveProfileGrants(_ grants: Set<String>) {
        if let data = try? JSONEncoder().encode(grants.sorted()), let stored = String(bytes: data, encoding: .utf8) {
            context?.settingsStore?.set(Self.profileGrantsKey, value: stored)
        }
    }

    private static func grantKey(_ session: AgentSession, _ profileId: UUID) -> String {
        "\(session.clientName)|\(session.identity)|\(profileId.uuidString)"
    }
}
