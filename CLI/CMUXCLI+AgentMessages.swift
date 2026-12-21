import Foundation

/// `cmux agent message`, `cmux agent inbox`, and the agent hooks that deliver
/// messages through the agent's own input path instead of its terminal.
extension CMUXCLI {
    static var agentMessageHelp: String {
        String(localized: "cli.help.agentMessage", defaultValue: """
        Usage: cmux agent message <target> [--from <name>] [--thread <id>] [--json] [--] <text|->
               cmux agent message --session <uuid> [--wake] [--from <name>] [--json] [--] <text|->
               cmux agent message --reply-to <message-id> [--wake] [--from <name>] [--json] [--] <text|->

        Send a message to the agent running in another workspace or surface. cmux
        delivers it through that agent's hooks, never by typing into its terminal,
        so it cannot land in a half-typed prompt. An idle Claude Code session wakes
        up to read it; a busy one reads it at its next step.

        <target> is a workspace or surface id or ref (workspace:2, surface:5), or a
        workspace title (exact, then a unique prefix). Use - to read the text from
        stdin. --from defaults to the sending workspace's title.

        --session selects one local agent from cmux agent list. Add --wake
        to request an extra turn from an idle Codex via codex queue. This can
        use model credits. A queued wake does not confirm delivery.

        Examples:
          cmux agent message cmux-remote-status "The relay fix is on main, rebase when free."
          cmux agent message --reply-to 3f2a... "Done, PR is #123."
        """)
    }

    static var agentInboxHelp: String {
        String(localized: "cli.help.agentInbox", defaultValue: """
        Usage: cmux agent inbox [--id <uuid>] [--surface <target>] [--state queued|delivered|read|failed] [--limit <n>] [--mark-read] [--json]

        List agent messages, newest first. Without --surface, lists messages for
        every surface. --mark-read marks the listed messages read.
        """)
    }

    /// Handles `cmux agent list|message|inbox|messages`. Returns false for other `agent`
    /// subcommands, which stay aliases of `cmux vm agent`.
    func runAgentMessageCommandIfMatched(
        commandArgs: [String],
        client: SocketClient,
        jsonOutput: Bool
    ) throws -> Bool {
        guard let first = commandArgs.first?.lowercased() else { return false }
        let rest = Array(commandArgs.dropFirst())
        switch first {
        case "list":
            if Self.agentMessageRequestsHelp(rest) {
                print(Self.agentListHelp)
            } else {
                try runAgentList(rest, client: client, jsonOutput: jsonOutput)
            }
            return true
        case "message", "msg":
            if Self.agentMessageRequestsHelp(rest) {
                print(Self.agentMessageHelp)
                return true
            }
            try runAgentMessageSend(rest, client: client, jsonOutput: jsonOutput)
            return true
        case "inbox":
            if Self.agentMessageRequestsHelp(rest) {
                print(Self.agentInboxHelp)
                return true
            }
            try runAgentInbox(rest, client: client, jsonOutput: jsonOutput)
            return true
        case "messages":
            if Self.agentMessageRequestsHelp(rest) {
                print(Self.agentMessagesHelp)
                return true
            }
            try runAgentMessagesSetting(rest, client: client, jsonOutput: jsonOutput)
            return true
        default:
            return false
        }
    }

    /// `-h`/`--help` before any `--`; words after it are message text.
    static func agentMessageRequestsHelp(_ args: [String]) -> Bool {
        for arg in args {
            if arg == "--" { return false }
            if arg == "-h" || arg == "--help" { return true }
        }
        return false
    }

    /// Parsed `cmux agent message` arguments. Options are read only before
    /// `--`, so the text can contain anything after it.
    struct AgentMessageSendArguments: Equatable {
        var from: String?
        var thread: String?
        var replyTo: String?
        var session: UUID?
        var wake: Bool
        var target: String?
        var body: String
    }

    static func parseAgentMessageSendArguments(_ args: [String]) throws -> AgentMessageSendArguments {
        var from: String?
        var thread: String?
        var replyTo: String?
        var session: UUID?
        var wake = false
        var words: [String] = []
        var index = 0
        var pastTerminator = false
        while index < args.count {
            let arg = args[index]
            index += 1
            if pastTerminator {
                words.append(arg)
                continue
            }
            switch arg {
            case "--":
                pastTerminator = true
            case "--json":
                // The global flag; read by the caller.
                continue
            case "--session":
                guard session == nil, index < args.count, let id = UUID(uuidString: args[index]) else {
                    throw CLIError(message: Self.agentMessageHelp)
                }
                session = id
                index += 1
            case "--wake":
                wake = true
            case "--from", "--thread", "--reply-to":
                guard index < args.count else { throw CLIError(message: Self.agentMessageHelp) }
                let value = args[index]
                index += 1
                switch arg {
                case "--from": from = value
                case "--thread": thread = value
                default: replyTo = value
                }
            default:
                words.append(arg)
            }
        }
        guard !(session != nil && replyTo != nil), !wake || session != nil || replyTo != nil else {
            throw CLIError(message: Self.agentMessageHelp)
        }
        // Replies and session-addressed messages have no positional target.
        var target: String?
        if replyTo == nil && session == nil {
            guard !words.isEmpty else { throw CLIError(message: Self.agentMessageHelp) }
            target = words.removeFirst()
        }
        return AgentMessageSendArguments(
            from: from,
            thread: thread,
            replyTo: replyTo,
            session: session,
            wake: wake,
            target: target,
            body: words.joined(separator: " ")
        )
    }

    private func runAgentMessageSend(_ args: [String], client: SocketClient, jsonOutput: Bool) throws {
        let parsed = try Self.parseAgentMessageSendArguments(args)
        let (from, thread) = (parsed.from, parsed.thread)
        var params: [String: Any] = [:]
        if let replyTo = parsed.replyTo {
            params["reply_to"] = replyTo
        } else if let target = parsed.target {
            params["target"] = target
        }
        var body = parsed.body
        if body == "-" {
            body = String(data: FileHandle.standardInput.readDataToEndOfFile(), encoding: .utf8) ?? ""
        }
        guard !body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw CLIError(message: Self.agentMessageHelp)
        }
        params["body"] = body
        if let from { params["from"] = from }
        if let thread { params["thread_id"] = thread }
        let env = ProcessInfo.processInfo.environment
        if let surface = env["CMUX_SURFACE_ID"], !surface.isEmpty { params["sender_surface_id"] = surface }
        if let workspace = env["CMUX_WORKSPACE_ID"], !workspace.isEmpty { params["sender_workspace_id"] = workspace }

        if let session = parsed.session {
            let peer = try agentPeer(session: session, client: client)
            guard !parsed.wake || peer["kind"] as? String == "codex" else {
                throw CLIError(message: Self.agentMessageHelp)
            }
            params["target"] = peer["surface_id"]
            params["expected_session_id"] = peer["session_id"]
        }
        var payload = try client.sendV2(method: "agent.message.send", params: params)
        if parsed.wake {
            var outcome = "skipped"
            // Only a pinned receipt can supply a reply's return address.
            if !client.isRelayBacked, payload["state"] as? String == "queued",
               let rawSession = payload["recipient_session_id"] as? String,
               let session = UUID(uuidString: rawSession),
               let surface = payload["recipient_surface_id"] as? String,
               parsed.session == nil || (parsed.session == session && surface == params["target"] as? String) {
                outcome = requestAgentWake(session: session, surface: surface, client: client)
            }
            payload["wake"] = outcome
            if !jsonOutput {
                print(String.localizedStringWithFormat(
                    String(localized: "cli.agentMessage.wake", defaultValue: "Codex wake request: %@"), outcome
                ))
            }
        }
        if jsonOutput {
            print(jsonString(payload))
            return
        }
        let id = payload["id"] as? String ?? "?"
        let title = payload["recipient_workspace_title"] as? String ?? ""
        let surfaceRef = payload["recipient_surface_ref"] as? String ?? ""
        print(String(
            format: String(
                localized: "cli.agentMessage.queued",
                defaultValue: "Queued message %@ for %@ (%@)."
            ),
            id, title, surfaceRef
        ))
        if payload["recipient_has_agent"] as? Bool == false {
            FileHandle.standardError.write(Data((String(
                localized: "cli.agentMessage.noAgent",
                defaultValue: "No agent activity seen on that surface yet. The message waits until an agent there picks it up."
            ) + "\n").utf8))
        }
    }

    private func runAgentInbox(_ args: [String], client: SocketClient, jsonOutput: Bool) throws {
        let (surface, rem0) = parseOption(args, name: "--surface")
        let (state, rem1) = parseOption(rem0, name: "--state")
        let (limit, rem2) = parseOption(rem1, name: "--limit")
        let (id, rest) = parseOption(rem2, name: "--id")
        let markRead = rest.contains("--mark-read")
        var params: [String: Any] = [:]
        if id != nil || rest.contains("--id") {
            guard let id, let uuid = UUID(uuidString: id), !client.isRelayBacked else {
                throw CLIError(message: Self.agentInboxHelp)
            }
            params["id"] = uuid.uuidString.lowercased()
        }
        if let surface { params["surface"] = surface }
        if let state { params["state"] = state }
        if let limit {
            guard let value = Int(limit) else {
                throw CLIError(message: String.localizedStringWithFormat(
                    String(localized: "cli.agentMessage.invalidLimit", defaultValue: "Invalid --limit value: %@"),
                    limit
                ))
            }
            params["limit"] = value
        }
        let payload = try client.sendV2(method: "agent.message.list", params: params)
        let messages = payload["messages"] as? [[String: Any]] ?? []
        if let id = params["id"] as? String, !messages.allSatisfy({ $0["id"] as? String == id }) {
            // An older server may ignore the selector. Never print or mark unrelated messages.
            throw CLIError(message: Self.agentInboxHelp)
        }
        if markRead {
            let ids = messages.compactMap { $0["id"] as? String }
            if !ids.isEmpty {
                _ = try client.sendV2(method: "agent.message.mark_read", params: ["ids": ids])
            }
        }
        if jsonOutput {
            print(jsonString(payload))
            return
        }
        for message in messages {
            print(Self.agentInboxLine(message))
        }
    }

    /// One line per message: state, short id, sender, first line of the body.
    static func agentInboxLine(_ message: [String: Any]) -> String {
        let state = (message["state"] as? String ?? "?").padding(toLength: 9, withPad: " ", startingAt: 0)
        let id = String((message["id"] as? String ?? "?").prefix(8))
        let sender = message["sender_name"] as? String ?? "?"
        let firstLine = (message["body"] as? String ?? "")
            .split(separator: "\n", omittingEmptySubsequences: true)
            .first
            .map(String.init) ?? ""
        let clipped = firstLine.count > 80 ? String(firstLine.prefix(79)) + "…" : firstLine
        return "\(state) \(id)  \(sender): \(clipped)"
    }

    /// Claude SessionStart/Stop `asyncRewake` hook. Checks for messages to
    /// this surface every ``agentInboxPollInterval``; when one is waiting it
    /// claims it, writes it to stderr and exits 2, which wakes Claude with the
    /// text as a system reminder. The prompt box, and any draft in it, is
    /// never touched.
    ///
    /// Each check uses a new connection that is closed right after, so an
    /// idle session never holds one of the app's socket connection slots.
    /// Every Stop starts a new hook; the newest registers as the surface's
    /// poller and the older ones exit when told they are superseded.
    func runClaudeInboxWait(
        surfaceId: String,
        input: [String: Any],
        client: SocketClient,
        env: [String: String]
    ) -> Never {
        let sessionID = client.isRelayBacked ? nil : input["session_id"] as? String
        let hookEvent = input["hook_event_name"] as? String
        let isStop = hookEvent == "Stop" || hookEvent == "StopFailure"
        let agentPID = env["CMUX_CLAUDE_PID"].flatMap { Int32($0) }
        let pollerKey = UUID().uuidString
        var registered = false
        var consecutiveFailures = 0
        while true {
            AgentInboxPollIteration.withAgentInboxPollIteration {
                if let agentPID, agentPID > 1, kill(agentPID, 0) != 0, errno == ESRCH {
                    exit(0)
                }
                do {
                    defer { client.close() }
                    var params: [String: Any] = [
                        "surface_id": surfaceId,
                        "poller_key": pollerKey,
                        "register": !registered,
                        "mark_delivered_read": !registered && isStop,
                    ]
                    params["session_id"] = sessionID
                    let payload = try client.sendV2(
                        method: "agent.message.poll",
                        params: params,
                        responseTimeout: 5
                    )
                    registered = true
                    consecutiveFailures = 0
                    if payload["status"] as? String == "superseded" {
                        exit(0)
                    }
                    if (payload["queued"] as? Int ?? 0) > 0, payload["held"] as? Bool != true {
                        let deferred = Self.agentInboxDeferredClaim(
                            surfaceId: surfaceId,
                            via: "claude.wake",
                            sessionID: sessionID,
                            pollerKey: pollerKey,
                            client: client
                        )
                        if !deferred.text.isEmpty {
                            FileHandle.standardError.write(Data((deferred.text + "\n").utf8))
                            if let leaseID = deferred.leaseID {
                                _ = Self.agentInboxAcknowledge(
                                    surfaceId: surfaceId,
                                    sessionID: sessionID,
                                    pollerKey: pollerKey,
                                    leaseID: leaseID,
                                    via: "claude.wake",
                                    client: client
                                )
                            }
                            exit(2)
                        }
                    }
                } catch {
                    // The app may be restarting. Keep trying while Claude lives,
                    // for up to about ten minutes; a restarted app hands the
                    // surface to the first poller that checks in.
                    consecutiveFailures += 1
                    if consecutiveFailures >= Self.agentInboxMaximumPollFailures { exit(0) }
                }
            }
            Thread.sleep(forTimeInterval: Self.agentInboxPollInterval)
        }
    }

    static let agentInboxPollInterval: TimeInterval = 2
    static let agentInboxMaximumPollFailures = 300

    private static func agentInboxDeferredClaim(
        surfaceId: String,
        via: String,
        sessionID: String?,
        pollerKey: String,
        client: SocketClient
    ) -> (text: String, leaseID: String?) {
        var params: [String: Any] = [
            "surface_id": surfaceId,
            "via": via,
            "mark_delivered_read": false,
            "defer_delivery": true,
            "poller_key": pollerKey,
        ]
        params["session_id"] = sessionID
        let payload = try? client.sendV2(
            method: "agent.message.claim",
            params: params,
            responseTimeout: 3
        )
        return (
            payload?["text"] as? String ?? "",
            payload?["lease_id"] as? String
        )
    }

    @discardableResult
    private static func agentInboxAcknowledge(
        surfaceId: String,
        sessionID: String?,
        pollerKey: String,
        leaseID: String,
        via: String,
        client: SocketClient
    ) -> Bool {
        var params: [String: Any] = [
            "surface_id": surfaceId,
            "poller_key": pollerKey,
            "lease_id": leaseID,
            "via": via,
        ]
        params["session_id"] = sessionID
        return (try? client.sendV2(
            method: "agent.message.ack",
            params: params,
            responseTimeout: 3
        )) != nil
    }
}
