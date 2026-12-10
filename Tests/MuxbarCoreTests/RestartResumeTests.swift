import Foundation
import Testing
@testable import MuxbarCore

private let convA = "11111111-aaaa-4aaa-8aaa-aaaaaaaaaaaa"
private let convB = "22222222-bbbb-4bbb-8bbb-bbbbbbbbbbbb"

private func sessionFile(pid: Int, _ conv: String) -> String {
    #"{"pid":"# + "\(pid)" + #","sessionId":""# + conv + #"","cwd":"/w","status":"idle"}"#
}

/// One session `$2` with a claude process (pid 4242) and, optionally, its session file and boot time.
private func probe(conv: String?, boot: Int? = 5000, sessions: Bool = true) throws -> ProbeResult {
    var lines = ["@@VER tmux 3.6a", "@@NOW 10000"]
    if let boot { lines.append("@@BOOT \(boot)") }
    if sessions {
        lines += ["@@S~|~$2~|~9000~|~9990~|~1~|~work",
                  "@@P~|~$2~|~1~|~1~|~zsh~|~9999~|~%5~|~200~|~/w",
                  "@@C2~|~%5~|~$2~|~4096~|~2~|~zsh\u{1F}claude\u{1F}",
                  "@@AG~|~%5~|~4242~|~claude~|~03:20~|~4000~|~claude"]
        if let conv { lines.append("@@CV~|~4242~|~" + sessionFile(pid: 4242, conv)) }
        lines += ["@@CAP $2", "❯ "]
    }
    return try HostProbe.parse(probeOutput("rr", lines), nonce: "rr")
}

private let key = sessionKey(host: "h", tmuxID: "$2", created: 9000)

@Test func probeReadsTheConversationClaudeReportsForItsProcess() throws {
    let r = try probe(conv: convA)
    #expect(r.bootTime == 5000)
    #expect(r.panes[0].agents.first?.conversationID == convA)
    // A file left by an earlier process whose pid was reused names some other conversation.
    #expect(AgentProcess.conversation(fromSessionFile: sessionFile(pid: 1, convA), pid: 4242) == nil)
    #expect(AgentProcess.conversation(fromSessionFile: #"{"pid":4242,"sessionId":"x; rm -rf ~"}"#, pid: 4242) == nil)
    #expect(AgentProcess.conversation(fromSessionFile: "garbage", pid: 4242) == nil)
}

@Test func conversationIsRecordedWithoutHooksAndFollowsTheAgent() throws {
    var st = AppState()
    Reconciler.apply(try probe(conv: convA), host: "h", to: &st)
    #expect(st.sessions[key]?.agent == .claude && st.sessions[key]?.resumeID == convA)
    // /clear or /resume inside the session: the process reports the new conversation.
    Reconciler.apply(try probe(conv: convB), host: "h", to: &st)
    #expect(st.sessions[key]?.resumeID == convB && st.sessions[key]?.claudeSessionID == convB)
    // No report this time (older Claude, unreadable file): the last known one stays.
    Reconciler.apply(try probe(conv: nil), host: "h", to: &st)
    #expect(st.sessions[key]?.resumeID == convB)
}

@Test func onlyAHostRestartMarksSessionsToBringBack() throws {
    // You exited the session (same boot): ended, but not brought back by itself.
    var st = AppState()
    Reconciler.apply(try probe(conv: convA, boot: 5000), host: "h", to: &st)
    Reconciler.apply(try probe(conv: nil, boot: 5000, sessions: false), host: "h", to: &st)
    #expect(st.sessions[key]?.ended == true && st.sessions[key]?.endedByRestart == false)

    // The host rebooted: everything that was open ended because of that.
    var rb = AppState()
    Reconciler.apply(try probe(conv: convA, boot: 5000), host: "h", to: &rb)
    Reconciler.apply(try probe(conv: nil, boot: 9000, sessions: false), host: "h", to: &rb)
    #expect(rb.sessions[key]?.ended == true && rb.sessions[key]?.endedByRestart == true)
    #expect(rb.hostBoot["h"] == 9000)
    // A session that had already ended before the reboot isn't brought back.
    var old = AppState()
    Reconciler.apply(try probe(conv: convA, boot: 5000), host: "h", to: &old)
    Reconciler.apply(try probe(conv: nil, boot: 5000, sessions: false), host: "h", to: &old)
    Reconciler.apply(try probe(conv: nil, boot: 9000, sessions: false), host: "h", to: &old)
    #expect(old.sessions[key]?.endedByRestart == false)
    // macOS boot time wobbles by a second: not a restart. Unknown earlier boot: not a restart.
    var wob = AppState()
    Reconciler.apply(try probe(conv: convA, boot: 5000), host: "h", to: &wob)
    Reconciler.apply(try probe(conv: nil, boot: 5001, sessions: false), host: "h", to: &wob)
    #expect(wob.sessions[key]?.endedByRestart == false)
    var first = AppState()
    Reconciler.apply(try probe(conv: convA, boot: nil), host: "h", to: &first)
    Reconciler.apply(try probe(conv: nil, boot: 9000, sessions: false), host: "h", to: &first)
    #expect(first.sessions[key]?.endedByRestart == false)
    // Seen running again: the flag clears.
    Reconciler.apply(try probe(conv: convA, boot: 9000), host: "h", to: &rb)
    #expect(rb.sessions[key]?.ended == false && rb.sessions[key]?.endedByRestart == false)
}

@Test func resumeNeverGuessesAConversation() {
    var rec = SessionRecord(key: "h|$1|1", host: "h", tmuxID: "$1", created: 1, name: "work", ended: true)
    #expect(ResumePlan.decide(rec, openConversations: [:]) == .shell)
    rec.agent = .claude
    #expect(ResumePlan.decide(rec, openConversations: [:]) == .unknownConversation(agent: .claude))
    rec.agentSessionID = convA
    #expect(ResumePlan.decide(rec, openConversations: [:]) == .resume(agent: .claude, conversation: convA))
    #expect(ResumePlan.decide(rec, openConversations: [convA: "v8"]) == .alreadyOpen(in: "v8"))
    rec.agent = .codex; rec.agentSessionID = convB; rec.claudeSessionID = nil
    #expect(ResumePlan.decide(rec, openConversations: [convA: "v8"]) == .resume(agent: .codex, conversation: convB))

    var st = AppState()
    var live = SessionRecord(key: "h|$2|2", host: "h", tmuxID: "$2", created: 2, name: "v8")
    live.agentSessionID = convA
    var gone = live; gone.key = "h|$3|3"; gone.name = "old"; gone.ended = true; gone.agentSessionID = convB
    var other = live; other.key = "x|$2|2"; other.host = "x"
    for r in [live, gone, other] { st.sessions[r.key] = r }
    #expect(ResumePlan.openConversations(st, host: "h") == [convA: "v8"])
}

@Test func settingsAndRecordsFromOlderVersionsLoad() throws {
    #expect(try JSONDecoder().decode(AppSettings.self, from: Data("{}".utf8)).resumeAfterRestart == true)
    let rec = try JSONDecoder().decode(SessionRecord.self, from: Data(#"{"key":"k","host":"h","name":"n"}"#.utf8))
    #expect(rec.endedByRestart == false)
    #expect(try JSONDecoder().decode(AppState.self, from: Data("{}".utf8)).hostBoot.isEmpty)
}

@Test func probeSectionsRunInARealShell() async throws {
    // The conversation lines, against a stand-in Claude config folder.
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("muxbar-unit-cs-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: dir.appendingPathComponent("sessions"), withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    try sessionFile(pid: 4242, convA).write(to: dir.appendingPathComponent("sessions/4242.json"), atomically: true, encoding: .utf8)
    try sessionFile(pid: 77, convB).write(to: dir.appendingPathComponent("sessions/77.json"), atomically: true, encoding: .utf8)
    let pw = "@@n AG~|~%5~|~4242~|~claude~|~1~|~1~|~claude\n@@n AG~|~%6~|~77~|~codex~|~1~|~1~|~codex\n@@n C2~|~%5~|~$2~|~1~|~1~|~x"
    let script = "PW=\(shellQuote(pw)); CLAUDE_CONFIG_DIR=\(shellQuote(dir.path))\n" + HostProbe.conversationSection("@@n")
    let r = await shell("/bin/sh", ["-c", script])
    let lines = r.stdout.split(separator: "\n").map(String.init)
    #expect(lines.count == 1 && lines[0].hasPrefix("@@n CV~|~4242~|~{"), "\(r.stdout) \(r.stderr)")
    #expect(AgentProcess.conversation(fromSessionFile: String(lines[0].dropFirst("@@n CV~|~4242~|~".count)), pid: 4242) == convA)

    // The boot time line on this Mac, against a tmux server that doesn't exist.
    let n = HostProbe.makeNonce()
    let p = await shell("/bin/sh", ["-c", HostProbe.script(mode: .discover, nonce: n, socket: "muxbar-unit-none-\(n)")])
    let boot = try #require(try HostProbe.parse(p.stdout, nonce: n).bootTime)
    let now = Int(Date().timeIntervalSince1970)
    #expect(boot > 1_500_000_000 && boot < now, "\(boot)")
}

@Test func archivedSessionsAreKeptAndNeverBroughtBackByThemselves() throws {
    var st = AppState()
    Reconciler.apply(try probe(conv: convA, boot: 5000), host: "h", to: &st)
    st.sessions[key]?.archived = true
    st.sessions[key]?.ended = true
    var plain = SessionRecord(key: "h|$9|9", host: "h", tmuxID: "$9", created: 9, name: "gone", ended: true)
    plain.agentSessionID = convB
    st.sessions[plain.key] = plain
    // The host restarts: an archived session isn't marked to come back.
    Reconciler.apply(try probe(conv: nil, boot: 9000, sessions: false), host: "h", to: &st)
    #expect(st.sessions[key]?.endedByRestart == false && st.sessions[key]?.archived == true)
    // Clear ended removes ended sessions but keeps archived ones, with their conversation.
    Reconciler.dismissEnded(host: "h", in: &st)
    #expect(st.sessions[plain.key] == nil)
    #expect(st.sessions[key]?.resumeID == convA)
    #expect(ResumePlan.decide(st.sessions[key]!, openConversations: [:]) == .resume(agent: .claude, conversation: convA))
}
