import CmuxAgentDeliveryCore
import CmuxAgentJournal
import CmuxControlSocket
import CmuxFoundation
import Foundation

/// A live hook session published with its current local terminal address.
struct AgentMessagePeer: Sendable {
    let recipient: AgentMessageRecipient
    let kind: String
    let sessionID: UUID
    // Claude indexes hook records by their original, case-sensitive text.
    let hookSessionID: String
    let cwd: String
    let lifecycle: AgentHibernationLifecycleState
    /// Claude has no pane-scoped PID registry. Its process is set only
    /// after the session index and controlling terminal agree.
    var process: AgentPIDProcessIdentity?

    func claudeProcess(in index: LiveAgentSessionOwnerIndex) -> AgentPIDProcessIdentity? {
        guard let owner = index.owner(
            kind: "claude",
            sessionID: hookSessionID,
            revalidateProcessEvidence: false,
            requireUniqueOwner: true
        ), owner.surfaceID == recipient.surfaceId else { return nil }
        return owner.processIdentity
    }

    var payload: [String: Any] {
        let state: String = switch lifecycle {
        case .needsInput: "needs_input"
        case .backgroundWorkPending: "background_work_pending"
        default: lifecycle.rawValue
        }
        let receiving = AgentMessageCenter.isEnabled()
            && !AgentMessageCenter.isReceivingDisabled(scope: .surface, id: recipient.surfaceId)
            && !AgentMessageCenter.isReceivingDisabled(scope: .workspace, id: recipient.workspaceId)
        return [
            "surface_id": recipient.surfaceId.uuidString,
            "surface_ref": recipient.surfaceRef,
            "workspace_id": recipient.workspaceId.uuidString,
            "workspace_ref": recipient.workspaceRef,
            "workspace_title": recipient.workspaceTitle,
            "kind": kind,
            "session_id": sessionID.uuidString.lowercased(),
            "cwd": cwd,
            "state": state,
            "receiving": receiving,
        ]
    }
}

extension TerminalController {
    nonisolated func agentMessagePeers(params: [String: Any]) async -> V2CallResult {
        guard Self.agentMessageHasLocalPeerAccess(params: params) else {
            return Self.agentMessagePeerAccessDenied()
        }
        do {
            let peers = try await agentMessageLivePeers()
            return .ok(["peers": peers.map(\.payload)])
        } catch {
            return Self.agentMessageMainHopFailure(error)
        }
    }

    nonisolated static func agentMessagePeerAccessDenied() -> V2CallResult {
        .err(
            code: "access_denied",
            message: String(
                localized: "socket.agentMessage.error.localPeerRequired",
                defaultValue: "Agent peer discovery and session targeting require a local connection from the same user."
            ),
            data: nil
        )
    }

    nonisolated static func agentMessagePeerInvalidTarget() -> V2CallResult {
        .err(
            code: "invalid_params",
            message: String(
                localized: "socket.agentMessage.error.invalidSessionTarget",
                defaultValue: "Session targeting requires a session UUID and an exact surface UUID."
            ),
            data: nil
        )
    }

    nonisolated static func agentMessagePeerSessionChanged() -> V2CallResult {
        .err(
            code: "peer_session_changed",
            message: String(
                localized: "socket.agentMessage.error.peerSessionChanged",
                defaultValue: "The agent session is no longer uniquely bound to that surface."
            ),
            data: nil
        )
    }

    @MainActor
    func agentMessagePeerRecipient(confirming peer: AgentMessagePeer) -> AgentMessageRecipient? {
        let matches = agentMessagePeerCandidates().filter { $0.sessionID == peer.sessionID }
        guard matches.count == 1, let current = matches.first,
              current.recipient.surfaceId == peer.recipient.surfaceId,
              current.recipient.workspaceId == peer.recipient.workspaceId,
              current.kind == peer.kind,
              peer.kind == "claude" || current.process == peer.process else { return nil }
        return current.recipient
    }

    nonisolated func agentMessageLivePeers(
        sessionID: UUID? = nil,
        senderSurfaceID: UUID? = nil
    ) async throws -> [AgentMessagePeer] {
        let candidates = try await v2MainAsync {
            self.agentMessagePeerCandidates().filter {
                sessionID == nil || $0.sessionID == sessionID || $0.recipient.surfaceId == senderSurfaceID
            }
        }
        guard !candidates.isEmpty else { return [] }
        // Claude records one PID key per workspace. Use its exact session
        // owner instead so separate Claude splits in that workspace can be
        // verified independently.
        let claudeIndex = candidates.contains { $0.kind == "claude" }
            ? await SharedLiveAgentIndex.shared.indexRefreshingNow() : nil
        let observations = candidates.compactMap { candidate
            -> (AgentMessagePeer, AgentPIDProcessIdentity, AgentDeliveryProcessEvidence)? in
            let identity: AgentPIDProcessIdentity
            if candidate.kind == "claude" {
                guard let claudeIndex,
                      let process = candidate.claudeProcess(in: claudeIndex.liveSessionOwners) else { return nil }
                identity = process
            } else {
                guard let process = candidate.process else { return nil }
                identity = process
            }
            let evidence = agentDeliveryProcessEvidence(pid: identity.pid, resolution: .controllingTTY)
            guard evidence.ttyDevice != nil,
                  let process = evidence.scopeCacheKey,
                  process.startSeconds == identity.startSeconds,
                  process.startMicroseconds == identity.startMicroseconds else { return nil }
            return (candidate, identity, evidence)
        }
        // Snapshot the pane and hook state again after the PID and scope
        // probes on the socket worker. Ownership can change during the probes.
        let verified: [AgentMessagePeer] = try await v2MainAsync {
            guard let app = AppDelegate.shared else { return [] }
            let current = Dictionary(grouping: self.agentMessagePeerCandidates(), by: { $0.sessionID })
            return observations.compactMap { candidate, identity, evidence in
                guard let peers = current[candidate.sessionID], peers.count == 1,
                      let peer = peers.first,
                      peer.recipient.surfaceId == candidate.recipient.surfaceId,
                      peer.kind == candidate.kind,
                      peer.process == candidate.process,
                      let target = app.liveAgentDeliveryTarget(for: evidence, resolution: .controllingTTY),
                      target.surfaceId == peer.recipient.surfaceId,
                      target.workspaceId == peer.recipient.workspaceId else { return nil }
                var verified = peer
                verified.process = identity
                return verified
            }.sorted { $0.sessionID.uuidString < $1.sessionID.uuidString }
        }
        // A pane lookup may have waited for the main actor. Recheck that its
        // process did not exit or change generation while capture was pending.
        return verified.filter { peer in
            guard let process = peer.process else { return false }
            return AgentPIDProcessIdentity(pid: process.pid) == process
        }
    }

    @MainActor
    func agentMessagePeerCandidates() -> [AgentMessagePeer] {
        guard let app = AppDelegate.shared else { return [] }
        return app.agentDeliveryTabManagers().flatMap { manager in
            manager.tabs.flatMap { workspace -> [AgentMessagePeer] in
                guard !workspace.isRemoteWorkspace, !workspace.isRemoteTmuxMirror else { return [] }
                return workspace.panels.keys.compactMap { surfaceID in
                    guard workspace.terminalPanel(for: surfaceID) != nil,
                          !workspace.isRemoteTerminalSurface(surfaceID),
                          let binding = workspace.surfaceResumeBinding(panelId: surfaceID),
                          binding.isAgentHookBinding,
                          binding.launchFlavor == .local,
                          let kind = binding.kind, kind == "claude" || kind == "codex",
                          kind != "codex" || binding.resumeEvidenceProvenance == "tui",
                          let rawSessionID = binding.checkpointId,
                          let sessionID = UUID(uuidString: rawSessionID),
                          let cwd = binding.cwd, cwd.hasPrefix("/") else { return nil }
                    let statusKey = kind == "claude" ? "claude_code" : "codex"
                    guard let lifecycle = workspace.agentLifecycleStatesByPanelId[surfaceID]?[statusKey] else {
                        return nil
                    }
                    let process: AgentPIDProcessIdentity?
                    if kind == "codex" {
                        let pidKey = "\(statusKey).\(rawSessionID)"
                        guard workspace.agentPIDPanelIdsByKey[pidKey] == surfaceID,
                              let pid = workspace.agentPIDs[pidKey], pid > 0,
                              let recorded = workspace.agentPIDProcessIdentitiesByKey[pidKey],
                              recorded.pid == pid else { return nil }
                        process = recorded
                    } else {
                        process = nil
                    }
                    return AgentMessagePeer(
                        recipient: self.agentMessageRecipient(workspace: workspace, surfaceId: surfaceID),
                        kind: kind,
                        sessionID: sessionID,
                        hookSessionID: rawSessionID,
                        cwd: cwd,
                        lifecycle: lifecycle,
                        process: process
                    )
                }
            }
        }
    }
}
