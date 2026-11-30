import Foundation

// MARK: - Constants

let PROJ = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".claude/projects")
/// Grace window: a session whose `claude` process has exited lingers this long as an "ended" card
/// before dropping off. Live sessions are never subject to this (they stay via the live-session set).
let RECENT_WINDOW: TimeInterval = 3 * 60
let LIVE_FILE_S: TimeInterval = 5
let SUBAGENT_LIVE_S: TimeInterval = 10
/// ponytail: ceiling on how long a hook-tracked subagent may stay silent and still count as running. A lost
/// or reordered SubagentStop would otherwise keep a session "busy" forever (and the usage fetch running).
/// Upgrade path: pair Start with a liveness probe if a legitimate subagent ever stays silent longer.
let SUBAGENT_HOOK_MAX_S: TimeInterval = 15 * 60
let TAIL_BYTES = 256 * 1024
let HEAD_BYTES = 64 * 1024

// MARK: - Shell + filesystem helpers (all pure / stateless)

func runCmd(_ path: String, _ args: [String]) -> String {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: path)
    p.arguments = args
    let out = Pipe()
    p.standardOutput = out
    p.standardError = Pipe()
    do { try p.run() } catch { return "" }
    let data = out.fileHandleForReading.readDataToEndOfFile()
    p.waitUntilExit()
    return String(data: data, encoding: .utf8) ?? ""
}

/// A single `lsof` to resolve one pid's cwd (the slow call). "" if it has no cwd line yet.
func lsofCwd(_ pid: String) -> String {
    let lsof = runCmd("/usr/sbin/lsof", ["-a", "-p", pid, "-d", "cwd", "-Fn"])
    for line in lsof.split(whereSeparator: \.isNewline) where line.hasPrefix("n") {
        return String(line.dropFirst())
    }
    return ""
}

/// FALLBACK ONLY (see `liveness`): used when Claude Code has no session registry directory.
/// repo cwd -> count of live interactive `claude` processes (absolute tool paths: .app PATH lacks /usr/sbin).
///
/// `pgrep` is cheap and runs every tick of the fallback; the per-pid `lsof` (the slow call) runs ONLY for pids we
/// haven't resolved yet — a process's cwd is fixed for its lifetime, so the result is cached and dead
/// pids are pruned each tick. Empty results aren't cached, so a pid whose cwd isn't readable yet
/// (just-spawned, between stat/open) is retried next tick instead of stuck blank.
func liveRepos(cache: CollectorCache) -> [String: Int] {
    var out: [String: Int] = [:]
    let pgrep = runCmd("/usr/bin/pgrep", ["-f", "native-binary/claude.*stream-json"])
    let pids = pgrep.split(whereSeparator: \.isNewline).map(String.init)
    cache.pidCwd = cache.pidCwd.filter { Set(pids).contains($0.key) }   // prune exited processes
    for pid in pids {
        let cwd: String
        if let cached = cache.pidCwd[pid] {
            cwd = cached
        } else {
            cwd = lsofCwd(pid)
            if !cwd.isEmpty { cache.pidCwd[pid] = cwd }
        }
        if !cwd.isEmpty { out[cwd, default: 0] += 1 }
    }
    return out
}

/// Mirror Python re.sub(r'[^A-Za-z0-9]','-'): per unicode scalar (not byte), keep ASCII alnum else '-'.
func encodeRepo(_ path: String) -> String {
    var s = ""
    s.reserveCapacity(path.count)
    for scalar in path.unicodeScalars {
        let v = scalar.value
        let alnum = (v >= 48 && v <= 57) || (v >= 65 && v <= 90) || (v >= 97 && v <= 122)
        s.append(alnum ? Character(scalar) : "-")
    }
    return s
}

func mtime(_ path: String) -> Date? {
    (try? FileManager.default.attributesOfItem(atPath: path))?[.modificationDate] as? Date
}

func fileSize(_ path: String) -> Int {
    ((try? FileManager.default.attributesOfItem(atPath: path))?[.size] as? Int) ?? 0
}

// MARK: - JSONL parsing

func parseLines(_ data: Data, dropFirstPartial: Bool) -> [Line] {
    var parts = data.split(separator: UInt8(ascii: "\n"), omittingEmptySubsequences: false)
    if dropFirstPartial, !parts.isEmpty { parts.removeFirst() }
    let dec = JSONDecoder()
    var out: [Line] = []
    for part in parts where !part.isEmpty {
        if let line = try? dec.decode(Line.self, from: Data(part)) { out.append(line) }
    }
    return out
}

/// Last `TAIL_BYTES` of a transcript, parsed (drops the first partial line if we seeked).
func tailObjects(_ path: String) -> [Line] {
    guard let fh = FileHandle(forReadingAtPath: path) else { return [] }
    defer { try? fh.close() }
    let size = (try? fh.seekToEnd()) ?? 0
    var seeked = false
    if size > UInt64(TAIL_BYTES) {
        try? fh.seek(toOffset: size - UInt64(TAIL_BYTES)); seeked = true
    } else {
        try? fh.seek(toOffset: 0)
    }
    let data = (try? fh.readToEnd()) ?? Data()
    return parseLines(data, dropFirstPartial: seeked)
}

/// First line carrying cwd (the literal first line is an "operation" line with no cwd).
func headMeta(_ path: String) -> (cwd: String, branch: String) {
    guard let fh = FileHandle(forReadingAtPath: path) else { return ("", "") }
    defer { try? fh.close() }
    let data = (try? fh.read(upToCount: HEAD_BYTES)) ?? Data()
    for l in parseLines(data, dropFirstPartial: false) where (l.cwd?.isEmpty == false) {
        return (l.cwd ?? "", l.gitBranch ?? "")
    }
    return ("", "")
}

/// cwd/branch live in the transcript head and never change for a given file, so read+parse the 64KB
/// head exactly once per path. Don't cache an empty result: a freshly-created file may not have its
/// first cwd-bearing line written yet, so retry until one appears.
func headMetaCached(_ path: String, cache: CollectorCache) -> (cwd: String, branch: String) {
    if let h = cache.head[path] { return h }
    let h = headMeta(path)
    if !h.cwd.isEmpty { cache.head[path] = h }
    return h
}

// MARK: - Per-session derivations

/// Scan tail backward for the last user|assistant line (transcripts end with pr-link/ai-title/etc.).
///
/// Age (file mtime) is the PRIMARY signal — it's reliable regardless of process detection. `isLive`
/// (a detected `claude` process is driving this exact session) is used only as a POSITIVE upgrade:
/// it promotes a quiet finished turn from "ended" to "waiting prompt". It never forces "ended", so a
/// session that's actively being written is never mislabeled when liveness detection misses its process
/// (observed on the `pgrep` fallback, which misses some live VS Code `claude` processes). The old code returned "waiting
/// prompt" for ANY `end_turn` at any age, so a session that finished 15 min ago looked like a live
/// agent awaiting input - the stale-card bug. `registryIdle` (the session registry says idle) ends an
/// `end_turn` at once instead of after the LIVE_FILE_S quiet window.
func deriveState(lastType: String?, lastStop: String?, asksUser: Bool, age: TimeInterval, isLive: Bool,
                 registryIdle: Bool = false) -> (Dot, String) {
    // No conversational line yet (freshly created / mid-first-write) -> not "running".
    guard let t = lastType else { return (.idle, "idle") }
    let stop = lastStop
    // An interactive prompt (AskUserQuestion / plan approval) is a tool_use that stays pending until
    // the user answers — on disk it's indistinguishable from a running tool, but it's actually waiting
    // for the user. True at any age (the question may have been posed this second or minutes ago).
    if t == "assistant", stop == "tool_use", asksUser { return (.waiting, "waiting prompt") }
    // Claude Code writes registry status idle right after the turn's Stop hooks finish, so the turn
    // is over now. Without it, the LIVE_FILE_S quiet window below has to stand in for that signal.
    if registryIdle, t == "assistant", stop == "end_turn" { return (.waiting, "waiting prompt") }
    if age < LIVE_FILE_S {                                  // written this second -> actively running
        if t == "assistant", stop == "tool_use" { return (.runningTool, "running tool") }
        if t == "user" { return (.runningModel, "running model") }
        return (.runningModel, "running")
    }
    if age < 60 {                                           // brief gap mid-turn / just finished
        if t == "assistant", stop == "tool_use" { return (.runningTool, "running tool") }
        if t == "assistant", stop == "end_turn" { return (.waiting, "waiting prompt") }
        return (.runningModel, "running model")
    }
    // Quiet for >60s. With a live process attached the agent is genuinely running/waiting/idle; with
    // none the session has ended (and ages out of the grace window shortly after).
    guard isLive else { return (.ended, "ended") }
    // A still-unanswered tool_use means a long-running tool is in flight (a subagent or long bash can
    // easily exceed 60s while the main transcript stays untouched) — not idle. The tool_result hasn't
    // landed yet; once it does the last line becomes a `user` line and this no longer matches.
    if t == "assistant", stop == "tool_use" { return (.runningTool, "running tool") }
    if t == "assistant", stop == "end_turn" { return (.waiting, "waiting prompt") }
    return (.idle, "idle")
}

/// Context window for a model id. The transcript records neither the window size nor a 1M marker:
/// the API model field is bare ("claude-opus-4-8") — the "[1m]" suffix lives only in Claude Code's
/// display id, never on disk. Modern Opus 4.x and Sonnet 4.5+ default to a 1M window, so assuming
/// 200K mislabels them, peaking at a false 90-100% across the 180K-200K band (observed: opus-4-7 and
/// opus-4-8 sessions routinely reach 500K-700K of live context). Map by family; keep the
/// observed-context floor (ctx>200k ⇒ at least 1M) so any 1M model we don't list still self-corrects
/// once it crosses 200K.
func contextWindow(model: String, ctx: Int) -> Int {
    let oneMillion = model.contains("opus-4")        // opus 4.x (4-6/4-7/4-8 verified, forward-match)
        || model.contains("sonnet-4-5")
        || model.contains("sonnet-4-6")
        // Every Claude 5 model has a 1M window: opus-5, opus-5-5, sonnet-5-5, haiku-5-5, fable-5-2, ...
        // "-5" right after the family name, so opus-4-5 / sonnet-4-5 don't match here.
        || model.range(of: #"(opus|sonnet|haiku|fable|mythos)-5"#, options: .regularExpression) != nil
    return (oneMillion || ctx > 200_000) ? 1_000_000 : 200_000
}

func deriveContext(_ lines: [Line]) -> (ctx: Int, limit: Int, model: String) {
    // A compaction newer than the last real usage line shrinks the context; usage only catches up
    // on the next turn, so the boundary's postTokens is the better ring value until then.
    var postTokens: Int?
    for l in lines.reversed() {
        if l.subtype == "compact_boundary" {
            if postTokens == nil { postTokens = l.compactMetadata?.postTokens }
            continue
        }
        // Skip API-error placeholders: their zero usage and model "<synthetic>" would drop the ring
        // to 0% and mislabel the model.
        guard let msg = l.message, !msg.isSynthetic, let u = msg.usage else { continue }
        let used = (u.input_tokens ?? 0) + (u.cache_read_input_tokens ?? 0) + (u.cache_creation_input_tokens ?? 0)
        let model = msg.model ?? "?"
        // Window comes from the pre-compaction usage so the 1M floor (ctx > 200k) survives a compact.
        return (postTokens ?? used, contextWindow(model: model, ctx: used), model)
    }
    return (postTokens ?? 0, 200_000, "?")
}

/// Union of hook-tracked ids and recently written files, never a switch: after an app restart or a lost
/// Start the hook set is empty and the file rule must still work. `files` is agent_id -> transcript mtime.
/// Total is never below running (a hook id may have no top-level file yet, or be a workflow agent).
func countSubagents(files: [String: Date], hookAgents: [String: Date], now: Date) -> (total: Int, running: Int) {
    let fresh = files.filter { now.timeIntervalSince($0.value) < SUBAGENT_LIVE_S }.keys
    let hooked = hookAgents.filter { now.timeIntervalSince(max($0.value, files[$0.key] ?? $0.value)) < SUBAGENT_HOOK_MAX_S }.keys
    let running = Set(fresh).union(hooked)
    return (running.union(files.keys).count, running.count)
}

func deriveSubagents(_ sessionFile: String, hookAgents: [String: Date] = [:], now: Date = Date()) -> (total: Int, running: Int) {
    let url = URL(fileURLWithPath: sessionFile)
    let stem = url.deletingPathExtension().lastPathComponent
    let dir = url.deletingLastPathComponent().appendingPathComponent(stem).appendingPathComponent("subagents")
    let listed = (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? []
    var files: [String: Date] = [:]
    for u in listed where u.pathExtension == "jsonl" {
        var id = u.deletingPathExtension().lastPathComponent
        if id.hasPrefix("agent-") { id.removeFirst(6) }
        files[id] = mtime(u.path) ?? .distantPast
    }
    return countSubagents(files: files, hookAgents: hookAgents, now: now)
}

/// FALLBACK ONLY (see `liveness`): the process scan knows which repos have a live agent but not which
/// session each one drives, so it approximates with the newest `.jsonl` per live repo. With several
/// sessions open in one repo only the newest counts as live - the registry path has no such limit.
func liveSessionFiles(live: [String: Int]) -> Set<String> {
    let fm = FileManager.default
    var files = Set<String>()
    for repo in live.keys {
        let dir = PROJ.appendingPathComponent(encodeRepo(repo))
        guard let sessions = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) else { continue }
        let jsonls = sessions.filter { $0.pathExtension == "jsonl" }
        if let newest = jsonls.max(by: { (mtime($0.path) ?? .distantPast) < (mtime($1.path) ?? .distantPast) }) {
            files.insert(newest.path)
        }
    }
    return files
}

/// Which sessions are live right now: the transcript each one drives, and a per-cwd session count.
struct Liveness {
    let files: Set<String>
    let repos: [String: Int]
    /// True when the registry named this exact session; false when the process scan guessed the
    /// newest transcript per repo.
    let confirmed: Bool
    /// Transcripts whose registry entry reports idle.
    let idle: Set<String>
}

/// The session registry is the source of liveness: one entry per running session, keyed by session id,
/// so several sessions in one repo are each live (the process scan could only bless the newest
/// transcript per repo) and terminal sessions count too. An existing registry directory is
/// authoritative, so an empty one means nothing is live and there is no `pgrep`/`lsof`; only a missing
/// directory (older Claude Code) falls back to the process scan, and the accepted cost is that a stale
/// directory next to an older Claude Code that does not write it shows its sessions ended after 60s quiet.
func liveness(cache: CollectorCache, dir: URL = SESSIONS_DIR,
              scan: (CollectorCache) -> [String: Int] = liveRepos) -> Liveness {
    guard FileManager.default.fileExists(atPath: dir.path) else {
        let repos = scan(cache)
        return Liveness(files: liveSessionFiles(live: repos), repos: repos, confirmed: false, idle: [])
    }
    let entries = readRegistry(dir: dir).filter { isLiveEntry($0) }
    var files = Set<String>()
    var repos: [String: Int] = [:]
    var idle = Set<String>()
    for e in entries {
        repos[e.cwd, default: 0] += 1
        if let path = transcriptPath(for: e) {
            files.insert(path)
            // shell = idle while a background Bash task runs, so the turn is over just like idle.
            // busy (loading or background agents) and waiting (a dialog is up) get no shortcut.
            if e.status == "idle" || e.status == "shell" { idle.insert(path) }
        }
    }
    return Liveness(files: files, repos: repos, confirmed: true, idle: idle)
}

/// Every PROJ/*/*.jsonl touched < RECENT_WINDOW (grace), plus every live session's transcript (always),
/// plus any hook-seeded transcript paths (a brand-new session emits SessionStart before its file ages in).
func candidateFiles(active: Set<String>, extra: Set<String> = []) -> Set<String> {
    let fm = FileManager.default
    let now = Date()
    var files = Set<String>()

    if let dirs = try? fm.contentsOfDirectory(at: PROJ, includingPropertiesForKeys: [.isDirectoryKey]) {
        for dir in dirs {
            let isDir = (try? dir.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory ?? false
            guard isDir else { continue }
            guard let sessions = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) else { continue }
            for f in sessions where f.pathExtension == "jsonl" {
                if let m = mtime(f.path), now.timeIntervalSince(m) < RECENT_WINDOW { files.insert(f.path) }
            }
        }
    }
    return files.union(active).union(extra.filter { p in
        (mtime(p).map { now.timeIntervalSince($0) < RECENT_WINDOW }) ?? false
    })
}

// MARK: - Cross-tick caches (actor-owned; bound the per-tick cost)

/// The expensive file-derived fields for one session, keyed by (mtime, size). Holds NO time-dependent
/// value (age/state/liveness are recomputed cheaply each tick) — only what the file bytes determine.
/// Tools that pause for the user: their `tool_use` stays pending (no tool_result) until the user
/// answers, so on disk they look identical to a running tool but are actually "waiting prompt".
let USER_PROMPT_TOOLS: Set<String> = ["AskUserQuestion", "ExitPlanMode"]

/// When a transcript ends in lines without a timestamp, the time of the newest line that has one.
/// Claude Code appends untimestamped bookkeeping (last-prompt, cost-state, bridge-session) to a
/// finished transcript, sometimes minutes or hours after its last turn. Each append bumps the mtime,
/// which made a long-finished session look like it was running for a few seconds and then fire a
/// false "finished" alert. `queue-operation` lines (enqueue/dequeue of a background-task notification)
/// are timestamped but are not activity either, so they count as bookkeeping too. Nil when the last line has a timestamp (mtime is right) or no line in the
/// tail has one (nothing better than mtime).
func lastStamp(_ lines: [Line]) -> Date? {
    func bookkeeping(_ l: Line) -> Bool { l.timestamp == nil || l.type == "queue-operation" }
    guard let last = lines.last, bookkeeping(last) else { return nil }
    guard let ts = lines.last(where: { !bookkeeping($0) })?.timestamp else { return nil }
    return parseStamp(ts)
}

func parseStamp(_ ts: String) -> Date? {
    try? Date(ts, strategy: .iso8601.year().month().day().time(includingFractionalSeconds: true))
}

/// `yyyy-MM-dd` in the given calendar's zone, so a day is the user's local day. Always Gregorian:
/// the region's calendar (Japanese, Buddhist) would otherwise change the year.
func dayKey(_ date: Date, _ calendar: Calendar) -> String {
    var g = Calendar(identifier: .gregorian)
    g.timeZone = calendar.timeZone
    let c = g.dateComponents([.year, .month, .day], from: date)
    return String(format: "%04d-%02d-%02d", c.year ?? 0, c.month ?? 0, c.day ?? 0)
}

struct ParsedSession {
    let mtime: Date
    let size: Int
    let lastType: String?    // type of the last user|assistant line (for deriveState)
    let lastStop: String?    // its stop_reason
    let asksUser: Bool       // last line is a pending question/plan-approval tool -> awaiting the user
    let ctx: Int
    let ctxLimit: Int
    let ctxModel: String
    let title: String        // Claude's auto chat title (from the last `ai-title` line), "" if none
    let stampedAt: Date?     // see lastStamp: set only when the tail ends in untimestamped lines
}

/// Reused across refreshes inside the Collector actor so each tick only does work the filesystem
/// actually changed: head meta read once per path, parsed tail re-read only on mtime/size change,
/// pid->cwd `lsof` only for new processes (process-scan fallback only).
final class CollectorCache {
    var pidCwd: [String: String] = [:]                          // pid -> cwd (stable for process life)
    var head: [String: (cwd: String, branch: String)] = [:]     // path -> immutable head meta
    var parsed: [String: ParsedSession] = [:]                   // path -> content-derived fields
}

/// Tail-derived fields for a session, served from cache unless the file's mtime+size changed (the
/// quiet-grace-window steady state, where nothing is appended, costs zero reads here).
func parseSession(_ path: String, mtime m: Date, size: Int, cache: CollectorCache) -> ParsedSession {
    if let p = cache.parsed[path], p.size == size, p.mtime == m { return p }
    let lines = tailObjects(path)
    let lastConv = lines.last { $0.type == "user" || $0.type == "assistant" }
    let asksUser = lastConv?.message?.content?.contains {
        $0.type == "tool_use" && USER_PROMPT_TOOLS.contains($0.name ?? "")
    } ?? false
    let (ctx, limit, model) = deriveContext(lines)
    let title = lines.last { $0.type == "ai-title" }?.aiTitle ?? ""
    let p = ParsedSession(mtime: m, size: size,
                          lastType: lastConv?.type, lastStop: lastConv?.message?.stop_reason,
                          asksUser: asksUser,
                          ctx: ctx, ctxLimit: limit, ctxModel: model, title: title,
                          stampedAt: lastStamp(lines))
    cache.parsed[path] = p
    return p
}

// MARK: - Snapshot assembly (the single source of truth)

func buildSnapshot(parser: TranscriptParser, cache: CollectorCache,
                   hooks: [String: HookStatus] = [:], hookFiles: Set<String> = []) -> Snapshot {
    let liveNow = liveness(cache: cache)
    let live = liveNow.repos
    let activeFiles = liveNow.files                  // the exact transcript each live session is driving
    let now = Date()
    var blocks: [Block] = []
    var anyHookDriven = false
    let candidates = candidateFiles(active: activeFiles, extra: hookFiles)

    for f in candidates {
        guard let m = mtime(f) else { continue }
        let ps = parseSession(f, mtime: m, size: fileSize(f), cache: cache)
        // A bookkeeping append is not activity: date it from the last real line instead (lastStamp).
        let lastActive = ps.stampedAt.map { min($0, m) } ?? m
        let age = now.timeIntervalSince(lastActive)
        let (headCwd, branch) = headMetaCached(f, cache: cache)
        let sessionId = URL(fileURLWithPath: f).deletingPathExtension().lastPathComponent
        let heuristicIsLive = activeFiles.contains(f)
        // Subagents run inside the parent process: a session that is no longer live (killed, SessionEnd lost)
        // has none, so its hook-tracked ids must not keep it "busy" while the ended card lingers. The registry
        // lists idle-at-prompt sessions too (the background-subagent case); on the process-scan fallback only the
        // newest transcript per repo is live, so other sessions there keep the plain 10s file rule.
        let (subsTotal, subsRunning) = deriveSubagents(f, hookAgents: heuristicIsLive ? hooks[sessionId]?.subagents ?? [:] : [:], now: now)
        let e = parser.effort(path: f)

        let dirName = URL(fileURLWithPath: f).deletingLastPathComponent().lastPathComponent
        let liveMatch = live.first { encodeRepo($0.key) == dirName }
        let cwd = headCwd.isEmpty ? (liveMatch?.key ?? "") : headCwd
        let repo = cwd.isEmpty ? dirName : URL(fileURLWithPath: cwd).lastPathComponent

        let heuristic = deriveState(lastType: ps.lastType, lastStop: ps.lastStop, asksUser: ps.asksUser, age: age, isLive: heuristicIsLive,
                                    registryIdle: liveNow.idle.contains(f))
        let resolved = resolveState(heuristic: (heuristic.0, heuristic.1), isLive: heuristicIsLive,
                                    liveConfirmed: liveNow.confirmed && heuristicIsLive,
                                    hook: hooks[sessionId], transcriptMtime: lastActive, now: now)
        if resolved.usedHook { anyHookDriven = true }

        blocks.append(Block(
            sessionId: sessionId,
            repo: repo, title: ps.title, cwd: cwd, branch: branch, age: Int(age),
            dot: resolved.dot, state: resolved.state,
            ctx: ps.ctx, ctxLimit: ps.ctxLimit, ctxPct: ps.ctxLimit > 0 ? Double(ps.ctx) / Double(ps.ctxLimit) * 100 : 0,
            model: ps.ctxModel == "?" ? e.model : ps.ctxModel,
            inTok: e.inTok, outTok: e.outTok, cw: e.cw, cr: e.cr, cost: e.cost, estimated: e.estimated,
            turns: e.turns, tools: e.tools,
            subsTotal: subsTotal, subsRunning: subsRunning,
            live: resolved.live, pids: liveMatch?.value ?? 0))
    }

    cache.parsed = cache.parsed.filter { candidates.contains($0.key) }   // drop sessions out of the window
    parser.prune(keep: candidates)

    blocks.sort { (($0.live ? 0 : 1), $0.age) < (($1.live ? 0 : 1), $1.age) }

    return Snapshot(
        blocks: blocks,
        running: blocks.filter { $0.dot.isRunning }.count,
        subsRunning: blocks.reduce(0) { $0 + $1.subsRunning },
        totalIn: blocks.reduce(0) { $0 + $1.inTok },
        totalOut: blocks.reduce(0) { $0 + $1.outTok },
        totalCw: blocks.reduce(0) { $0 + $1.cw },
        totalCr: blocks.reduce(0) { $0 + $1.cr },
        totalCost: blocks.reduce(0) { $0 + $1.cost },
        costEstimated: blocks.contains { $0.estimated },
        hookDriven: anyHookDriven)
}

/// One-shot (headless --dump): fresh caches, full parse once.
func buildSnapshot() -> Snapshot { buildSnapshot(parser: TranscriptParser(), cache: CollectorCache()) }

/// GUI path: persistent caches live inside the actor, so each refresh only re-reads files that
/// changed and, on the process-scan fallback, only `lsof`s newly-seen pids (effort stays O(appended bytes)). Hook state also lives
/// here so all state funnels through one actor (no extra locking).
actor Collector {
    private let parser = TranscriptParser()
    private let cache = CollectorCache()
    private var hooks: [String: HookStatus] = [:]
    private var hookFiles: Set<String> = []

    func snapshot() -> Snapshot { buildSnapshot(parser: parser, cache: cache, hooks: hooks, hookFiles: hookFiles) }

    /// Fold one hook event into per-session state, seed its transcript as a candidate, and rebuild.
    /// Prune AFTER building: a session that still has a card keeps its hook state however long it has
    /// been silent (an unanswered permission prompt emits nothing while it waits), so only sessions that
    /// have already dropped off age out. Bounded by the card count plus one window of new arrivals.
    func ingest(_ e: HookEvent) -> Snapshot {
        if let s = applyHookEvent(hooks[e.session_id], e, at: Date()) { hooks[e.session_id] = s }
        if let tp = e.transcript_path { hookFiles.insert(tp) }
        let snap = buildSnapshot(parser: parser, cache: cache, hooks: hooks, hookFiles: hookFiles)
        let cutoff = Date().addingTimeInterval(-RECENT_WINDOW)
        let onCard = Set(snap.blocks.map(\.sessionId))
        hooks = hooks.filter { onCard.contains($0.key) || $0.value.at > cutoff }
        hookFiles = hookFiles.filter { (mtime($0).map { $0 > cutoff }) ?? false }
        return snap
    }
}

// MARK: - Formatting (shared by --dump and the UI)

func human(_ n: Int) -> String {
    if n >= 1_000_000 { return String(format: "%.1fM", Double(n) / 1_000_000) }
    if n >= 1_000 { return String(format: "%.0fk", Double(n) / 1_000) }
    return String(n)
}

func usd(_ v: Double, estimated: Bool) -> String { (estimated ? "~" : "") + String(format: "$%.2f", v) }

func ageStr(_ s: Int) -> String {
    if s < 60 { return "\(s)s ago" }
    if s < 3600 { return "\(s / 60)m ago" }
    return "\(s / 3600)h ago"
}
