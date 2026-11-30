import AppKit
import Foundation

// @main lives here (NOT in a file named main.swift, and NOT on the SwiftUI App struct).
@main
struct Entry {
    static func main() {
        if let i = CommandLine.arguments.firstIndex(of: "--emit"), i + 1 < CommandLine.arguments.count {
            let event = CommandLine.arguments[i + 1]
            let sid = (i + 2 < CommandLine.arguments.count) ? CommandLine.arguments[i + 2] : "debug-session"
            emitDebug(event: event, sessionId: sid)
            return
        }
        if CommandLine.arguments.contains("--dump") {
            runDump()                                         // headless data-layer test, no GUI
            return
        }
        if CommandLine.arguments.contains("--stats") {
            runStats()                                        // headless 7-day totals, never writes the file
            return
        }
        if CommandLine.arguments.contains("--selfcheck") {
            runSelfCheck()                                    // headless resolveState assertions, no GUI
            return
        }
        NSApplication.shared.setActivationPolicy(.accessory)  // suppress Dock flash before the App launches
        ClaudeVitalsApp.main()                                // App protocol's static main()
    }

    static func runDump() {
        let snap = buildSnapshot()
        print("running=\(snap.running)  subagents_running=\(snap.subsRunning)  blocks=\(snap.blocks.count)\n")
        for b in snap.blocks {
            let repo = b.repo.padding(toLength: 28, withPad: " ", startingAt: 0)
            let state = b.state.padding(toLength: 14, withPad: " ", startingAt: 0)
            print("\(b.dot.glyph) \(repo) \(state) "
                + "ctx \(String(format: "%5.1f", b.ctxPct))%  "
                + "\(human(b.inTok + b.outTok)) tok  \(usd(b.cost, estimated: b.estimated))  "
                + "\(b.turns)t/\(b.tools)tools  sub \(b.subsRunning)/\(b.subsTotal)  "
                + "\(b.branch)  \(b.age)s"
                + (b.title.isEmpty ? "" : "  \"\(b.title)\""))
        }
        if let u = RateLimitFetcher.fetchSync() {
            let f = u.fiveH.map { String(format: "%.0f%%", $0) } ?? "-"
            let w = u.sevenD.map { String(format: "%.0f%%", $0) } ?? "-"
            print("\nusage (live)  5h=\(f) (resets \(resetIn(u.fiveHReset) ?? "?"))  "
                + "7d=\(w) (resets \(resetIn(u.sevenDReset) ?? "?"))  status=\(u.status ?? "?")")
        } else {
            print("\nusage  (unavailable - token/network)")
        }
    }

    static func runStats() {
        guard let w = refreshStats(parser: TranscriptParser(), root: PROJ, file: STATS_FILE, now: Date(), write: false) else { return }
        func line(_ label: String, _ t: DayTotals) -> String {
            "\(label)  \(human(t.inTok + t.outTok)) tok  \(usd(t.cost, estimated: t.estimated))"
                + "  cache written \(human(t.cw)) read \(human(t.cr))"
        }
        for d in w.days { print(line(d.key, d.totals)) }
        print(line("last 7 days", w.total) + (w.complete ? "" : "  scan incomplete"))
    }

    /// resolveState is a pure function and --dump never carries hook state, so nothing else exercises
    /// the hook-merge logic on this machine; XCTest needs Xcode, which isn't installed here.
    static func runSelfCheck() {
        let now = Date(timeIntervalSince1970: 2_000_000)
        let heuristic: (dot: Dot, state: String) = (.runningTool, "running tool")
        func check(_ name: String, _ cond: Bool) {
            guard cond else { print("FAIL \(name)"); exit(1) }
            print("ok \(name)")
        }
        func hook(_ dot: Dot, _ state: String, at: TimeInterval, alive: Bool = true) -> HookStatus {
            HookStatus(dot: dot, state: state, toolName: nil, alive: alive, at: now.addingTimeInterval(at))
        }

        let r1 = resolveState(heuristic: heuristic, isLive: true, liveConfirmed: false, hook: nil, transcriptMtime: now, now: now)
        check("noHookFallsBackToHeuristic", r1.dot == .runningTool && r1.state == "running tool" && r1.live && !r1.usedHook)

        let r2 = resolveState(heuristic: heuristic, isLive: true, liveConfirmed: false, hook: hook(.waitingPermission, "needs permission", at: -2), transcriptMtime: now, now: now)
        check("freshHookWins", r2.dot == .waitingPermission && r2.usedHook)

        let staleHook = hook(.waitingPermission, "needs permission", at: -(HOOK_FRESH_S + 1))
        let r3 = resolveState(heuristic: heuristic, isLive: true, liveConfirmed: false, hook: staleHook, transcriptMtime: now.addingTimeInterval(-(HOOK_FRESH_S + 1)), now: now)
        check("staleHookIgnoredWhenLivenessUnconfirmed", r3.dot == .runningTool && !r3.usedHook)

        let permHook = hook(.waitingPermission, "needs permission", at: -120)
        let r4 = resolveState(heuristic: heuristic, isLive: true, liveConfirmed: true, hook: permHook, transcriptMtime: now.addingTimeInterval(-120), now: now)
        check("stalePermissionSurvivesWhileLivenessConfirmed", r4.dot == .waitingPermission && r4.usedHook)

        // Supersession only applies to a supersedable state; a local heuristic distinct from the hook's
        // dot keeps the assertion from passing for the wrong reason.
        let toolHook = hook(.runningTool, "running Bash", at: -120)
        let r5 = resolveState(heuristic: (.waiting, "waiting prompt"), isLive: true, liveConfirmed: true, hook: toolHook, transcriptMtime: now.addingTimeInterval(-1), now: now)
        check("hookSupersededWhenTranscriptAdvancesPastWindow", r5.dot == .waiting && !r5.usedHook)

        // A pending permission prompt is exempt from supersession: a sibling tool_result landing
        // while the user decides must not revoke the badge.
        let r6 = resolveState(heuristic: heuristic, isLive: true, liveConfirmed: true, hook: permHook, transcriptMtime: now.addingTimeInterval(-1), now: now)
        check("supersededExemptForPendingPermission", r6.dot == .waitingPermission && r6.usedHook)

        // Pins the strict `>` threshold: exactly HOOK_FRESH_S past the hook is NOT yet superseded.
        let r7 = resolveState(heuristic: heuristic, isLive: true, liveConfirmed: true, hook: toolHook, transcriptMtime: now.addingTimeInterval(-120 + HOOK_FRESH_S), now: now)
        check("notSupersededAtExactBoundary", r7.dot == .runningTool && r7.state == "running Bash" && r7.usedHook)

        let r8 = resolveState(heuristic: heuristic, isLive: true, liveConfirmed: false, hook: hook(.ended, "ended", at: 0, alive: false), transcriptMtime: now, now: now)
        check("hookLivenessOverridesProcessLiveness", r8.dot == .ended && r8.usedHook && !r8.live)

        // Newer hook events: decoding and state mapping.
        func dec(_ json: String) -> HookEvent? { try? JSONDecoder().decode(HookEvent.self, from: Data(json.utf8)) }
        func st(_ d: Dot) -> HookStatus { HookStatus(dot: d, state: "x", toolName: "T", alive: true, at: now) }
        func dot(_ d: Dot, _ e: HookEvent) -> Dot? { applyHookEvent(st(d), e, at: now)?.dot }

        let nf = dec(#"{"hook_event_name":"StopFailure","session_id":"s","error":"rate_limit","agent_type":"general-purpose","permission_mode":"auto","effort":{"level":"high"},"source":"startup","trigger":"auto","notification_type":"idle_prompt","agent_id":"a1"}"#)
        check("decodesNewFields", nf?.error == "rate_limit" && nf?.effortLevel == "high" && nf?.permission_mode == "auto"
              && nf?.agent_type == "general-purpose" && nf?.agent_id == "a1" && nf?.source == "startup"
              && nf?.trigger == "auto" && nf?.notification_type == "idle_prompt")
        let old = dec(#"{"hook_event_name":"Stop","session_id":"s"}"#)
        check("oldPayloadDecodes", old != nil && old?.source == nil && old?.trigger == nil && old?.error == nil
              && old?.notification_type == nil && old?.agent_id == nil && old?.agent_type == nil
              && old?.permission_mode == nil && old?.effortLevel == nil)
        let odd = dec(#"{"hook_event_name":"StopFailure","session_id":"s","effort":"high","error":{"type":"x"}}"#)
        check("oddFieldShapesStillDecode", odd != nil && odd?.effortLevel == nil && odd?.error == nil
              && odd.flatMap { applyHookEvent(st(.runningModel), $0, at: now)?.state } == "failed: unknown")

        let sf = applyHookEvent(st(.runningModel), HookEvent(event: "StopFailure", session_id: "s", error: "rate_limit"), at: now)
        check("stopFailureGoesFailed", sf?.dot == .failed && sf?.state == "failed: rate limit" && sf?.toolName == nil)
        check("subagentStopFailureIgnored", dot(.runningModel, HookEvent(event: "StopFailure", session_id: "s", error: "rate_limit", agent_id: "a1")) == .runningModel)
        check("sessionStartCompactKeepsState", dot(.runningModel, HookEvent(event: "SessionStart", session_id: "s", source: "compact")) == .runningModel)
        check("sessionStartStartupGoesWaiting", dot(.runningModel, HookEvent(event: "SessionStart", session_id: "s", source: "startup")) == .waiting)
        check("sessionStartWithoutSourceGoesWaiting", dot(.runningModel, HookEvent(event: "SessionStart", session_id: "s")) == .waiting)
        let pc = applyHookEvent(st(.runningTool), HookEvent(event: "PreCompact", session_id: "s", trigger: "auto"), at: now)
        check("autoPreCompactWhileRunning", pc?.dot == .compacting && pc?.state == "compacting")
        check("autoPreCompactWhileWaitingIgnored", dot(.waiting, HookEvent(event: "PreCompact", session_id: "s", trigger: "auto")) == .waiting)
        check("manualPreCompactFromWaiting", dot(.waiting, HookEvent(event: "PreCompact", session_id: "s", trigger: "manual")) == .compacting)
        check("postCompactAutoResumesRunning", dot(.compacting, HookEvent(event: "PostCompact", session_id: "s", trigger: "auto")) == .runningModel)
        check("postCompactManualGoesWaiting", dot(.compacting, HookEvent(event: "PostCompact", session_id: "s", trigger: "manual")) == .waiting)
        check("latePostCompactIgnored", dot(.runningModel, HookEvent(event: "PostCompact", session_id: "s", trigger: "manual")) == .runningModel)
        check("toolFailureAndDenialGoRunningModel",
              dot(.runningTool, HookEvent(event: "PostToolUseFailure", session_id: "s")) == .runningModel
              && dot(.waitingPermission, HookEvent(event: "PermissionDenied", session_id: "s")) == .runningModel)
        check("interruptedToolGoesWaiting",
              dot(.runningTool, HookEvent(event: "PostToolUseFailure", session_id: "s", is_interrupt: true)) == .waiting
              && dot(.runningTool, HookEvent(event: "PostToolUseFailure", session_id: "s", is_interrupt: false)) == .runningModel
              && dec(#"{"hook_event_name":"PostToolUseFailure","session_id":"s","is_interrupt":true}"#)?.is_interrupt == true)
        let idleN = HookEvent(event: "Notification", session_id: "s", notification_type: "idle_prompt")
        check("idlePromptOnlyWhileRunning", dot(.runningTool, idleN) == .waiting && dot(.failed, idleN) == .failed)
        let permN = HookEvent(event: "Notification", session_id: "s", notification_type: "permission_prompt")
        let pn = applyHookEvent(st(.runningTool), permN, at: now)
        check("permissionPromptOnlyWhileRunning", pn?.dot == .waitingPermission && pn?.state == "needs permission" && dot(.waiting, permN) == .waiting)
        let plainN = HookEvent(event: "Notification", session_id: "s")
        check("untypedNotificationStillNoop", dot(.runningTool, plainN) == .runningTool && applyHookEvent(nil, plainN, at: now) == nil)

        // failed is sticky while liveness is confirmed, and alerts.
        let failedHook = hook(.failed, "failed", at: -120)
        let rf1 = resolveState(heuristic: (.idle, "idle"), isLive: true, liveConfirmed: true, hook: failedHook, transcriptMtime: now.addingTimeInterval(-1), now: now)
        check("failedSurvivesSupersessionWhileLivenessConfirmed", rf1.dot == .failed && rf1.usedHook)
        let rf2 = resolveState(heuristic: (.idle, "idle"), isLive: true, liveConfirmed: false, hook: failedHook, transcriptMtime: now.addingTimeInterval(-1), now: now)
        check("failedFallsBackWhenLivenessUnconfirmed", rf2.dot == .idle && !rf2.usedHook)
        func card(_ d: Dot) -> Block {
            Block(sessionId: "a", repo: "repo-a", title: "", cwd: "", branch: "", age: 0, dot: d, state: "",
                  ctx: 0, ctxLimit: 200_000, ctxPct: 0, model: "?", inTok: 0, outTok: 0, cw: 0, cr: 0,
                  cost: 0, estimated: false, turns: 0, tools: 0, subsTotal: 0, subsRunning: 0, live: true, pids: 1)
        }
        var t1 = TransitionTracker()
        _ = t1.update([card(.runningModel)])
        check("runningToFailedAlertsFailed", t1.update([card(.failed)]) == [Alert(repo: "repo-a", kind: .failed)])
        var t2 = TransitionTracker()
        check("autoCompactionIsSilent", [Dot.runningModel, .compacting, .runningModel].allSatisfy { t2.update([card($0)]).isEmpty })
        var t3 = TransitionTracker()
        _ = t3.update([card(.compacting)])
        check("manualCompactFinishingChimes", t3.update([card(.waiting)]) == [Alert(repo: "repo-a", kind: .finished)])

        // Ring and cost ignore synthetic API-error lines; the ring follows compaction.
        let real = #"{"type":"assistant","message":{"model":"claude-opus-4-8","usage":{"input_tokens":10,"cache_read_input_tokens":300000,"cache_creation_input_tokens":0}}}"#
        let synth = #"{"type":"assistant","isApiErrorMessage":true,"message":{"model":"<synthetic>","stop_reason":"stop_sequence","usage":{"input_tokens":0,"output_tokens":0,"cache_creation_input_tokens":0,"cache_read_input_tokens":0}}}"#
        let boundary = #"{"type":"system","subtype":"compact_boundary","compactMetadata":{"trigger":"manual","preTokens":300010,"postTokens":23336}}"#
        let bareBoundary = #"{"type":"system","subtype":"compact_boundary","compactMetadata":{"trigger":"auto"}}"#
        func ctxOf(_ ls: [String]) -> (ctx: Int, limit: Int, model: String) {
            deriveContext(parseLines(Data(ls.joined(separator: "\n").utf8), dropFirstPartial: false))
        }
        let rs = ctxOf([real, synth])
        check("ringSkipsSyntheticLine", rs.ctx == 300010 && rs.limit == 1_000_000 && rs.model == "claude-opus-4-8")
        let rb = ctxOf([real, boundary])
        check("ringUsesCompactBoundary", rb.ctx == 23336 && rb.limit == 1_000_000 && rb.model == "claude-opus-4-8")
        check("ringIgnoresOlderBoundary", ctxOf([boundary, real]).ctx == 300010)
        check("ringIgnoresBoundaryWithoutPostTokens", ctxOf([real, bareBoundary]).ctx == 300010)
        func effortOf(_ ls: [String], calendar: Calendar = .current) -> Effort {
            let f = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).jsonl")
            try? Data((ls.joined(separator: "\n") + "\n").utf8).write(to: f)
            defer { try? FileManager.default.removeItem(at: f) }
            return TranscriptParser(calendar: calendar).effort(path: f.path)
        }
        let sonnet = #"{"type":"assistant","message":{"model":"claude-sonnet-4-6","stop_reason":"end_turn","usage":{"input_tokens":1000000,"output_tokens":0}}}"#
        let eff = effortOf([sonnet, synth])
        check("costIgnoresSyntheticModel", eff.model == "claude-sonnet-4-6" && abs(eff.cost - 3.0) < 1e-9)
        func m1(_ uuid: String) -> String {
            #"{"type":"assistant","uuid":"\#(uuid)","message":{"id":"m1","model":"claude-opus-5-5","stop_reason":"end_turn","content":[{"type":"tool_use"}],"usage":{"output_tokens":1000000}}}"#
        }
        let m2 = #"{"type":"assistant","message":{"id":"m2","model":"claude-fable-5-2","stop_reason":"end_turn","usage":{"output_tokens":1000000}}}"#
        let once = effortOf([m1("a"), m1("b"), m2, m1("a")])   // two split lines (a tool each), then a replay of the first
        check("effortCountsEachMessageOnce", once.outTok == 2_000_000 && once.turns == 2 && once.tools == 2)
        func near(_ a: Double, _ b: Double) -> Bool { abs(a - b) < 1e-9 }
        check("costPricesEachMessageAtItsModel", near(once.cost, 60) && !once.estimated)      // $20 opus-5-5 + $40 fable-5-2
        let split = #"{"type":"assistant","message":{"id":"c1","model":"claude-opus-5-5","usage":{"cache_creation_input_tokens":2000000,"cache_creation":{"ephemeral_5m_input_tokens":1000000,"ephemeral_1h_input_tokens":1000000}}}}"#
        check("cost1hCacheWritesAt2x", near(effortOf([split]).cost, 13))                       // 1M x $5 + 1M x $8
        let unsplit = #"{"type":"assistant","message":{"id":"c2","model":"claude-opus-5-5","usage":{"cache_creation_input_tokens":2000000}}}"#
        check("costUnsplitCacheWritesAt5m", near(effortOf([unsplit]).cost, 10))
        let unknown = effortOf([#"{"type":"assistant","message":{"id":"u1","model":"claude-sonnet-9","usage":{"input_tokens":1000000}}}"#])
        check("costUnknownModelIsEstimate", unknown.estimated && near(unknown.cost, 4))       // Opus 5.5 rates, flagged
        check("canonicalModelStripsSuffixes", canonicalModel("claude-haiku-4-5-20251001") == "claude-haiku-4-5"
              && canonicalModel("us.anthropic.claude-opus-5-5") == "claude-opus-5-5"
              && canonicalModel("claude-opus-4-5@20251101") == "claude-opus-4-5"
              && canonicalModel("claude-opus-5") == "claude-opus-5")
        func haiku(_ n: Int) -> Double {
            effortOf([#"{"type":"assistant","message":{"id":"h","model":"claude-haiku-5-5","usage":{"input_tokens":\#(n)}}}"#]).cost
        }
        check("costHaikuLongPromptTier", near(haiku(100_000), 0.01) && near(haiku(200_000), 0.10))
        let fast = effortOf([#"{"type":"assistant","message":{"id":"f","model":"claude-opus-5-5","usage":{"output_tokens":1000000,"speed":"fast"}}}"#])
        check("costFastModeDoubles", near(fast.cost, 40))
        let us = effortOf([#"{"type":"assistant","message":{"id":"g","model":"claude-opus-5-5","usage":{"input_tokens":1000000,"inference_geo":"us"}}}"#])
        check("costUsGeoAdds10Pct", near(us.cost, 4.4))
        let oddUsage = effortOf([#"{"type":"assistant","message":{"id":"o","model":"claude-opus-5-5","usage":{"input_tokens":1000000,"speed":1,"cache_creation":"x"}}}"#])
        check("usageToleratesOddShapes", oddUsage.inTok == 1_000_000 && near(oddUsage.cost, 4))

        // 7-day stats: a fixed zone and fixed stamps, so the checks do not depend on this machine.
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(identifier: "Europe/Bratislava")!   // UTC+1 in November: local midnight is 23:00Z
        func usageLine(_ id: String, _ ts: String?, out: Int) -> String {
            let stamp = ts.map { #""timestamp":"\#($0)","# } ?? ""
            return #"{"type":"assistant","uuid":"\#(UUID().uuidString)",\#(stamp)"message":{"id":"\#(id)","model":"claude-opus-5-5","usage":{"output_tokens":\#(out)}}}"#
        }
        check("dayKeyIsLocalDay", dayKey(parseStamp("2026-11-28T22:59:59.000Z")!, cal) == "2026-11-28"
              && dayKey(parseStamp("2026-11-28T23:00:00.000Z")!, cal) == "2026-11-29" && parseStamp("soon") == nil)
        var japanese = Calendar(identifier: .japanese); japanese.timeZone = cal.timeZone     // a non-Gregorian region setting
        check("dayKeyIsGregorian", dayKey(parseStamp("2026-11-28T22:59:59.000Z")!, japanese) == "2026-11-28")
        let midnight = effortOf([usageLine("a", "2026-11-28T22:59:59.000Z", out: 1_000_000),
                                 usageLine("b", "2026-11-28T23:00:00.000Z", out: 2_000_000)], calendar: cal)
        check("daysSplitAtLocalMidnight", midnight.days["2026-11-28"]?.outTok == 1_000_000
              && midnight.days["2026-11-29"]?.outTok == 2_000_000 && near(midnight.days["2026-11-29"]?.cost ?? 0, 40))
        let replayed = effortOf([usageLine("a", "2026-11-27T10:00:00.000Z", out: 1_000_000),
                                 usageLine("a", "2026-11-28T10:00:00.000Z", out: 1_000_000)], calendar: cal)
        check("daysCountIdOnceOnFirstDay", replayed.days.count == 1 && replayed.days["2026-11-27"]?.outTok == 1_000_000)
        let unstamped = effortOf([usageLine("a", nil, out: 1_000_000)], calendar: cal)
        check("daysSkipUnstampedLine", unstamped.outTok == 1_000_000 && unstamped.days.isEmpty)
        let daySum = midnight.days.values.reduce(into: DayTotals()) { $0.add($1) }
        check("daysSumMatchesEffort", daySum.outTok == midnight.outTok && near(daySum.cost, midnight.cost))
        check("readReportsFailure", !TranscriptParser().read(path: "/nonexistent/x.jsonl").ok)
        // Guards any later byte-level skip of non-assistant lines: JSON written with spaces still counts.
        let spaced = #"{"type": "assistant", "timestamp": "2026-11-28T10:00:00.000Z", "message": {"id": "s", "model": "claude-opus-5-5", "usage": {"output_tokens": 1000000}}}"#
        check("spacedJsonStillCounts", effortOf([spaced]).outTok == 1_000_000)

        // Untimestamped bookkeeping appended after a finished turn is not activity.
        func linesOf(_ ls: [String]) -> [Line] { parseLines(Data(ls.joined(separator: "\n").utf8), dropFirstPartial: false) }
        let turnEnd = #"{"type":"assistant","timestamp":"2026-11-15T10:00:00.000Z","message":{"stop_reason":"end_turn"}}"#
        let costState = #"{"type":"cost-state"}"#
        let lastPrompt = #"{"type":"last-prompt"}"#
        check("stampAfterUnstampedTail", lastStamp(linesOf([turnEnd, lastPrompt, costState])) == Date(timeIntervalSince1970: 1_794_736_800))
        check("noStampWhenLastLineStamped", lastStamp(linesOf([costState, turnEnd])) == nil)
        let queueOp = #"{"type":"queue-operation","operation":"enqueue","timestamp":"2026-11-15T11:00:00.000Z"}"#
        check("queueOperationIsBookkeeping", lastStamp(linesOf([turnEnd, costState, queueOp])) == Date(timeIntervalSince1970: 1_794_736_800))
        check("noStampWithoutAnyStamp", lastStamp(linesOf([lastPrompt, costState])) == nil)

        // The watcher fires for a watched dir created after it started (older Claude Code has no
        // sessions dir), and ignores writes elsewhere under the same parent. The temp dir sits under
        // /var, which FSEvents reports as /private/var, so this also pins the path canonicalization.
        let wRoot = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try? FileManager.default.createDirectory(at: wRoot, withIntermediateDirectories: true)
        let wDir = wRoot.appendingPathComponent("sessions")
        let fired = DispatchSemaphore(value: 0)
        let watcher = FileWatcher(dirs: [wDir], latency: 0.1) { fired.signal() }
        watcher.start()
        Thread.sleep(forTimeInterval: 0.5)                  // FSEvents reports only writes after the stream is live
        try? Data("x".utf8).write(to: wRoot.appendingPathComponent("other.json"))
        check("watcherIgnoresSiblings", fired.wait(timeout: .now() + 1.5) == .timedOut)
        try? FileManager.default.createDirectory(at: wDir, withIntermediateDirectories: true)
        try? Data("x".utf8).write(to: wDir.appendingPathComponent("1.json"))
        check("watcherSeesDirCreatedLater", fired.wait(timeout: .now() + 3) == .success)
        watcher.stop()
        try? FileManager.default.removeItem(at: wRoot)

        // Claude Code flips its registry status to idle right after a turn's Stop hooks finish, so an
        // end_turn under idle is finished now, not after LIVE_FILE_S of quiet. Nothing else shortcuts.
        check("registryIdleEndTurnWaitsAtOnce",
              deriveState(lastType: "assistant", lastStop: "end_turn", asksUser: false, age: 0.5, isLive: true, registryIdle: true) == (.waiting, "waiting prompt")
              && deriveState(lastType: "assistant", lastStop: "end_turn", asksUser: false, age: 0.5, isLive: true) == (.runningModel, "running"))
        check("registryIdleDoesNotShortcutToolUse",
              deriveState(lastType: "assistant", lastStop: "tool_use", asksUser: false, age: 0.5, isLive: true, registryIdle: true) == (.runningTool, "running tool"))
        check("registryIdleDoesNotShortcutNewTurn",
              deriveState(lastType: "user", lastStop: nil, asksUser: false, age: 0.5, isLive: true, registryIdle: true) == (.runningModel, "running model"))
        let regDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try? FileManager.default.createDirectory(at: regDir, withIntermediateDirectories: true)
        try? Data(#"{"pid":1,"sessionId":"a","cwd":"/r","status":"idle"}"#.utf8).write(to: regDir.appendingPathComponent("1.json"))
        try? Data(#"{"pid":2,"sessionId":"b","cwd":"/r","status":5}"#.utf8).write(to: regDir.appendingPathComponent("2.json"))
        let regs = readRegistry(dir: regDir).sorted { $0.pid < $1.pid }
        check("registryStatusDecodesTolerantly", regs.map(\.status) == ["idle", nil] && regs.map(\.sessionId) == ["a", "b"])
        try? FileManager.default.removeItem(at: regDir)

        // An existing registry directory is authoritative: empty means nothing is live, so no pgrep.
        // Only a missing directory (older Claude Code) falls back to the process scan.
        let liveDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try? FileManager.default.createDirectory(at: liveDir, withIntermediateDirectories: true)
        var scanned = false
        _ = liveness(cache: CollectorCache(), dir: liveDir) { _ in scanned = true; return [:] }
        check("emptyRegistrySkipsProcessScan", !scanned)
        _ = liveness(cache: CollectorCache(), dir: liveDir.appendingPathComponent("absent")) { _ in scanned = true; return [:] }
        check("missingRegistryFallsBackToProcessScan", scanned)
        try? FileManager.default.removeItem(at: liveDir)

        // Stats file and the refresh rule.
        func tree(_ files: [String: [String]]) -> URL {          // relative path -> lines, under a fresh temp root
            let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            for (rel, lines) in files {
                let f = root.appendingPathComponent(rel)
                try? FileManager.default.createDirectory(at: f.deletingLastPathComponent(), withIntermediateDirectories: true)
                try? Data((lines.joined(separator: "\n") + "\n").utf8).write(to: f)
            }
            return root
        }
        let sroot = tree(["p/s1.jsonl": [usageLine("a", "2026-11-27T10:00:00.000Z", out: 1_000_000)],
                          "p/s1/subagents/agent-1.jsonl": [usageLine("b", "2026-11-28T10:00:00.000Z", out: 2_000_000)],
                          "p/s1/subagents/workflows/wf_1/agent-2.jsonl": [usageLine("c", "2026-11-29T10:00:00.000Z", out: 3_000_000)],
                          "p/notes.txt": ["x"]])
        let sfile = sroot.appendingPathComponent("vitals/stats.json")       // its folder does not exist yet
        let noon = parseStamp("2026-11-29T11:00:00.000Z")!                   // 12:00 local on the 29th
        let fm = FileManager.default
        func week(root: URL = sroot, at: Date = noon, write: Bool = true, cancelled: () -> Bool = { false }) -> WeekStats? {
            refreshStats(parser: TranscriptParser(calendar: cal), root: root, file: sfile, now: at, write: write, cancelled: cancelled)
        }
        check("statsFilesFindsAllDepths", statsFiles(root: sroot, since: .distantPast)?.paths.count == 3
              && statsFiles(root: sroot.appendingPathComponent("absent"), since: .distantPast) == nil)
        check("statsCancelledReturnsNil", week(cancelled: { true }) == nil && !fm.fileExists(atPath: sfile.path))
        var asked = 0                                                       // three files, so the fourth ask is the one before the save
        check("statsCancelBeforeSaveWritesNothing",
              week(cancelled: { asked += 1; return asked > 3 }) == nil && !fm.fileExists(atPath: sfile.path))
        check("statsDryRunFillsButDoesNotWrite", week(write: false)?.total.outTok == 6_000_000 && !fm.fileExists(atPath: sfile.path))
        let early = week(at: parseStamp("2026-11-28T23:05:00.000Z")!)!       // 00:05 local on the 29th
        check("statsWaitsBeforeClosingDay", early.days[5].totals.outTok == 2_000_000 && !fm.fileExists(atPath: sfile.path))
        let full = week()!
        check("statsBackfillsMissingDays", full.complete
              && full.days.map(\.key) == ["2026-11-23", "2026-11-24", "2026-11-25", "2026-11-26", "2026-11-27", "2026-11-28", "2026-11-29"]
              && full.days.map(\.totals.outTok) == [0, 0, 0, 0, 1_000_000, 2_000_000, 3_000_000] && near(full.total.cost, 120))
        let stored = loadStats(sfile)
        check("statsStoresFinishedDaysOnly", stored.count == 6 && stored["2026-11-29"] == nil
              && stored["2026-11-23"] == DayTotals() && stored["2026-11-28"]?.outTok == 2_000_000)
        let raw = String(decoding: (try? Data(contentsOf: sfile)) ?? Data(), as: UTF8.self)
        check("statsFileShape", raw.contains(#""v":1"#) && raw.contains(#""out":2000000"#) && raw.contains(#""est":false"#))
        var seeded = stored; seeded["2026-11-27"]?.outTok = 9_000_000; seeded["2026-11-26"] = nil
        check("statsKeepsStoredDayFillsMissing", saveStats(seeded, to: sfile) && week()!.days[4].totals.outTok == 9_000_000
              && loadStats(sfile)["2026-11-27"]?.outTok == 9_000_000 && loadStats(sfile)["2026-11-26"] == DayTotals())
        try? Data("nonsense".utf8).write(to: sfile)
        let garbage = loadStats(sfile).isEmpty
        try? Data(#"{"v":99,"days":{"2026-11-27":{"in":1,"out":1,"cw":1,"cr":1,"cost":1,"est":false}}}"#.utf8).write(to: sfile)
        check("statsGarbageReadsEmpty", garbage && loadStats(sfile).isEmpty)
        check("statsRebuildsOverGarbage", week()!.days[4].totals.outTok == 1_000_000 && loadStats(sfile).count == 6)
        try? fm.removeItem(at: sfile)
        let locked = sroot.appendingPathComponent("p/s1.jsonl").path
        try? fm.setAttributes([.posixPermissions: 0], ofItemAtPath: locked)
        let partial = week()!
        check("statsUnreadableFileWritesNothing", !partial.complete && partial.days[5].totals.outTok == 2_000_000 && !fm.fileExists(atPath: sfile.path))
        try? fm.setAttributes([.posixPermissions: 0o644], ofItemAtPath: locked)
        let empty = week(root: sroot.appendingPathComponent("absent"))!
        check("statsMissingProjectsFolder", !empty.complete && empty.days.count == 7 && empty.total == DayTotals() && !fm.fileExists(atPath: sfile.path))
        try? fm.removeItem(at: sroot)
        let lroot = tree(["p/a.jsonl": [usageLine("a", "2026-11-29T10:00:00.000Z", out: 1_000_000)],
                          "p/locked/b.jsonl": [usageLine("b", "2026-11-29T10:30:00.000Z", out: 2_000_000)]])
        let lockedDir = lroot.appendingPathComponent("p/locked")
        try? fm.setAttributes([.posixPermissions: 0], ofItemAtPath: lockedDir.path)
        let lweek = week(root: lroot)
        try? fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: lockedDir.path)
        check("statsUnlistableFolderKeepsToday", lweek?.days[6].totals.outTok == 1_000_000 && lweek?.complete == false
              && !fm.fileExists(atPath: sfile.path))
        try? fm.removeItem(at: lroot)
        // The GUI reuses one parser: its byte-offset cache must survive midnight and an appended line.
        let oneLine = usageLine("m1", "2026-11-28T22:30:00.000Z", out: 1_000_000)
        let oroot = tree(["p/s.jsonl": [oneLine]])
        let ofile = oroot.appendingPathComponent("p/s.jsonl")
        let oneParser = TranscriptParser(calendar: cal), ostats = oroot.appendingPathComponent("vitals/stats.json")
        _ = refreshStats(parser: oneParser, root: oroot, file: ostats, now: parseStamp("2026-11-28T22:30:00.000Z")!, write: true)
        if let h = FileHandle(forWritingAtPath: ofile.path) {
            _ = try? h.seekToEnd()
            try? h.write(contentsOf: Data((usageLine("m2", "2026-11-28T22:45:00.000Z", out: 2_000_000) + "\n").utf8))
            try? h.close()
        }
        _ = refreshStats(parser: oneParser, root: oroot, file: ostats, now: parseStamp("2026-11-28T23:15:00.000Z")!, write: true)
        check("statsOneParserAcrossMidnight", loadStats(ostats)["2026-11-28"]?.outTok == 3_000_000)
        try? fm.removeItem(at: oroot)

        // Menu-bar ring window: the chosen window below the limit, the blocking one at it.
        let r1h = now.addingTimeInterval(3600), r3d = now.addingTimeInterval(3 * 86400)
        func u(_ f: Double?, _ fr: Date?, _ w: Double?, _ wr: Date?) -> RateUsage {
            RateUsage(fiveH: f, sevenD: w, fiveHReset: fr, sevenDReset: wr, status: nil, capturedAt: now)
        }
        check("ring5hBelowLimit", u(40, r1h, 70, r3d).ring(.fiveHour) == RingWindow(pct: 40, reset: r1h, length: 5 * 3600))
        check("ringHigherBelowLimit", u(40, r1h, 70, r3d).ring(.higher) == RingWindow(pct: 70, reset: r3d, length: 7 * 86400))
        check("ringHigherTiePicks5h", u(50, r1h, 50, r3d).ring(.higher) == RingWindow(pct: 50, reset: r1h, length: 5 * 3600))
        check("ring5hFallsBackToWeekly", u(nil, nil, 30, r3d).ring(.fiveHour) == RingWindow(pct: 30, reset: r3d, length: 7 * 86400))
        check("ringWeeklyFullOverrides5h", u(20, r1h, 100, r3d).ring(.fiveHour) == RingWindow(pct: 100, reset: r3d, length: 7 * 86400))
        check("ringBothFullPicksLaterReset", u(100, r1h, 100, r3d).ring(.fiveHour) == RingWindow(pct: 100, reset: r3d, length: 7 * 86400))
        check("ringModesAgreeAtLimit", u(100, r1h, 60, r3d).ring(.fiveHour) == u(100, r1h, 60, r3d).ring(.higher))
        check("ringFullWithKnownResetWins", u(100, nil, 100, r3d).ring(.fiveHour) == RingWindow(pct: 100, reset: r3d, length: 7 * 86400))
        check("ringWeeklyResetPassedBackTo5h",
              u(20, r1h, 100, now.addingTimeInterval(-1)).current(now: now).ring(.fiveHour) == RingWindow(pct: 20, reset: r1h, length: 5 * 3600))
        check("ringNoData", u(nil, nil, nil, nil).ring(.higher) == nil)
        // Time mark: 1h left of 5h is 80% passed; no reset time, no mark.
        check("ringPassed5h", abs((u(40, r1h, nil, nil).ring(.fiveHour)?.passed(now: now) ?? -1) - 0.8) < 1e-9)
        check("ringPassedWeekly", abs((u(nil, nil, 30, r3d).ring(.fiveHour)?.passed(now: now) ?? -1) - 4.0 / 7) < 1e-9)
        check("ringPassedNoReset", u(40, nil, nil, nil).ring(.fiveHour)?.passed(now: now) == nil)
        UserDefaults.standard.set("bogus", forKey: "menuSource")
        check("menuSourceGarbageIsFiveHour", MenuSource.saved == .fiveHour)
        UserDefaults.standard.removeObject(forKey: "menuSource")

        // Subagent hook tracking.
        let sa0 = hook(.runningModel, "running model", at: -1)
        let sStart = applyHookEvent(sa0, HookEvent(event: "SubagentStart", session_id: "s", agent_id: "a1"), at: now)
        check("subagentStartRecordsId", sStart?.subagents["a1"] == now && sStart?.dot == .runningModel && sStart?.state == "running model")
        let sTwice = applyHookEvent(sStart, HookEvent(event: "SubagentStart", session_id: "s", agent_id: "a1"), at: now)
        check("subagentStartTwiceKeepsOne", sTwice?.subagents.count == 1)
        let sStop = applyHookEvent(sTwice, HookEvent(event: "SubagentStop", session_id: "s", agent_id: "a1"), at: now)
        check("subagentStopRemoves", sStop?.subagents.isEmpty == true)
        check("subagentStopUnknownHarmless", applyHookEvent(sStop, HookEvent(event: "SubagentStop", session_id: "s", agent_id: "zz"), at: now)?.subagents.isEmpty == true)
        check("subagentStartNoPrevIsNil", applyHookEvent(nil, HookEvent(event: "SubagentStart", session_id: "s", agent_id: "a1"), at: now) == nil)
        let sNoId = applyHookEvent(sa0, HookEvent(event: "SubagentStart", session_id: "s"), at: now)
        check("subagentStartNoIdIgnored", sNoId?.subagents.isEmpty == true && sNoId?.dot == .runningModel)
        check("sessionEndClearsSubagents", applyHookEvent(sStart, HookEvent(event: "SessionEnd", session_id: "s"), at: now)?.subagents.isEmpty == true)
        check("parentStopKeepsSubagents", applyHookEvent(sStart, HookEvent(event: "Stop", session_id: "s"), at: now)?.subagents["a1"] == now)
        check("sessionStartClearsSubagents", applyHookEvent(sStart, HookEvent(event: "SessionStart", session_id: "s", source: "resume"), at: now)?.subagents.isEmpty == true)
        check("compactSessionStartKeepsSubagents", applyHookEvent(sStart, HookEvent(event: "SessionStart", session_id: "s", source: "compact"), at: now)?.subagents["a1"] == now)

        func ago(_ s: TimeInterval) -> Date { now.addingTimeInterval(-s) }
        let capS = SUBAGENT_HOOK_MAX_S
        let c1 = countSubagents(files: ["a": ago(60)], hookAgents: ["a": ago(120)], now: now)
        check("countStaleFileHookedRuns", c1.running == 1 && c1.total == 1)
        let c2 = countSubagents(files: ["b": ago(2)], hookAgents: [:], now: now)
        check("countFreshFileUntrackedRuns", c2.running == 1 && c2.total == 1)
        let c3 = countSubagents(files: ["c": ago(capS + 60)], hookAgents: ["c": ago(capS + 120)], now: now)
        check("countHookedPastCapDrops", c3.running == 0 && c3.total == 1)
        let c4 = countSubagents(files: ["d": ago(300)], hookAgents: ["d": ago(capS + 120)], now: now)
        check("countOldStartRecentFileRuns", c4.running == 1)
        let c5 = countSubagents(files: [:], hookAgents: ["e": ago(30)], now: now)
        check("countHookedNoFileTotalCoversRunning", c5.running == 1 && c5.total >= c5.running)

        exit(0)
    }

    static func emitDebug(event: String, sessionId: String) {
        let json = #"{"hook_event_name":"\#(event)","session_id":"\#(sessionId)","tool_name":"Bash"}"#
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { print("socket() failed"); return }
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let sunPathSize = MemoryLayout.size(ofValue: addr.sun_path)
        _ = withUnsafeMutablePointer(to: &addr.sun_path.0) { p in
            VITALS_SOCK.withCString { strncpy(p, $0, sunPathSize - 1) }
        }
        let len = socklen_t(MemoryLayout<sockaddr_un>.size)
        let r = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, len) }
        }
        if r != 0 { print("connect() failed - is the app running?"); close(fd); return }
        _ = json.withCString { write(fd, $0, strlen($0)) }
        close(fd)
        print("emitted \(event) for \(sessionId)")
    }
}
