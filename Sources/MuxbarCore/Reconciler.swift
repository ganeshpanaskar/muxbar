import Foundation

public struct LiveInfo: Equatable, Sendable {
    public var status: SessionStatus
    public var attached: Int
    public var command: String?
    /// Where `status` came from: the agent's hooks (exact) or the screen heuristic.
    public var source: StatusSource = .screen
    /// Agent running in the session right now (nil = none seen).
    public var agent: AgentKind?
    public var agentPID: Int?
    /// Hook detail: why it waits ("permission", "question"), last event, and the reply's start.
    public var reason: String = ""
    public var hookEvent: String = ""
    public var hookTS: Int?
    public var reply: String = ""
    public var transcript: String = ""
    /// RSS of all the session's processes (KB), including ones that left its tree (Linux).
    public var memoryKB: Int = 0
    public var outputAge: Int?

    public init(status: SessionStatus, attached: Int, command: String?) {
        self.status = status
        self.attached = attached
        self.command = command
    }
}

public enum Reconciler {
    /// Merges one host's probe into stored records.
    /// - Probed sessions create/update records (tmux wins for name, path, activity).
    /// - Stored tmux records missing from a *successful* probe become `ended` (kept for P1 resume).
    /// - A recycled `$id` with a different `created` is a different session (different key).
    /// Returns live info keyed by record key.
    @discardableResult
    public static func apply(_ probe: ProbeResult, host: String, to state: inout AppState) -> [String: LiveInfo] {
        var live: [String: LiveInfo] = [:]
        var seen = Set<String>()
        let now = probe.hostNow ?? Int(Date().timeIntervalSince1970)
        for s in probe.sessions {
            let key = sessionKey(host: host, tmuxID: s.id, created: s.created)
            seen.insert(key)
            var rec = state.sessions[key] ?? {
                // First seen in a probe = started outside Muxbar (newSession re-marks its own).
                var r = SessionRecord(key: key, host: host, tmuxID: s.id, created: s.created, name: s.name)
                r.origin = .outside
                return r
            }()
            rec.name = s.name
            if let p = s.path, !p.isEmpty { rec.path = p }
            // session_activity only moves on client input; output (window_activity) counts too.
            rec.lastActivity = max(s.activity, s.windowActivity ?? 0)
            rec.ended = false
            rec.endedByRestart = false

            let outputAge = probe.hostNow.flatMap { now in s.windowActivity.map { now - $0 } }
            let panes = probe.panes.filter { $0.sessionID == s.id }
            let activeAgents = panes.first(where: { $0.active })?.agents ?? []
            let anyAgent = activeAgents.first ?? panes.lazy.flatMap(\.agents).first
            var heuristic: SessionStatus = (s.capture == nil && s.processes == nil)
                ? .unknown
                : StatusClassifier.classify(processes: s.processes, lines: s.capture, outputAge: outputAge,
                                           otherAgents: state.settings.otherAgentNames)
            // The screen heuristic reads Claude's screen only; another agent's screen is unknown to it.
            if heuristic == .notClaude, activeAgents.contains(where: { $0.kind != .claude }) { heuristic = .unknown }
            let interrupted = StatusClassifier.interruptedLatestTurn(s.capture)

            // Each pane with a hook state: fuse it with the screen (only the active pane's is known).
            var candidates: [(SessionStatus, StatusSource, ProbedPane?)] = []
            for p in panes {
                guard let h = p.hook else { continue }
                let proc = p.agents.first { $0.kind == h.agent }
                let started = proc?.ageSeconds.map { now - $0 }
                let paneAge = probe.hostNow.flatMap { now in p.windowActivity.map { now - $0 } }
                let (st, src) = StatusFusion.combine(hook: h, heuristic: p.active ? heuristic : .unknown,
                                                     outputAge: p.active ? outputAge : paneAge,
                                                     agentAlive: proc != nil, agentStartedAt: started, now: now,
                                                     interrupted: p.active && interrupted)
                candidates.append((st, src, p))
            }
            let activeHasLiveHook = candidates.contains { $0.2?.active == true && $0.1 == .hooks }
            if !activeHasLiveHook { candidates.append((heuristic, .screen, nil)) }
            let ranked = StatusFusion.sessionStatus(candidates.map { ($0.0, $0.1) }) ?? (heuristic, .screen)
            let chosen = candidates.first { $0.0 == ranked.0 && $0.1 == ranked.1 }

            var info = LiveInfo(status: ranked.0, attached: s.attached, command: s.command)
            info.source = ranked.1
            info.agent = (chosen?.2?.hook.flatMap { h in chosen?.2?.agents.first { $0.kind == h.agent }?.kind }) ?? anyAgent?.kind
            info.agentPID = (chosen?.2?.agents.first ?? anyAgent)?.pid
            info.memoryKB = s.memoryKB
            info.outputAge = outputAge
            if let h = chosen?.2?.hook, ranked.1 == .hooks {
                info.reason = h.reason
                info.hookEvent = h.event
                info.hookTS = h.ts
                info.reply = h.reply
                info.transcript = h.transcript
            }
            // Remember the agent and its conversation (kept after it exits, for resume).
            if let k = info.agent { rec.agent = k }
            // Only from a hook report the fusion accepted (.hooks): a report older than the agent now
            // in the pane (left by an earlier agent there, or by a pane with the same id before tmux
            // restarted, e.g. after a reboot) names some other conversation.
            if ranked.1 == .hooks, let p = chosen?.2, let h = p.hook, !h.sessionID.isEmpty,
               p.agents.contains(where: { $0.kind == h.agent }) {
                rec.agent = h.agent
                rec.agentSessionID = h.sessionID
                if h.agent == .claude { rec.claudeSessionID = h.sessionID }
            } else if let a = (activeAgents + panes.flatMap(\.agents)).first(where: { $0.conversationID != nil }),
                      let id = a.conversationID {
                // No hooks: the conversation the agent process itself reports.
                rec.agent = a.kind
                rec.agentSessionID = id
                if a.kind == .claude { rec.claudeSessionID = id }
            }
            state.sessions[key] = rec
            live[key] = info
        }
        // The host booted since the last probe: what ended now ended because of that, not because
        // you exited it (boot times wobble by a second or so on macOS).
        let restarted = probe.bootTime.flatMap { b in state.hostBoot[host].map { abs(b - $0) > 60 } } ?? false
        for (key, rec) in state.sessions where rec.host == host && !rec.isPlainTab && !seen.contains(key) {
            if !rec.ended { state.sessions[key]?.endedByRestart = restarted }
            state.sessions[key]?.ended = true
        }
        if let b = probe.bootTime { state.hostBoot[host] = b }
        return live
    }

    /// Records whose sessions ended can be dismissed by the user.
    public static func dismissEnded(host: String?, in state: inout AppState) {
        // Archived sessions are kept: you put them away on purpose.
        state.sessions = state.sessions.filter { !($0.value.ended && !$0.value.archived && (host == nil || $0.value.host == host)) }
    }
}

/// What Resume does with an ended session. It never guesses a conversation: resuming the wrong one
/// is worse than asking.
public enum ResumePlan {
    public enum Decision: Equatable {
        /// Recreate the session running the agent's resume command for this conversation.
        case resume(agent: AgentKind, conversation: String)
        /// No agent was seen in it: recreate it as a plain shell.
        case shell
        /// An agent ran there, but its conversation was never recorded: the session comes back as a
        /// shell in its folder, and you pick the conversation.
        case unknownConversation(agent: AgentKind)
        /// That conversation is already running in another session (named): a second agent on the
        /// same conversation would write over the first one's transcript.
        case alreadyOpen(in: String)
    }

    /// - Parameter openConversations: conversation id → name of the live session that has it open.
    public static func decide(_ rec: SessionRecord, openConversations: [String: String]) -> Decision {
        guard let agent = rec.agent else { return .shell }
        guard let id = rec.resumeID, ClaudeConversations.isValidSessionID(id) else { return .unknownConversation(agent: agent) }
        if let other = openConversations[id] { return .alreadyOpen(in: other) }
        return .resume(agent: agent, conversation: id)
    }

    /// Conversations open in live sessions, from their records (kept current by the probe).
    public static func openConversations(_ state: AppState, host: String) -> [String: String] {
        var out: [String: String] = [:]
        for r in state.sessions.values where r.host == host && !r.ended {
            if let id = r.resumeID { out[id] = r.name }
        }
        return out
    }
}
