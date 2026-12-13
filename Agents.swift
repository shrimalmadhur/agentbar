import AppKit
import Darwin
import SQLite3
import SwiftUI
import UserNotifications

// The Agents tab: the coding agents running on this Mac, grouped by
// workspace. Everything is read, nothing is written:
//   - Conductor: its SQLite database (workspaces and their agent sessions)
//   - Rex: local session and foreground program metadata from the Rex CLI
//   - herdr: `herdr-core ls` (the Herdr app) and `herdr agent list` (classic herdr)
//   - Antigravity: ~/.gemini/antigravity-cli/conversation_summaries.db and
//     ~/.gemini/antigravity/conversation_summaries.db (sessions, subagents,
//     and transcripts under brain/<id>/.system_generated/logs/transcript.jsonl)
//   - Claude Code in any other terminal: ~/.claude/sessions/<pid>.json, which
//     every interactive Claude Code process keeps up to date
//   - Claude Code background jobs: ~/.claude/jobs/<id>/state.json
//   - subagents: Claude Code's transcripts under ~/.claude/projects,
//     Codex's thread table in ~/.codex/state_5.sqlite, and Antigravity's
//     conversation_summaries.db
//   - running commands: the shell processes each agent process has started
// Each source is read on its own, so one failing leaves the others working.

let home = FileManager.default.homeDirectoryForCurrentUser.path
let conductorDB = home + "/Library/Application Support/com.conductor.app/conductor.db"
let antigravityCLIDir = home + "/.gemini/antigravity-cli"
let antigravityAppDir = home + "/.gemini/antigravity"

enum Kind { case claude, codex, antigravity, other }
enum Source: String, CaseIterable {
    case conductor = "Conductor", rex = "Rex", herdr, antigravity = "Antigravity", terminal = "Terminal", job = "Background job"

    var tint: Color {
        switch self {
        case .conductor: hex(0x5FC9C0)
        case .rex: hex(0x78A9FF)
        case .herdr: hex(0xE07FB8)
        case .antigravity: antigravityPurple
        case .terminal: .secondary
        case .job: hex(0xD9C26A)
        }
    }
}

func brand(_ k: Kind) -> Color {
    switch k {
    case .claude: claudeOrange
    case .codex: codexBlue
    case .antigravity: antigravityPurple
    case .other: .secondary
    }
}

func kindIcon(_ k: Kind) -> String {
    switch k {
    case .codex: "terminal.fill"
    case .antigravity: "sparkles"
    case .claude, .other: "sparkle"
    }
}

// Declaration order is display order.
enum Status: Int, Comparable {
    case needsYou, working, idle
    static func < (a: Status, b: Status) -> Bool { a.rawValue < b.rawValue }
}

struct Agent: Identifiable {
    let id: String
    let kind: Kind
    let source: Source
    var title: String
    var status: Status
    var label: String // shown in the status pill: "needs input", "blocked", "background tasks", …
    var since: Date?
    var detail: String? // what a blocked background job needs from you
    var lastMessage: String?
    var sessionID: String? // Claude Code session, Codex thread, or Antigravity conversation; tasks name it as their parent
    var herdrPane: String?
    var rexSession: String?
    var rexLabel: String?
    var conductorSession: String?
    var antigravitySession: String?
}

struct Workspace: Identifiable {
    var id: String { path }
    let path: String
    var repo: String
    var name: String
    var branch: String?
    var createdAt: Date?
    var source: Source
    var agents: [Agent] = []
    var conductorID: String?
    var tasks: [BackgroundTask] = []

    // A running subagent or command keeps the workspace "working" even when
    // the agent that started it is idle.
    var status: Status {
        (agents.map(\.status) + (tasks.contains { $0.running } ? [.working] : [])).min() ?? .idle
    }
    // Not Conductor's workspace updated_at: Conductor sometimes rewrites it
    // for every workspace at once.
    var lastActivity: Date? { (agents.map(\.since) + tasks.map(\.since)).compactMap { $0 }.max() }
    var isStale: Bool {
        status == .idle && (lastActivity.map { -$0.timeIntervalSinceNow > 14 * 86400 } ?? true)
    }
}

/// A subagent or a shell command started by an agent in this workspace.
struct BackgroundTask: Identifiable {
    let id: String
    let isCommand: Bool
    let agent: Kind
    var title: String
    var running: Bool
    var since: Date? // when a command started; when a subagent last wrote
    var parent: String? // the sessionID of the agent that started it, or a Codex subagent's thread
}

func contains(_ dir: String, _ path: String) -> Bool { path == dir || path.hasPrefix(dir + "/") }

// MARK: Helpers

func run(_ path: String, _ args: [String], stderr: FileHandle = .nullDevice) -> Data? {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: path)
    p.arguments = args
    let out = Pipe()
    p.standardOutput = out
    p.standardError = stderr
    guard (try? p.run()) != nil else { return nil }
    let data = out.fileHandleForReading.readDataToEndOfFile()
    p.waitUntilExit()
    return p.terminationStatus == 0 ? data : nil
}

func readJSON(_ path: String) -> [String: Any]? {
    guard let d = FileManager.default.contents(atPath: path) else { return nil }
    return (try? JSONSerialization.jsonObject(with: d)) as? [String: Any]
}

func query(_ dbPath: String, _ sql: String) throws -> [[String: String]] {
    var db: OpaquePointer?
    // Both databases use WAL mode. A read-only connection can't create the
    // -shm file, which only exists while the owning app has the database open.
    // Without a -wal file nothing is open, so the main file is complete and
    // can be read as immutable.
    let open = FileManager.default.fileExists(atPath: dbPath + "-wal")
    let uri = URL(fileURLWithPath: dbPath).absoluteString + (open ? "?mode=ro" : "?immutable=1")
    defer { sqlite3_close(db) }
    guard sqlite3_open_v2(uri, &db, SQLITE_OPEN_READONLY | SQLITE_OPEN_URI, nil) == SQLITE_OK else {
        throw Failure("can't open \(dbPath)")
    }
    sqlite3_busy_timeout(db, 1000)
    var stmt: OpaquePointer?
    guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
        throw Failure(String(cString: sqlite3_errmsg(db)))
    }
    defer { sqlite3_finalize(stmt) }
    var rows: [[String: String]] = []
    while sqlite3_step(stmt) == SQLITE_ROW {
        var row: [String: String] = [:]
        for i in 0..<sqlite3_column_count(stmt) {
            if let v = sqlite3_column_text(stmt, i) {
                row[String(cString: sqlite3_column_name(stmt, i))] = String(cString: v)
            }
        }
        rows.append(row)
    }
    return rows
}

/// Claude Code writes each subagent's transcript to
/// ~/.claude/projects/<cwd, non-alphanumerics as "-">/<session>/subagents/agent-<id>.jsonl,
/// with its type and task in agent-<id>.meta.json. A transcript written in the
/// last minute counts as running; finished ones stay listed for 10 minutes.
func claudeSubagents(cwd: String, session: String) -> [BackgroundTask] {
    let project = cwd.replacingOccurrences(of: "[^A-Za-z0-9]", with: "-", options: .regularExpression)
    let dir = "\(home)/.claude/projects/\(project)/\(session)/subagents"
    let files = (try? FileManager.default.contentsOfDirectory(atPath: dir)) ?? []
    return files.filter { $0.hasSuffix(".jsonl") }.compactMap { f in
        guard let m = try? FileManager.default.attributesOfItem(atPath: dir + "/" + f)[.modificationDate] as? Date,
              -m.timeIntervalSinceNow < 600
        else { return nil }
        let meta = readJSON(dir + "/" + f.replacingOccurrences(of: ".jsonl", with: ".meta.json"))
        let type = meta?["agentType"] as? String ?? "subagent"
        let task = meta?["description"] as? String ?? ""
        return BackgroundTask(id: "cs:" + f, isCommand: false, agent: .claude,
                              title: task.isEmpty ? type : "\(type): \(task)",
                              running: -m.timeIntervalSinceNow < 60, since: m, parent: session)
    }
}

/// Codex records subagents as threads with thread_source "subagent". One
/// updated in the last minute counts as running; finished ones stay listed
/// for 10 minutes.
func codexSubagents() throws -> [(cwd: String, task: BackgroundTask)] {
    let path = home + "/.codex/state_5.sqlite"
    guard FileManager.default.fileExists(atPath: path) else { return [] }
    let cutoff = Int((Date().timeIntervalSince1970 - 600) * 1000)
    let rows = try query(path, """
        select t.id, t.cwd, t.agent_nickname as nick, t.agent_role as role, t.updated_at_ms as updated,
               coalesce(nullif(t.title, ''), substr(t.first_user_message, 1, 120)) as task,
               e.parent_thread_id as parent
        from threads t left join thread_spawn_edges e on e.child_thread_id = t.id
        where t.thread_source = 'subagent' and t.updated_at_ms > \(cutoff)
        """)
    return rows.compactMap { r in
        guard let id = r["id"], let cwd = r["cwd"], let ms = Double(r["updated"] ?? "") else { return nil }
        let updated = Date(timeIntervalSince1970: ms / 1000)
        let who = [r["nick"], r["role"].map { "(\($0))" }].compactMap { $0 }.joined(separator: " ")
        let title = [who.isEmpty ? "subagent" : who, r["task"]].compactMap { $0 }.joined(separator: ": ")
        // Codex thread ids are the task ids here, so a subagent started by
        // another subagent names that subagent's node as its parent.
        return (cwd, BackgroundTask(id: id, isCommand: false, agent: .codex, title: title,
                                    running: -updated.timeIntervalSinceNow < 60, since: updated, parent: r["parent"]))
    }
}

struct Proc {
    let pid: Int32
    let ppid: Int32
    let started: Date
    let command: String
}

func processes() -> [Proc] {
    guard let data = run("/bin/ps", ["-axo", "pid=,ppid=,etime=,command="]) else { return [] }
    return String(decoding: data, as: UTF8.self).split(separator: "\n").compactMap { line in
        let f = line.split(separator: " ", maxSplits: 3, omittingEmptySubsequences: true)
        guard f.count == 4, let pid = Int32(f[0]), let ppid = Int32(f[1]) else { return nil }
        // etime is [[dd-]hh:]mm:ss
        let dayParts = f[2].split(separator: "-")
        let clock = dayParts.last!.split(separator: ":").compactMap { Double($0) }
        var secs = clock.reduce(0) { $0 * 60 + $1 }
        if dayParts.count == 2, let d = Double(dayParts[0]) { secs += d * 86400 }
        return Proc(pid: pid, ppid: ppid, started: Date(timeIntervalSinceNow: -secs), command: String(f[3]))
    }
}

func cwd(of pid: Int32) -> String? {
    var info = proc_vnodepathinfo()
    let size = Int32(MemoryLayout<proc_vnodepathinfo>.size)
    guard proc_pidinfo(pid, PROC_PIDVNODEPATHINFO, 0, &info, size) == size else { return nil }
    return withUnsafeBytes(of: info.pvi_cdir.vip_path) { String(cString: $0.bindMemory(to: CChar.self).baseAddress!) }
}

/// The command a shell child of an agent is running. Claude Code wraps each
/// command as `zsh -c source <snapshot> … && eval '<command>' …`; Codex runs
/// `zsh -lc <command>`. `ps` prints newlines as \012.
func commandTitle(_ c: String) -> String {
    var s = c
    if let r = s.range(of: "eval '") {
        s = String(s[r.upperBound...])
        if let end = s.range(of: "' < /dev/null") ?? s.range(of: "'", options: .backwards) { s = String(s[..<end.lowerBound]) }
    } else if let r = s.range(of: #" -l?c "#, options: .regularExpression) {
        s = String(s[r.upperBound...])
    }
    s = s.replacingOccurrences(of: #"(\\012\s*)+"#, with: "; ", options: .regularExpression)
        .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
        .replacingOccurrences(of: "do;", with: "do").replacingOccurrences(of: "then;", with: "then")
    return String(s.trimmingCharacters(in: .whitespaces).prefix(200))
}

/// Shells started directly by a Claude Code, Codex, or Antigravity process, by
/// that process's working folder. MCP servers are also children of agents but
/// run node or npm, not a shell, so they're left out.
func runningCommands(procs: [Proc], claudeSessions: [Int32: String], antigravitySessions: [Int32: String],
                     subagentWorktrees: [(path: String, rootCwd: String, id: String)]) -> [(cwd: String, task: BackgroundTask)] {
    let shells = ["/bin/zsh", "/bin/bash", "/bin/sh", "zsh", "bash", "sh"]
    let codexPids = Set(procs.filter { $0.command.range(of: #"(^|/)codex( |$)"#, options: .regularExpression) != nil }.map(\.pid))
    let agyPids = Set(procs.filter { p in
        p.command.range(of: #"(^|/)(agy|antigravity)( |$)"#, options: .regularExpression) != nil
            || (p.command.contains("/Antigravity.app/") && p.command.contains("language_server"))
    }.map(\.pid))
    var out: [(String, BackgroundTask)] = []
    for p in procs {
        let isClaude = claudeSessions[p.ppid] != nil
        let isCodex = codexPids.contains(p.ppid)
        let isAgy = antigravitySessions[p.ppid] != nil || agyPids.contains(p.ppid)
        guard isClaude || isCodex || isAgy,
              shells.contains(where: { p.command.hasPrefix($0 + " ") }),
              let rawDir = cwd(of: p.pid)
        else { continue }
        var dir = rawDir
        var parent = isClaude ? claudeSessions[p.ppid] : antigravitySessions[p.ppid]
        if isAgy, let wt = subagentWorktrees.first(where: { contains($0.path, rawDir) }) {
            dir = wt.rootCwd
            parent = wt.id
        }
        let agentKind: Kind = isClaude ? .claude : isCodex ? .codex : .antigravity
        out.append((dir, BackgroundTask(id: "p:\(p.pid)", isCommand: true, agent: agentKind,
                                        title: commandTitle(p.command), running: true, since: p.started,
                                        parent: parent)))
    }
    return out
}

/// The text of a Claude-style assistant message: {"type": "assistant",
/// "message": {"content": [{"type": "text", "text": …}, …]}}. Conductor stores
/// Codex replies in the same shape. Tool calls and results have no text block.
func assistantText(_ json: [String: Any]) -> String? {
    guard json["type"] as? String == "assistant",
          let blocks = (json["message"] as? [String: Any])?["content"] as? [[String: Any]]
    else { return nil }
    let text = blocks.filter { $0["type"] as? String == "text" }.compactMap { $0["text"] as? String }
        .joined(separator: " ")
        .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
        .trimmingCharacters(in: .whitespaces)
    return text.isEmpty ? nil : String(text.prefix(600))
}

func conductorLastMessage(_ session: String) -> String? {
    let rows = (try? query(conductorDB, """
        select content from session_messages
        where session_id = '\(session.replacingOccurrences(of: "'", with: "''"))' and role = 'assistant'
        order by rowid desc limit 40
        """)) ?? []
    for r in rows {
        if let c = r["content"], let j = (try? JSONSerialization.jsonObject(with: Data(c.utf8))) as? [String: Any],
           let t = assistantText(j) { return t }
    }
    return nil
}

/// The last assistant text in a Claude Code transcript, read from the file's
/// final 512 KB: transcripts grow to hundreds of megabytes.
func transcriptLastMessage(cwd: String, session: String) -> String? {
    let project = cwd.replacingOccurrences(of: "[^A-Za-z0-9]", with: "-", options: .regularExpression)
    guard let h = FileHandle(forReadingAtPath: "\(home)/.claude/projects/\(project)/\(session).jsonl") else { return nil }
    defer { try? h.close() }
    let end = (try? h.seekToEnd()) ?? 0
    try? h.seek(toOffset: end > 512_000 ? end - 512_000 : 0)
    guard let data = try? h.readToEnd() else { return nil }
    for line in String(decoding: data, as: UTF8.self).split(separator: "\n").reversed() {
        if let j = (try? JSONSerialization.jsonObject(with: Data(line.utf8))) as? [String: Any],
           let t = assistantText(j) { return t }
    }
    return nil
}

/// The last assistant text in an Antigravity transcript, read from the file's
/// final 512 KB.
func antigravityLastMessage(conversation id: String, appDirs: [String] = [antigravityCLIDir, antigravityAppDir]) -> String? {
    for dir in appDirs {
        let path = "\(dir)/brain/\(id)/.system_generated/logs/transcript.jsonl"
        guard let h = FileHandle(forReadingAtPath: path) else { continue }
        defer { try? h.close() }
        let end = (try? h.seekToEnd()) ?? 0
        try? h.seek(toOffset: end > 512_000 ? end - 512_000 : 0)
        guard let data = try? h.readToEnd() else { continue }
        for line in String(decoding: data, as: UTF8.self).split(separator: "\n").reversed() {
            guard let j = (try? JSONSerialization.jsonObject(with: Data(line.utf8))) as? [String: Any],
                  j["type"] as? String == "PLANNER_RESPONSE",
                  let raw = j["content"] as? String
            else { continue }
            let text = raw.replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
                .trimmingCharacters(in: .whitespaces)
            if !text.isEmpty { return String(text.prefix(600)) }
        }
    }
    return nil
}

/// The git checkout containing `cwd`. Read from .git directly: one `git`
/// process per agent every refresh would be the slowest thing here.
func checkout(_ cwd: String) -> Workspace? {
    var dir = URL(fileURLWithPath: cwd)
    while dir.path != "/" {
        let dotgit = dir.appendingPathComponent(".git").path
        var isDir: ObjCBool = false
        if FileManager.default.fileExists(atPath: dotgit, isDirectory: &isDir) {
            var gitdir = dotgit
            var repo = dir.lastPathComponent
            var created: Date?
            // A linked worktree's .git is a file: "gitdir: <main>/.git/worktrees/<name>".
            if !isDir.boolValue, let s = try? String(contentsOfFile: dotgit, encoding: .utf8), s.hasPrefix("gitdir: ") {
                gitdir = String(s.dropFirst(8)).trimmingCharacters(in: .whitespacesAndNewlines)
                repo = URL(fileURLWithPath: gitdir).deletingLastPathComponent().deletingLastPathComponent()
                    .deletingLastPathComponent().lastPathComponent
                created = try? FileManager.default.attributesOfItem(atPath: dotgit)[.creationDate] as? Date
            }
            let head = (try? String(contentsOfFile: gitdir + "/HEAD", encoding: .utf8)) ?? ""
            let branch = head.hasPrefix("ref: refs/heads/")
                ? String(head.dropFirst(16)).trimmingCharacters(in: .whitespacesAndNewlines) : nil
            return Workspace(path: dir.path, repo: repo, name: dir.lastPathComponent, branch: branch,
                             createdAt: created, source: .terminal)
        }
        dir = dir.deletingLastPathComponent()
    }
    return nil
}

func kind(_ s: String?, model: String? = nil) -> Kind {
    switch s {
    case "claude", "claude-code": .claude
    case "codex": .codex
    case "antigravity": .antigravity
    case "acp" where model?.hasPrefix("antigravity:") == true: .antigravity
    default: .other
    }
}

// MARK: Sources

func conductorWorkspaces() throws -> [Workspace] {
    let rows = try query(conductorDB, """
        select w.id as wid, coalesce(r.name, p.display_name, pr.name) as repo,
               w.directory_name as dir, w.workspace_path as path,
               w.branch as branch, w.created_at as created,
               s.id as sid, s.status as status, s.agent_type as agent, s.model as model,
               s.title as title, s.updated_at as supdated, s.claude_session_id as csid
        from workspaces w
        -- As of Nov 2026 every project_id is a repos.id and the projects tables
        -- are empty; the projects joins assume project_id becomes a projects.id.
        left join repos r on r.id = w.project_id
        left join projects p on p.id = w.project_id
        left join repos pr on pr.id = (select repository_id from project_repositories
                                       where project_id = p.id order by position limit 1)
        left join sessions s on s.workspace_id = w.id and s.is_hidden = 0
        where w.state = 'ready'
        """)
    var byID: [String: Workspace] = [:]
    var order: [String] = []
    for r in rows {
        guard let wid = r["wid"] else { continue }
        if byID[wid] == nil {
            let path = r["path"] ?? "\(home)/conductor/workspaces/\(r["repo"] ?? "")/\(r["dir"] ?? "")"
            byID[wid] = Workspace(path: path, repo: r["repo"] ?? "", name: r["dir"] ?? "", branch: r["branch"],
                                  createdAt: parseDate(r["created"]), source: .conductor,
                                  conductorID: wid)
            order.append(wid)
        }
        guard let sid = r["sid"] else { continue }
        // Conductor's session statuses. "waiting" means the agent's turn is over
        // but its background tasks are still running; Conductor counts it as a
        // running agent, not as waiting for you.
        let (status, label): (Status, String) = switch r["status"] ?? "idle" {
        case "needs_user_input": (.needsYou, "needs input")
        case "needs_user_permission": (.needsYou, "needs permission")
        case "needs_plan_response": (.needsYou, "plan review")
        case "error": (.needsYou, "error")
        case "working": (.working, "working")
        case "waiting": (.working, "background tasks")
        case "cancelling": (.working, "cancelling")
        case let other: (.idle, other)
        }
        byID[wid]!.agents.append(Agent(
            id: "c:" + sid, kind: kind(r["agent"], model: r["model"]), source: .conductor,
            title: r["title"] ?? "Untitled", status: status, label: label,
            since: parseDate(r["supdated"]), sessionID: r["csid"], conductorSession: sid))
    }
    // A workspace collects one session per chat tab; idle ones only matter
    // when nothing else is going on, and then only the latest.
    return order.map { wid in
        var w = byID[wid]!
        let busy = w.agents.filter { $0.status != .idle }
        let latestIdle = w.agents.filter { $0.status == .idle }.max { ($0.since ?? .distantPast) < ($1.since ?? .distantPast) }
        w.agents = busy.isEmpty ? (latestIdle.map { [$0] } ?? []) : busy
        for i in w.agents.indices {
            let a = w.agents[i]
            w.agents[i].lastMessage = a.conductorSession.flatMap(conductorLastMessage)
                ?? (a.kind == .antigravity ? a.sessionID.flatMap { antigravityLastMessage(conversation: $0) } : nil)
        }
        return w
    }
}

struct LocalAgent {
    var agent: Agent
    let cwd: String
    var pid: Int32?
}

// Query the local Rex server through its CLI. Never start a server while polling.
private let rexSocket = home + "/Library/Application Support/rex/server.sock"
private func rex(_ args: [String]) -> [String: Any]? {
    let bin = home + "/Library/Application Support/com.superlogical.rex/RexServer/Versions/Current/Rex Server.app/Contents/MacOS/rex"
    guard let data = run(bin, ["--autostart=false", "--timeout", "2s", "-S", "unix://" + rexSocket] + args)
    else { return nil }
    return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
}

func rexAgents() throws -> [Int32: LocalAgent] {
    guard FileManager.default.fileExists(atPath: rexSocket) else { return [:] }
    guard let sessions = rex(["ls", "--json"])?["sessions"] as? [[String: Any]]
    else { throw Failure("Couldn’t list local Rex sessions") }
    var result: [Int32: LocalAgent] = [:]
    for session in sessions {
        guard let id = session["session_id"] as? String,
              let blocks = rex(["block", "ls", "-s", id, "--json"])?["blocks"] as? [[String: Any]]
        else { continue }
        for block in blocks where block["creator_name"] as? String == "com.superlogical.terminal" {
            guard let blockID = block["block_id"] as? String else { continue }
            let target = ["block", "call", "-s", id, "-b", blockID]
            guard let process = rex(target + ["process"])?["foreground"] as? [String: Any],
                  let pid = (process["pid"] as? NSNumber)?.int32Value,
                  let cwd = process["cwd"] as? String, let program = process["name"] as? String
            else { continue }
            let records = rex(target + ["program_status"])?["records"] as? [[String: Any]]
            let record = records?.first { ($0["owner"] as? [String: Any])?["pid"] as? Int32 == pid }
            let app = record?["effective_app"] as? String ?? record?["app"] as? String ?? program
            let agentKind = kind(app == "agy" ? "antigravity" : app)
            guard agentKind != .other || record != nil else { continue }
            let state = record?["state"] as? String ?? "open"
            let status: Status = switch state {
            case "blocked", "error": .needsYou
            case "working": .working
            default: .idle
            }
            let title = record?["title"] as? String ?? rex(target + ["title"])?["title"] as? String ?? app
            let task = title.replacingOccurrences(of: #"^[^\p{L}\p{N}]+\s*"#, with: "", options: .regularExpression)
            let agent = Agent(id: blockID, kind: agentKind, source: .rex, title: task.isEmpty ? app : task,
                              status: status, label: state == "blocked" ? "needs input" : state,
                              since: parseDate(record?["updated_at"]), detail: record?["msg"] as? String,
                              rexSession: id, rexLabel: session["label"] as? String)
            result[pid] = LocalAgent(agent: agent, cwd: cwd)
        }
    }
    return result
}

/// The Herdr app's terminals that run an agent. Plain shells report no status.
/// Their addresses get an "hc:" prefix so `Target.open` can tell them from
/// classic herdr panes.
func herdrCoreAgents() throws -> [LocalAgent] {
    let bin = "\(home)/.local/bin/herdr-core"
    // Checked first so a stopped server reads as no agents, not a failure.
    guard FileManager.default.isExecutableFile(atPath: bin),
          FileManager.default.fileExists(atPath: "\(home)/.local/state/herdr-core/default/default.sock")
    else { return [] }
    guard let data = run(bin, ["ls", "--json"]),
          let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
          let list = json["terminals"] as? [[String: Any]]
    else { throw Failure("`herdr-core ls` failed") }
    return list.compactMap { t in
        guard let addr = t["address"] as? String, let cwd = t["cwd"] as? String,
              let raw = t["status"] as? String else { return nil }
        let status: Status = switch raw {
        case "blocked": .needsYou
        case "working": .working
        default: .idle
        }
        let place = t["where"] as? String ?? ""
        return LocalAgent(agent: Agent(id: "hc:" + addr, kind: kind(t["agent"] as? String), source: .herdr,
                                       title: place.isEmpty ? "herdr \(addr)" : place,
                                       status: status, label: raw == "blocked" ? "needs input" : raw,
                                       herdrPane: "hc:" + addr),
                          cwd: cwd)
    }
}

func herdrAgents() throws -> [LocalAgent] {
    // GUI apps don't get the login shell's PATH.
    let candidates = ["\(home)/.local/bin/herdr", "/opt/homebrew/bin/herdr", "/usr/local/bin/herdr"]
    guard let bin = candidates.first(where: { FileManager.default.isExecutableFile(atPath: $0) }) else { return [] }
    // `herdr agent list` exits 1 both when the server is down and when it fails;
    // the socket tells the two apart.
    let socket = ProcessInfo.processInfo.environment["HERDR_SOCKET_PATH"] ?? "\(home)/.config/herdr/herdr.sock"
    guard FileManager.default.fileExists(atPath: socket) else { return [] }
    guard let data = run(bin, ["agent", "list"]),
          let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
          let list = (json["result"] as? [String: Any])?["agents"] as? [[String: Any]]
    else { throw Failure("`herdr agent list` failed – is the herdr server running?") }
    return list.compactMap { a in
        guard let pane = a["pane_id"] as? String, let cwd = a["cwd"] as? String else { return nil }
        let raw = a["agent_status"] as? String ?? "unknown"
        let status: Status = switch raw {
        case "blocked": .needsYou
        case "working": .working
        default: .idle
        }
        var title = (a["terminal_title_stripped"] as? String ?? "")
        // Claude Code prefixes its terminal title with a spinner glyph.
        title = title.replacingOccurrences(of: #"^[^\p{L}\p{N}]+\s*"#, with: "", options: .regularExpression)
        return LocalAgent(agent: Agent(id: "h:" + pane, kind: kind(a["agent"] as? String), source: .herdr,
                                       title: title.isEmpty ? "herdr pane \(pane)" : title,
                                       status: status, label: raw == "blocked" ? "needs input" : raw,
                                       herdrPane: pane),
                          cwd: cwd)
    }
}

/// Claude Code background jobs. Finished ones and ones untouched for a week
/// are left out: a job's state file stays behind after its process is gone.
func claudeJobs() -> [LocalAgent] {
    let dir = home + "/.claude/jobs"
    let ids = (try? FileManager.default.contentsOfDirectory(atPath: dir)) ?? []
    return ids.compactMap { id in
        guard let j = readJSON("\(dir)/\(id)/state.json"), let cwd = j["cwd"] as? String,
              let updated = parseDate(j["updatedAt"]), -updated.timeIntervalSinceNow < 7 * 86400
        else { return nil }
        let raw = j["state"] as? String ?? "unknown"
        let status: Status
        switch raw {
        case "blocked": status = .needsYou
        case "working": status = .working
        default: return nil
        }
        return LocalAgent(agent: Agent(id: "j:" + id, kind: .claude, source: .job,
                                       title: j["name"] as? String ?? j["detail"] as? String ?? "Background job",
                                       status: status, label: raw, since: updated,
                                       detail: j["needs"] as? String ?? j["detail"] as? String,
                                       sessionID: j["sessionId"] as? String),
                          cwd: cwd)
    }
}

struct ClaudeProcess {
    let pid: Int32
    let session: String?
    let cwd: String
    let name: String
    let status: String
    let since: Date?
    let terminal: Bool
}

func claudeProcesses() -> [ClaudeProcess] {
    let dir = home + "/.claude/sessions"
    let files = (try? FileManager.default.contentsOfDirectory(atPath: dir)) ?? []
    return files.filter { $0.hasSuffix(".json") }.compactMap { f in
        guard let j = readJSON(dir + "/" + f),
              let pid = (j["pid"] as? NSNumber)?.int32Value,
              let cwd = j["cwd"] as? String,
              kill(pid, 0) == 0 // the file outlives a crashed process
        else { return nil }
        return ClaudeProcess(
            pid: pid, session: j["sessionId"] as? String, cwd: cwd, name: j["name"] as? String ?? "claude",
            status: j["status"] as? String ?? "unknown",
            since: (j["statusUpdatedAt"] as? Double).map { Date(timeIntervalSince1970: $0 / 1000) },
            // Conductor and scripts run Claude Code through the SDK or `-p`; only
            // "cli" + "interactive" is someone's terminal.
            terminal: j["entrypoint"] as? String == "cli" && j["kind"] as? String == "interactive")
    }
}

struct AntigravityConversation {
    let id: String
    let appDir: String
    let title: String
    let preview: String
    let status: String
    let source: String
    let agentName: String
    let parentID: String
    let notFullyIdle: Bool
    let workspacePaths: [String]
    let updatedAt: Date?

    var primaryWorkspace: String? { workspacePaths.first }
    var isRunning: Bool { status == "CASCADE_RUN_STATUS_RUNNING" }
}

func parseWorkspaceURIs(_ raw: String?) -> [String] {
    guard let raw, let data = raw.data(using: .utf8),
          let uris = (try? JSONSerialization.jsonObject(with: data)) as? [String]
    else { return [] }
    return uris.compactMap { u in
        if u.hasPrefix("file://") { return URL(string: u)?.path ?? String(u.dropFirst(7)) }
        return u.hasPrefix("/") ? u : nil
    }
}

func antigravityConversations(in appDir: String) throws -> [AntigravityConversation] {
    let db = appDir + "/conversation_summaries.db"
    guard FileManager.default.fileExists(atPath: db) else { return [] }
    let rows = try query(db, """
        select conversation_id, title, preview, status, source, agent_name,
               parent_conversation_id, not_fully_idle, workspace_uris, last_modified_time
        from conversation_summaries
        where killed = 0
        order by last_modified_time desc
        """)
    return rows.compactMap { r in
        guard let id = r["conversation_id"] else { return nil }
        let rawDate = parseDate(r["last_modified_time"])
        let updated = rawDate.flatMap { $0.timeIntervalSince1970 > 86400 ? $0 : nil }
        let nfi = (r["not_fully_idle"] ?? "0").lowercased()
        return AntigravityConversation(
            id: id, appDir: appDir,
            title: r["title"] ?? "",
            preview: r["preview"] ?? "",
            status: r["status"] ?? "",
            source: r["source"] ?? "",
            agentName: r["agent_name"] ?? "",
            parentID: r["parent_conversation_id"] ?? "",
            notFullyIdle: nfi != "0" && nfi != "false" && !nfi.isEmpty,
            workspacePaths: parseWorkspaceURIs(r["workspace_uris"]),
            updatedAt: updated)
    }
}

func antigravityPresenceIDs() -> Set<String> {
    let dir = antigravityCLIDir + "/presence"
    let files = (try? FileManager.default.contentsOfDirectory(atPath: dir)) ?? []
    return Set(files.filter { $0.hasSuffix(".lock") }.map { String($0.dropLast(5)) })
}

struct AntigravityProcess {
    let pid: Int32
    let cwd: String
    let started: Date
    let explicitSession: String?
}

func antigravityProcesses(from procs: [Proc]) -> [AntigravityProcess] {
    let nonInteractive: Set<String> = [
        "acp", "agent", "agents", "changelog", "conversations", "help",
        "install", "mcp", "mic-serve", "models", "plugin", "plugins",
        "remote-control", "update", "usage",
    ]
    let nonInteractiveFlags: Set<String> = ["-p", "--print", "--prompt", "-h", "--help"]
    return procs.compactMap { p in
        let parts = p.command.split(separator: " ").map(String.init)
        guard let exe = parts.first, URL(fileURLWithPath: exe).lastPathComponent == "agy" else { return nil }
        let args = Array(parts.dropFirst())
        if args.contains(where: nonInteractiveFlags.contains) { return nil }
        if let firstArg = args.first(where: { !$0.hasPrefix("-") }), nonInteractive.contains(firstArg) { return nil }
        guard let dir = cwd(of: p.pid) else { return nil }
        var explicit: String?
        for i in args.indices where (args[i] == "-r" || args[i] == "--resume" || args[i] == "--conversation") && i + 1 < args.count {
            explicit = args[i + 1]
        }
        return AntigravityProcess(pid: p.pid, cwd: dir, started: p.started, explicitSession: explicit)
    }
}

func antigravitySubagentTitle(_ c: AntigravityConversation) -> String {
    if !c.title.isEmpty {
        return c.agentName.isEmpty || c.agentName == "self" ? c.title : "\(c.agentName): \(c.title)"
    }
    // Worktree folders encode the subagent role:
    // ".../subagent-Issue-248-AGENTS-md-Author-self-e0aae896"
    if let path = c.primaryWorkspace {
        let base = URL(fileURLWithPath: path).lastPathComponent
        if base.hasPrefix("subagent-") {
            var role = String(base.dropFirst("subagent-".count))
            role = role.replacingOccurrences(of: #"-[0-9a-f]{8}$"#, with: "", options: .regularExpression)
            if !c.agentName.isEmpty, role.hasSuffix("-\(c.agentName)") {
                role = String(role.dropLast(c.agentName.count + 1))
            }
            role = role.replacingOccurrences(of: "-", with: " ").trimmingCharacters(in: .whitespaces)
            if !role.isEmpty {
                return c.agentName.isEmpty || c.agentName == "self" ? role : "\(c.agentName): \(role)"
            }
        }
    }
    if !c.preview.isEmpty && !c.preview.hasPrefix("<") {
        let p = c.preview.replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespaces)
        if !p.isEmpty { return String(p.prefix(120)) }
    }
    return c.agentName.isEmpty ? "subagent" : c.agentName
}

func antigravitySubagents(conversations: [AntigravityConversation])
    -> (tasks: [(cwd: String, task: BackgroundTask)], worktrees: [(path: String, rootCwd: String, id: String)]) {
    let byID = Dictionary(conversations.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
    func rootWorkspace(of c: AntigravityConversation) -> String? {
        var cur = c
        var seen: Set<String> = [cur.id]
        while !cur.parentID.isEmpty, let parent = byID[cur.parentID], seen.insert(parent.id).inserted {
            cur = parent
        }
        return cur.primaryWorkspace ?? c.primaryWorkspace
    }
    var tasks: [(String, BackgroundTask)] = []
    var worktrees: [(String, String, String)] = []
    for c in conversations where !c.parentID.isEmpty {
        guard let rootCwd = rootWorkspace(of: c) else { continue }
        if let wt = c.primaryWorkspace, wt.contains("/worktrees/") {
            worktrees.append((wt, rootCwd, c.id))
        }
        let recent = c.updatedAt.map { -$0.timeIntervalSinceNow < 600 } ?? false
        guard c.isRunning || recent else { continue }
        tasks.append((rootCwd, BackgroundTask(
            id: c.id, isCommand: false, agent: .antigravity,
            title: antigravitySubagentTitle(c), running: c.isRunning,
            since: c.updatedAt, parent: c.parentID)))
    }
    return (tasks, worktrees)
}

func matchAntigravityConversation(cwd: String, explicitID: String?, in topLevel: [AntigravityConversation],
                                  presence: Set<String>) -> AntigravityConversation? {
    if let explicitID, let c = topLevel.first(where: { $0.id == explicitID }) { return c }
    if let c = topLevel.first(where: { presence.contains($0.id) && $0.workspacePaths.contains(cwd) }) { return c }
    return topLevel.first(where: { $0.updatedAt != nil && $0.workspacePaths.contains(cwd) })
}

struct Snapshot {
    var workspaces: [Workspace] = []
    var problems: [String] = []
}

func collect() -> Snapshot {
    var snap = Snapshot()
    var workspaces: [Workspace] = []
    do { workspaces = try conductorWorkspaces() } catch { snap.problems.append("Conductor: \(error.localizedDescription)") }

    var local: [LocalAgent] = []
    do { local = try herdrCoreAgents() } catch { snap.problems.append("Herdr app: \(error.localizedDescription)") }
    do { local += try herdrAgents() } catch { snap.problems.append("herdr: \(error.localizedDescription)") }

    local += claudeJobs()

    let procs = processes()
    let claude = claudeProcesses()
    var rexPanes: [Int32: LocalAgent] = [:]
    do { rexPanes = try rexAgents() } catch { snap.problems.append("Rex: \(error.localizedDescription)") }

    var agyCLIConvs: [AntigravityConversation] = []
    do { agyCLIConvs = try antigravityConversations(in: antigravityCLIDir) }
    catch { snap.problems.append("Antigravity CLI: \(error.localizedDescription)") }
    var agyAppConvs: [AntigravityConversation] = []
    do { agyAppConvs = try antigravityConversations(in: antigravityAppDir) }
    catch { snap.problems.append("Antigravity app: \(error.localizedDescription)") }

    let agyCLITop = agyCLIConvs.filter { $0.parentID.isEmpty }
    let agyPresence = antigravityPresenceIDs()
    let agyProcs = antigravityProcesses(from: procs)

    // herdr reports no pid, so a herdr Claude or Antigravity agent is matched to its session by folder.
    for i in local.indices where local[i].agent.source == .herdr {
        if local[i].agent.kind == .claude {
            if let p = claude.first(where: { $0.terminal && $0.cwd == local[i].cwd }), let s = p.session {
                local[i].agent.lastMessage = transcriptLastMessage(cwd: p.cwd, session: s)
                local[i].agent.sessionID = s
            }
        } else if local[i].agent.kind == .antigravity {
            let explicit = agyProcs.first(where: { $0.cwd == local[i].cwd })?.explicitSession
            if let c = matchAntigravityConversation(cwd: local[i].cwd, explicitID: explicit,
                                                    in: agyCLITop, presence: agyPresence) {
                if !c.title.isEmpty { local[i].agent.title = c.title }
                local[i].agent.sessionID = c.id
                local[i].agent.since = c.updatedAt
                local[i].agent.lastMessage = antigravityLastMessage(conversation: c.id, appDirs: [antigravityCLIDir])
            }
        }
    }
    let herdrClaudeCwds = Set(local.filter { $0.agent.source == .herdr && $0.agent.kind == .claude }.map(\.cwd))
    for p in claude where p.terminal && !herdrClaudeCwds.contains(p.cwd) {
        let status: Status = p.status == "busy" ? .working : .idle
        var a = Agent(id: "t:\(p.pid)", kind: .claude, source: .terminal, title: p.name, status: status,
                      label: p.status == "busy" ? "working" : p.status, since: p.since)
        a.lastMessage = p.session.flatMap { transcriptLastMessage(cwd: p.cwd, session: $0) }
        a.sessionID = p.session
        local.append(LocalAgent(agent: a, cwd: p.cwd, pid: p.pid))
    }

    var agyPidSessions: [Int32: String] = [:]
    let herdrAgyCwds = Set(local.filter { $0.agent.source == .herdr && $0.agent.kind == .antigravity }.map(\.cwd))
    for p in agyProcs {
        let conv = matchAntigravityConversation(cwd: p.cwd, explicitID: p.explicitSession,
                                                in: agyCLITop, presence: agyPresence)
        if let id = conv?.id { agyPidSessions[p.pid] = id }
        guard !herdrAgyCwds.contains(p.cwd) else { continue }
        let (status, label): (Status, String) = if conv?.isRunning == true {
            (.working, "working")
        } else if conv?.notFullyIdle == true {
            (.working, "background tasks")
        } else {
            (.idle, "idle")
        }
        let title = (conv?.title.isEmpty == false ? conv!.title : nil) ?? "agy"
        var a = Agent(id: "ag:\(p.pid)", kind: .antigravity, source: .terminal, title: title,
                      status: status, label: label, since: conv?.updatedAt ?? p.started)
        a.sessionID = conv?.id
        a.lastMessage = conv.flatMap { antigravityLastMessage(conversation: $0.id, appDirs: [antigravityCLIDir]) }
        local.append(LocalAgent(agent: a, cwd: p.cwd, pid: p.pid))
    }

    // Antigravity Desktop app native conversations (excluding CLI conversations mirrored into it).
    let cliConvIDs = Set(agyCLIConvs.map(\.id))
    let desktopTop = agyAppConvs.filter {
        $0.parentID.isEmpty && $0.source != "CORTEX_TRAJECTORY_SOURCE_CLI"
            && !cliConvIDs.contains($0.id) && $0.updatedAt != nil && $0.primaryWorkspace != nil
    }
    for (dir, convs) in Dictionary(grouping: desktopTop, by: { $0.primaryWorkspace! }) {
        let busy = convs.filter { $0.isRunning || $0.notFullyIdle }
        let chosen = busy.isEmpty
            ? convs.max(by: { ($0.updatedAt ?? .distantPast) < ($1.updatedAt ?? .distantPast) }).map { [$0] } ?? []
            : busy
        for c in chosen {
            let (status, label): (Status, String) = c.isRunning ? (.working, "working")
                : c.notFullyIdle ? (.working, "background tasks") : (.idle, "idle")
            let title = c.title.isEmpty ? "Antigravity" : c.title
            var a = Agent(id: "agd:" + c.id, kind: .antigravity, source: .antigravity, title: title,
                          status: status, label: label, since: c.updatedAt, sessionID: c.id, antigravitySession: c.id)
            a.lastMessage = antigravityLastMessage(conversation: c.id, appDirs: [antigravityAppDir])
            local.append(LocalAgent(agent: a, cwd: dir))
        }
    }

    // Keep the transcript and session ID from the native CLI source. Match by
    // PID so two panes using the same checkout remain distinct.
    for i in local.indices where local[i].pid != nil {
        let agent = local[i].agent
        guard let pid = local[i].pid,
              var pane = rexPanes.removeValue(forKey: pid) else { continue }
        pane.agent.lastMessage = agent.lastMessage
        pane.agent.sessionID = agent.sessionID
        if pane.agent.label == "open" {
            pane.agent.status = agent.status
            pane.agent.label = agent.label
            pane.agent.since = agent.since
        }
        local[i] = pane
    }
    local += rexPanes.values.sorted { $0.agent.id < $1.agent.id }

    for l in local {
        // A shell in a parent directory (e.g. ~/repos) must not absorb
        // separate Rex checkouts underneath it.
        let repo = l.agent.source == .rex ? checkout(l.cwd) : nil
        let root = repo?.path ?? l.cwd
        if let i = workspaces.firstIndex(where: { l.agent.source == .rex ? $0.path == root : contains($0.path, root) }) {
            workspaces[i].agents.removeAll { $0.source == .conductor && $0.status == .idle }
            workspaces[i].agents.append(l.agent)
            continue
        }
        var w = repo ?? checkout(l.cwd)
            ?? Workspace(path: l.cwd, repo: "", name: URL(fileURLWithPath: l.cwd).lastPathComponent, source: .terminal)
        w.source = l.agent.source
        w.agents = [l.agent]
        workspaces.append(w)
    }
    // Every Claude Code process has a session file, including Conductor's, so
    // this covers subagents of agents from all sources.
    var tasks = claude.flatMap { p in p.session.map { s in claudeSubagents(cwd: p.cwd, session: s).map { (p.cwd, $0) } } ?? [] }
    do { tasks += try codexSubagents() } catch { snap.problems.append("Codex subagents: \(error.localizedDescription)") }
    // Merge CLI and Desktop Antigravity conversations (preferring CLI for live status).
    let mergedAgyConvs = agyCLIConvs + agyAppConvs.filter { !cliConvIDs.contains($0.id) }
    let agySubs = antigravitySubagents(conversations: mergedAgyConvs)
    tasks += agySubs.tasks
    tasks += runningCommands(procs: procs,
                             claudeSessions: Dictionary(claude.compactMap { p in p.session.map { (p.pid, $0) } },
                                                        uniquingKeysWith: { a, _ in a }),
                             antigravitySessions: agyPidSessions,
                             subagentWorktrees: agySubs.worktrees)
    for (dir, task) in tasks {
        if let pid = task.parent,
           let i = workspaces.firstIndex(where: { w in w.agents.contains { $0.sessionID == pid } }) {
            workspaces[i].tasks.append(task)
        } else if let i = workspaces.indices.filter({ contains(workspaces[$0].path, dir) })
            .max(by: { workspaces[$0].path.count < workspaces[$1].path.count }) {
            workspaces[i].tasks.append(task)
        }
    }
    // Sources only say "idle" once an agent's turn ends, even when subagents or
    // commands it started are still running; it is waiting on those, not done.
    for i in workspaces.indices where workspaces[i].tasks.contains(where: \.running) {
        for j in workspaces[i].agents.indices where workspaces[i].agents[j].status == .idle {
            workspaces[i].agents[j].status = .working
            workspaces[i].agents[j].label = "background tasks"
        }
    }
    snap.workspaces = workspaces
    return snap
}

// MARK: Store

@MainActor
final class AgentsStore: ObservableObject {
    @Published var workspaces: [Workspace] = []
    @Published var problems: [String] = []
    @Published var updatedAt: Date?
    /// When each agent was first seen in its current status, for sources that
    /// don't record it (herdr).
    private var seen: [String: (label: String, at: Date)] = [:]
    private var timer: Timer?
    private var refreshing = false
    /// Agents that needed you at the last refresh; nil until the first one, so
    /// launching doesn't notify about everything already waiting.
    private var needsYou: Set<String>?

    init() {
        Task { await refresh() }
        timer = Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { [weak self] _ in
            Task { await self?.refresh() }
        }
    }

    func refresh() async {
        guard !refreshing else { return }
        refreshing = true
        defer { refreshing = false }
        var snap = await Task.detached { collect() }.value
        var nextSeen: [String: (label: String, at: Date)] = [:]
        for wi in snap.workspaces.indices {
            for ai in snap.workspaces[wi].agents.indices {
                let a = snap.workspaces[wi].agents[ai]
                let prev = seen[a.id]
                let at = prev?.label == a.label ? prev!.at : Date()
                nextSeen[a.id] = (a.label, at)
                if a.since == nil { snap.workspaces[wi].agents[ai].since = at }
            }
        }
        seen = nextSeen
        let now = Set(snap.workspaces.flatMap(\.agents).filter { $0.status == .needsYou }.map(\.id))
        if let before = needsYou {
            for w in snap.workspaces {
                for a in w.agents where now.contains(a.id) && !before.contains(a.id) { notify(a, in: w) }
            }
        }
        needsYou = now
        workspaces = snap.workspaces
        openRepos = Set(workspaces.map(repoKey)).sorted()
        problems = snap.problems
        updatedAt = Date()
    }

    /// Busy sections are sorted by name: their activity times change every
    /// refresh, and sorting by them reshuffles the cards every 5 seconds.
    func section(_ s: Status, stale: Bool = false) -> [Workspace] {
        let items = workspaces.filter { $0.status == s && (s != .idle || $0.isStale == stale) }
        if s != .idle { return items.sorted { ($0.repo, $0.name) < ($1.repo, $1.name) } }
        return items.sorted { ($0.lastActivity ?? .distantPast) > ($1.lastActivity ?? .distantPast) }
    }

    private func notify(_ a: Agent, in w: Workspace) {
        let c = UNMutableNotificationContent()
        c.title = "\(w.name) needs you"
        c.subtitle = "\(a.label.prefix(1).uppercased() + a.label.dropFirst()): \(a.title)"
        c.body = a.detail ?? a.lastMessage ?? ""
        c.sound = .default
        c.userInfo = Target(w, a).userInfo
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: UUID().uuidString, content: c, trigger: nil))
    }

    func count(_ s: Status) -> Int { workspaces.flatMap(\.agents).filter { $0.status == s }.count }
}

// MARK: Opening a workspace

/// The workspace and its notifications use the same destination.
struct Target {
    var path: String
    var conductorID: String?
    var session: String?
    var pane: String?
    var rexSession: String?
    var rexBlock: String?
    var antigravitySession: String?

    init(_ w: Workspace, _ a: Agent?) {
        path = w.path
        conductorID = w.conductorID
        session = a?.conductorSession
        rexSession = a?.rexSession
        rexBlock = a?.source == .rex ? a?.id : nil
        pane = a?.herdrPane ?? w.agents.first { $0.herdrPane != nil }?.herdrPane
        antigravitySession = a?.antigravitySession ?? w.agents.first { $0.antigravitySession != nil }?.antigravitySession
    }

    init?(userInfo: [AnyHashable: Any]) {
        guard let p = userInfo["path"] as? String else { return nil }
        path = p
        conductorID = userInfo["conductorID"] as? String
        session = userInfo["session"] as? String
        pane = userInfo["pane"] as? String
        rexSession = userInfo["rexSession"] as? String
        rexBlock = userInfo["rexBlock"] as? String
        antigravitySession = userInfo["antigravitySession"] as? String
    }

    var userInfo: [String: String] {
        var u = ["path": path]
        u["conductorID"] = conductorID
        u["session"] = session
        u["pane"] = pane
        u["rexSession"] = rexSession
        u["rexBlock"] = rexBlock
        u["antigravitySession"] = antigravitySession
        return u
    }

    var appName: String {
        rexBlock != nil ? "Rex" : pane != nil ? "herdr" : conductorID != nil ? "Conductor" : antigravitySession != nil ? "Antigravity" : "Finder"
    }

    // Each branch also activates the app it targets: a link or a pane switch on
    // its own changes the app's view without bringing its window forward, so
    // on another display or Space nothing visible happens.
    func open() {
        if let rexSession, let rexBlock {
            Task.detached {
                let clients = rex(["client", "ls", "--json"])?["clients"] as? [[String: Any]]
                let client = clients?.first {
                    ($0["info"] as? [String: Any])?["kind"] as? String == "app" &&
                    ($0["principal"] as? [String: Any])?["transport"] as? String == "unix"
                }
                if let id = client?["client_id"] as? String {
                    _ = rex(["-C", id, "do", "session.select", "session_id=" + rexSession])
                }
                _ = rex(["focus", "-s", rexSession, rexBlock])
                await MainActor.run { _ = NSWorkspace.shared.open(URL(fileURLWithPath: "/Applications/Rex.app")) }
            }
        } else if let pane, pane.hasPrefix("hc:") {
            // The Herdr app has no way to focus a terminal from outside it.
            NSWorkspace.shared.open(URL(fileURLWithPath: "/Applications/Herdr.app"))
        } else if let pane {
            let bin = ["\(home)/.local/bin/herdr", "/opt/homebrew/bin/herdr", "/usr/local/bin/herdr"]
                .first { FileManager.default.isExecutableFile(atPath: $0) }
            if let bin { _ = run(bin, ["agent", "focus", pane]) }
            if let app = herdrTerminalApp() {
                NSWorkspace.shared.openApplication(at: app, configuration: NSWorkspace.OpenConfiguration())
            }
        } else if let conductorID {
            // Undocumented: handled by Conductor's frontend as "open-workspace";
            // `session` picks the chat tab.
            var c = URLComponents(string: "conductor://workspace")!
            c.queryItems = [URLQueryItem(name: "id", value: conductorID)]
                + (session.map { [URLQueryItem(name: "session", value: $0)] } ?? [])
            // Activate first, then send the link. Conductor focuses itself when a
            // link arrives, and an app that is already active isn't switched to
            // again, so macOS stays on the current Space instead of moving to the
            // one Conductor's window is on.
            let url = c.url!
            if let app = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.conductor.app") {
                NSWorkspace.shared.openApplication(at: app, configuration: NSWorkspace.OpenConfiguration()) { _, _ in
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { NSWorkspace.shared.open(url) }
                }
            } else {
                NSWorkspace.shared.open(url)
            }
        } else if antigravitySession != nil {
            NSWorkspace.shared.open(URL(fileURLWithPath: "/Applications/Antigravity.app"))
        } else {
            NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)])
        }
    }
}

func executablePath(_ pid: Int32) -> String? {
    var buf = [CChar](repeating: 0, count: 4096)
    return proc_pidpath(pid, &buf, UInt32(buf.count)) > 0 ? String(cString: buf) : nil
}

/// The app herdr's client is running in (Terminal, iTerm, Ghostty, …): the
/// first ancestor of a herdr process whose executable is inside an .app bundle.
func herdrTerminalApp() -> URL? {
    let procs = processes()
    let parent = Dictionary(procs.map { ($0.pid, $0.ppid) }, uniquingKeysWith: { a, _ in a })
    for p in procs where executablePath(p.pid).map({ URL(fileURLWithPath: $0).lastPathComponent == "herdr" }) == true {
        var pid = p.ppid
        while pid > 1 {
            if let path = executablePath(pid), let r = path.range(of: ".app/Contents/MacOS/") {
                return URL(fileURLWithPath: String(path[..<r.lowerBound]) + ".app")
            }
            pid = parent[pid] ?? 0
        }
    }
    return nil
}

extension Workspace {
    /// The agent that most needs attention.
    var lead: Agent? { agents.min { $0.status < $1.status } }
    var sources: Set<String> { Set([source.rawValue] + agents.map { $0.source.rawValue }) }
    var target: Target { Target(self, lead) }
    var title: String { repo.isEmpty || repo == name ? name : "\(repo) / \(name)" }
}

// MARK: UI

struct AgentsView: View {
    @ObservedObject var store: AgentsStore
    @State private var showStale = false
    @State private var path: [String] = []
    @AppStorage("agentsSource") private var filter = "" // a Source's rawValue; empty shows every source
    private let grid = [GridItem(.adaptive(minimum: 354), spacing: 16, alignment: .top)]

    var body: some View {
        NavigationStack(path: $path) {
            ScrollView { content }
                .navigationTitle("Agents")
                .navigationSubtitle("\(store.count(.needsYou)) need you · \(store.count(.working)) working · \(store.workspaces.count) workspaces")
                .navigationDestination(for: String.self) { id in
                    if let w = store.workspaces.first(where: { $0.id == id }) {
                        WorkspacePage(workspace: w)
                    } else {
                        ContentUnavailableView("Workspace Closed", systemImage: "xmark.circle",
                                               description: Text("This workspace is no longer open."))
                    }
                }
        }
    }

    func card(_ w: Workspace) -> some View {
        WorkspaceCard(workspace: w).onTapGesture { path.append(w.id) }
    }

    var content: some View {
        VStack(alignment: .leading, spacing: 22) {
            if store.workspaces.isEmpty {
                ContentUnavailableView("No workspaces open", systemImage: "square.grid.2x2",
                                       description: Text("Running agents will appear here."))
            } else {
                ViewThatFits(in: .horizontal) {
                    filters.fixedSize()
                    ScrollView(.horizontal) { filters }.scrollIndicators(.hidden)
                }
            }
            section("Needs you", tint: needsColor, store.section(.needsYou))
            // Idle comes before Working: an idle agent has finished and is
            // waiting on your next step; a working one doesn't need you yet.
            section("Idle", tint: .secondary, store.section(.idle))
            section("Working", tint: workingColor, store.section(.working))
            staleSection
            ForEach(store.problems, id: \.self) { p in
                Label(p, systemImage: "exclamationmark.triangle.fill").font(.caption).foregroundStyle(.orange)
            }
        }
        .padding(20)
    }

    func shown(_ items: [Workspace]) -> [Workspace] { filter.isEmpty ? items : items.filter { $0.sources.contains(filter) } }

    var filters: some View {
        HStack(spacing: 6) {
            chip("All sources", tint: palette.command, count: store.workspaces.count, value: "")
            ForEach(Source.allCases, id: \.self) { s in
                let n = store.workspaces.filter { $0.sources.contains(s.rawValue) }.count
                if n > 0 { chip(s.rawValue, tint: s.tint, count: n, value: s.rawValue) }
            }
        }
    }

    func chip(_ title: String, tint: Color, count: Int, value: String) -> some View {
        let on = filter == value
        return Button { filter = value } label: {
            HStack(spacing: 6) {
                Circle().fill(tint).frame(width: 6, height: 6)
                Text(title)
                Text("\(count)").monospacedDigit().foregroundStyle(.secondary)
            }
            .font(.system(size: 12, weight: on ? .semibold : .regular))
            .padding(.horizontal, 12).padding(.vertical, 7)
            .background(Capsule().fill(on ? tint.opacity(0.14) : Chrome.surface))
            .overlay(Capsule().strokeBorder(on ? tint.opacity(0.45) : Chrome.hairline))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    func header(_ title: String, tint: Color, count: Int) -> some View {
        HStack(spacing: 7) {
            Circle().fill(tint).frame(width: 8, height: 8)
            Text(title).font(.system(size: 16, weight: .semibold))
            Text(count.formatted()).font(.system(size: 11, weight: .semibold)).foregroundStyle(.secondary)
                .padding(.horizontal, 7).padding(.vertical, 2).background(Chrome.raised, in: Capsule())
        }
    }

    @ViewBuilder
    func section(_ title: String, tint: Color, _ all: [Workspace]) -> some View {
        let items = shown(all)
        if !items.isEmpty {
            VStack(alignment: .leading, spacing: 10) {
                header(title, tint: tint, count: items.count)
                LazyVGrid(columns: grid, spacing: 16) { ForEach(items) { card($0) } }
            }
        }
    }

    @ViewBuilder var staleSection: some View {
        let stale = shown(store.section(.idle, stale: true))
        if !stale.isEmpty {
            VStack(alignment: .leading, spacing: 10) {
                Button { withAnimation(.easeOut(duration: 0.15)) { showStale.toggle() } } label: {
                    HStack(spacing: 6) {
                        header("Stale · nothing for 2+ weeks", tint: .brown, count: stale.count)
                        Image(systemName: "chevron.right").font(.system(size: 9, weight: .bold)).foregroundStyle(.secondary)
                            .rotationEffect(.degrees(showStale ? 90 : 0))
                        Spacer()
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                if showStale {
                    LazyVGrid(columns: grid, spacing: 16) { ForEach(stale) { card($0) } }
                }
            }
        }
    }
}

var needsColor: Color { palette.needs }
var workingColor: Color { palette.working }

func ago(_ d: Date?) -> String {
    guard let d else { return "–" }
    let s = Int(-d.timeIntervalSinceNow)
    if s < 60 { return "now" }
    if s < 3600 { return "\(s / 60)m" }
    if s < 86400 { return "\(s / 3600)h" }
    return "\(s / 86400)d"
}

/// The open workspaces' repos, sorted. Colors go to repos in this order rather
/// than by hashing names, because 8 colors over ~14 repo names always collide
/// and the repos open at once are usually fewer than 8.
var openRepos: [String] = []

func repoColor(_ repo: String) -> Color {
    let hues = [0x7DB4E8, 0xB39DF2, 0x5FC9C0, 0xE07FB8, 0xD9C26A, 0xC4A484, 0x9FB4C8, 0xE8E3D8] // no orange or green: statuses use those
    return hex(hues[(openRepos.firstIndex(of: repo) ?? 0) % hues.count])
}

func repoKey(_ w: Workspace) -> String { w.repo.isEmpty ? w.name : w.repo }

func color(_ s: Status) -> Color {
    switch s { case .needsYou: needsColor; case .working: workingColor; case .idle: .secondary }
}

struct WorkspaceCard: View {
    let workspace: Workspace
    @State private var hovering = false

    var body: some View {
        let w = workspace
        let accent = repoColor(repoKey(w))
        VStack(alignment: .leading, spacing: 11) {
            HStack(spacing: 10) {
                Image(systemName: "folder.fill").font(.system(size: 15))
                    .foregroundStyle(accent.gradient).frame(width: 34, height: 34)
                    .background(accent.opacity(0.13), in: RoundedRectangle(cornerRadius: 10))
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 4) {
                        if !w.repo.isEmpty && w.repo != w.name {
                            Text(w.repo).foregroundStyle(.secondary).truncationMode(.middle)
                            Text("/").foregroundStyle(.tertiary)
                        }
                        Text(w.name).fontWeight(.semibold).layoutPriority(1)
                    }.font(.system(size: 14)).lineLimit(1)
                    if let b = w.branch {
                        Label(b, systemImage: "arrow.triangle.branch").font(mono(11))
                            .foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                    }
                }
                Spacer(minLength: 0)
                SourceBadge(source: w.source)
            }
            Divider()
            ForEach(w.agents) { AgentRow(agent: $0) }
            if let m = w.lead?.lastMessage {
                Text(markdown(m)).font(.callout).lineSpacing(2).foregroundStyle(.secondary).lineLimit(2)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            if !w.tasks.isEmpty { TaskList(tasks: w.tasks) }
            HStack(spacing: 6) {
                Label(ago(w.lastActivity) == "now" ? "Active now" : "Active \(ago(w.lastActivity)) ago",
                      systemImage: "clock")
                Spacer()
                AgeChip(createdAt: w.createdAt)
                Image(systemName: "chevron.right").font(.system(size: 9, weight: .bold))
                    .foregroundStyle(hovering ? accent : .secondary)
            }.font(.caption).foregroundStyle(.secondary)
        }
        .padding(16)
        .surface(hovering: hovering, border: w.status == .needsYou ? needsColor.opacity(0.45) : Chrome.hairline,
                 tint: w.status == .idle ? nil : color(w.status))
        .contentShape(Rectangle())
        .onHover { hovering = $0 }
        .contextMenu { WorkspaceActions(workspace: w) }
        .help(w.path)
    }
}

struct AgentRow: View {
    let agent: Agent

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 8) {
                KindIcon(kind: agent.kind)
                if agent.source == .rex {
                    Text(agent.rexLabel.map { "Rex · " + $0 } ?? "Rex").font(.caption).foregroundStyle(Source.rex.tint)
                        .lineLimit(1).help("Rex")
                }
                Text(agent.title).font(.system(size: 13, weight: .medium)).lineLimit(1).truncationMode(.tail)
                Spacer(minLength: 4)
                StatusPill(status: agent.status, label: agent.label, since: agent.since)
            }
            if let d = agent.detail {
                Text(d).font(.caption).foregroundStyle(agent.status == .needsYou ? needsColor : .secondary)
                    .lineLimit(2).padding(.leading, 24)
            }
        }
    }
}

struct KindIcon: View {
    let kind: Kind

    var body: some View {
        Image(systemName: kindIcon(kind))
            .font(.system(size: 11, weight: .semibold))
            .foregroundStyle(brand(kind))
            .frame(width: 16)
    }
}

/// Subagents and running commands, running first; long lists are cut to four.
struct TaskList: View {
    let tasks: [BackgroundTask]

    var body: some View {
        let sorted = tasks.sorted { ($0.running ? 0 : 1, $1.since ?? .distantPast) < ($1.running ? 0 : 1, $0.since ?? .distantPast) }
        let subagents = tasks.filter { !$0.isCommand && $0.running }.count
        let commands = tasks.filter(\.isCommand).count
        VStack(alignment: .leading, spacing: 5) {
            Text([subagents > 0 ? "\(subagents) subagent\(subagents == 1 ? "" : "s") running" : nil,
                  commands > 0 ? "\(commands) command\(commands == 1 ? "" : "s") running" : nil,
                  subagents + commands == 0 ? "Recently finished" : nil]
                .compactMap { $0 }.joined(separator: " · "))
                .font(mono(10)).foregroundStyle(.secondary).textCase(.lowercase)
            ForEach(sorted.prefix(4)) { t in
                HStack(spacing: 8) {
                    Image(systemName: t.isCommand ? "chevron.right.square.fill" : "person.2.fill")
                        .font(.system(size: 10))
                        .foregroundStyle(brand(t.agent))
                        .frame(width: 16)
                    Text(t.title)
                        .font(t.isCommand ? .system(size: 11, design: .monospaced) : .system(size: 11))
                        .lineLimit(1).truncationMode(.tail)
                        .foregroundStyle(t.running ? .primary : .secondary)
                    Spacer(minLength: 4)
                    StatusPill(status: t.running ? .working : .idle, label: t.running ? "running" : "done", since: t.since)
                }
                .help(t.title)
            }
            if sorted.count > 4 {
                Text("+\(sorted.count - 4) more").font(mono(10)).foregroundStyle(.secondary).padding(.leading, 24)
            }
        }
        .padding(8)
        .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(Chrome.background))
    }
}

struct StatusPill: View {
    let status: Status
    let label: String
    let since: Date?
    @State private var pulse = false

    var body: some View {
        let tint = color(status)
        HStack(spacing: 4) {
            // The animation is attached to the dot alone: started with withAnimation,
            // a repeating animation also captures any layout change made at that
            // moment, and the views around it bob up and down forever.
            Circle().fill(tint).frame(width: 6, height: 6)
                .opacity(status == .working && pulse ? 0.3 : 1)
                .animation(.easeInOut(duration: 0.9).repeatForever(), value: pulse)
            Text("\(label) · \(ago(since))").font(mono(10))
        }
        .lineLimit(1).fixedSize(horizontal: true, vertical: false)
        .padding(.horizontal, 8).padding(.vertical, 4)
        .background(tint.opacity(0.10), in: Capsule())
        .foregroundStyle(status == .idle ? Color.secondary : tint)
        .onAppear { pulse = true }
    }
}

struct SourceBadge: View {
    let source: Source

    var body: some View {
        Text(source.rawValue)
            .font(.system(size: 11, weight: .medium)).fixedSize()
            .foregroundStyle(source.tint)
            .padding(.horizontal, 6).padding(.vertical, 2)
            .background(RoundedRectangle(cornerRadius: 4, style: .continuous).fill(source.tint.opacity(0.15)))
    }
}

struct AgeChip: View {
    let createdAt: Date?

    var body: some View {
        if let createdAt {
            let days = -createdAt.timeIntervalSinceNow / 86400
            let tint: Color = days > 7 ? Color(red: 0.95, green: 0.33, blue: 0.30) : days > 2 ? needsColor : .secondary
            Text(ago(createdAt) == "now" ? "new" : ago(createdAt) + " old")
                .font(mono(10))
                .foregroundStyle(tint)
                .help("Worktree created \(createdAt.formatted(date: .abbreviated, time: .shortened))")
        }
    }
}

func capitalized(_ s: String) -> String { s.prefix(1).uppercased() + s.dropFirst() }

struct WorkspaceActions: View {
    let workspace: Workspace

    var body: some View {
        Button("Open in \(workspace.target.appName)") { workspace.target.open() }
        Button("Reveal in Finder") { NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: workspace.path)]) }
        Button("Copy Path") {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(workspace.path, forType: .string)
        }
    }
}
