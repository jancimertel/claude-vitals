# Subagent Hook Tracking Implementation Plan

> **For agentic workers:** one task, implement it end to end, then commit.

**Goal:** A subagent blocked on a slow tool stays in the running count. Today `deriveSubagents` counts a subagent as running only when its transcript was written in the last 10s, so a silent subagent drops out while still working. The background-subagent case matters most: the parent is idle, so `subsRunning` is the only sign of work and it drives `busy`/`active` in `Store.swift`.

**Spec:** GitHub issue #6 (`gh issue view 6`).

**Architecture:** `HookStatus` keeps the set of subagents started by `SubagentStart` and not yet stopped. The subagent count becomes the UNION of (a) hook-tracked ids and (b) ids whose `agent-<id>.jsonl` was written in the last 10s. The two sources are combined, never switched between: after an app restart or a lost Start event the hook set is empty, and the file rule must still work.

**Deliberately not done:** the issue's "run the directory scan only when the directory's mtime changed". Caching the count on dir mtime would freeze the 10s rule, which depends on time passing; caching only the listing would be valid but saves one `readdir` per session per tick, not worth the state.

## Verified facts (Claude Code 2.1.210 binary)

- `SubagentStart` payload: `hook_event_name`, `session_id` (the parent's), `agent_id`, `agent_type`.
- `SubagentStop` payload: also `agent_id`, `agent_transcript_path`, `stop_hook_active`, `last_assistant_message`.
- Transcript path is `<project>/<session>/subagents[/<subdir>]/agent-<agent_id>.jsonl`, so the file stem minus `agent-` equals the hook's `agent_id`. Workflow agents live in a subdirectory (`subagents/workflows/<run>/`) that the flat scan does not see; do not try to scan it.
- Hooks are async (`emit.sh` uses `nc -w1`), so events can be lost or reordered.

## Changes

### `Sources/ClaudeVitals/HookEvent.swift`

- `HookStatus` gains `var subagents: [String: Date] = [:]` (agent_id -> receipt time of its `SubagentStart`). The default value keeps every existing memberwise init compiling (Entry.swift and the XCTest files).
- `applyHookEvent`:
  - `SubagentStart` with `agent_id`: `s.subagents[id] = now`. `SubagentStop` with `agent_id`: remove it. Neither changes `dot`, `state` or `toolName`.
  - A subagent event must NEVER create a `HookStatus`: with `prev == nil` return nil, exactly like the existing `default` path (a minted "idle" sticks under confirmed liveness). Without `agent_id` they keep today's behaviour (refresh `at` only).
  - `SessionEnd` also clears `subagents`.
  - Do NOT clear on the parent's `Stop`: background subagents outlive it.
  - Update the function's doc comment, which currently says subagent events carry no state change.

### `Sources/ClaudeVitals/Collector.swift`

- New constant next to `SUBAGENT_LIVE_S`: `let SUBAGENT_HOOK_MAX_S: TimeInterval = 15 * 60`, commented as a `ponytail:` ceiling: a lost or reordered `SubagentStop` would otherwise keep a session "busy" forever (and keep the usage fetch at Store.swift:246 running); a hook-tracked subagent silent for longer than this drops out.
- New pure function `countSubagents(files: [String: Date], hookAgents: [String: Date], now: Date) -> (total: Int, running: Int)`, where `files` is agent_id -> transcript mtime:
  - fresh = ids in `files` with age < `SUBAGENT_LIVE_S`
  - hooked = ids in `hookAgents` where `now - max(start, files[id] ?? start) < SUBAGENT_HOOK_MAX_S`
  - running = fresh ∪ hooked; total = (ids in files) ∪ running. Total must never be below running (Views.swift:648 prints "N of M sub-agents running"; a hook id with no file yet, or a workflow agent, has no top-level file).
- `deriveSubagents(_ sessionFile:, hookAgents: [String: Date] = [:], now: Date = Date())` keeps the directory listing, builds `files` from `*.jsonl` (id = stem with a leading `agent-` removed) and returns `countSubagents(...)`.
- `buildSnapshot`: pass `hooks[sessionId]?.subagents ?? [:]` and the snapshot's `now`. `sessionId` is computed a few lines below the current call, so move the call or the computation.

### `Sources/ClaudeVitals/Entry.swift` (`runSelfCheck`)

Add checks before the final `exit(0)`:

- Start with a prior status records the id and leaves dot/state unchanged.
- Start twice keeps one entry; Stop removes it; Stop for an unknown id is harmless.
- Start with `prev == nil` returns nil.
- Start without `agent_id` leaves `subagents` empty and dot unchanged.
- `SessionEnd` clears `subagents`.
- `countSubagents`: a stale file (60s) whose id is hook-tracked counts as running; a fresh file not tracked counts; a tracked id with start and mtime both past `SUBAGENT_HOOK_MAX_S` does not; a tracked id with an old start but a file written 5 min ago does; a tracked id with no file counts and `total >= running`.

### `README.md`

Line 96 ("Sub-agents ... mtime < 10s => running"): add that with the plugin installed a subagent also counts from `SubagentStart` until `SubagentStop` (capped at 15 min of silence).

## Constraints

- No em-dash characters anywhere; plain hyphen.
- Do not edit the XCTest files. Read `Tests/ClaudeVitalsTests/HookEventTests.swift` (the `SubagentStart` test near line 75 has no `agent_id`) and `HookMergeTests.swift` and confirm they still compile and hold by eye.
- TEST EXECUTION: Command Line Tools only, so `swift test`/XCTest cannot run and RED/GREEN is impossible. Verify with `swift build 2>&1 | tail -1 && .build/debug/ClaudeVitals --selfcheck; echo "exit=$?"` (expect `Build complete!`, every new `ok <name>`, `exit=0`) and `bash Tests/e2e-liveness-check.sh`.
- Commit: conventional subject (`feat(subagents): ...`), no `Co-Authored-By` or "Generated with" trailer. Stage only the files you changed with explicit `git add <path>`. `.gitignore` has an unrelated pending edit; never `git add -A` or `git add .`.
