# Last-7-Days Stats Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** The popover shows tokens and list-price cost for the last 7 calendar days, counted from every transcript on the machine (sub-agents included), backed by daily totals in `~/.claude-vitals/stats.json`, with a right-click switch that turns it off.

**Architecture:** `TranscriptParser`'s one counting loop also buckets each counted message into its local calendar day (`Effort.days`) and reports a file it could not read. A new `Stats.swift` holds the daily-totals file and one pure function, `refreshStats`, that implements the spec's "one refresh, one rule" on top of the parser. A `StatsCollector` actor with its own parser instance runs that function off the main thread and apart from the cards' `Collector`; `Store` drives it on a slow loop and publishes the result to a new row in the popover.

**Tech Stack:** Swift 6 (SwiftPM executable target), Foundation, SwiftUI, AppKit menu.

**Spec:** `docs/superpowers/specs/2026-11-29-seven-day-stats-design.md`. Read it first; this plan argues from it.

## Global Constraints

- Platform floor macOS 14, swift-tools-version 6.0, no new dependencies.
- Work on a feature branch, never on `main`. The branch is `feat/28-seven-day-stats` (issue #28). The spec and this plan are uncommitted: commit both first on that branch as `docs: spec and plan for 7-day stats`.
- `--dump` and `Tests/e2e-liveness-check.sh` are not touched.
- The cards' numbers must not change: every existing `--selfcheck` line stays `ok` without editing its assertion.
- The stats file holds numbers and day keys only. No paths, repo names, session ids or text.
- Day keys are `yyyy-MM-dd` in the local time zone. JSON field names are exactly `v`, `days`, `in`, `out`, `cw`, `cr`, `cost`, `est`.
- Follow existing style: top-level free functions for pure logic, comments explain WHY. No em-dash characters anywhere (code, comments, docs, commits); use a plain hyphen.
- Commits: conventional-commit subject, no `Co-Authored-By` or "Generated with" trailer. Stage ONLY the files the task names with explicit `git add <path>`. `.gitignore` carries an unrelated pending edit that must stay uncommitted; never `git add -A` or `git add .`.
- TEST EXECUTION: this machine has Command Line Tools only, so XCTest and `swift test` are unavailable. The runnable check is `runSelfCheck()` in `Sources/ClaudeVitals/Entry.swift` (prints `ok <name>` per check, `FAIL <name>` and exit 1 on failure). Add new checks before the `// Menu-bar ring window` block. Verify with `swift build 2>&1 | tail -1 && .build/debug/ClaudeVitals --selfcheck; echo "exit=$?"` and expect `Build complete!`, every new `ok <name>` line, and `exit=0`. A check written before its code does not compile, so "run it and see it fail" means: the build fails on the missing symbol.

## Deviations from the spec

- **Added: a 10-minute wait before a finished day is written** (`STATS_CLOSE_GRACE`). A line stamped just before midnight can reach the file just after it; a day frozen in that gap would stay short forever. Still inside the spec's "written within the hour".
- **"With the switch off, no file is written" is checked by hand, not in `--selfcheck`.** The switch lives in `Store`, which cannot be built headlessly (it starts the socket, the watcher and the usage fetch). Task 3 Step 6 covers it.

## Review Focus

- A line on either side of local midnight, on a machine that is not on UTC, lands in the right day. Pinned by `dayKeyIsLocalDay` and `daysSplitAtLocalMidnight` (Task 1), which run on a fixed UTC+1 calendar.
- A transcript that disappears or cannot be opened mid-scan (Claude Code's own cleanup does this) must not freeze a short day or a false zero. Pinned by `statsUnreadableFileWritesNothing` (Task 2).
- Midnight passing while the app runs: the day that just ended is shown from the scan but not stored until the wait is over. Pinned by `statsWaitsBeforeClosingDay` (Task 2).
- A stats file that is truncated, hand-edited or written by another version reads as empty and is rebuilt, never a crash. Pinned by `statsGarbageReadsEmpty` and `statsRebuildsOverGarbage` (Task 2).
- A machine with no `~/.claude/projects` yet shows a row of zeros and writes nothing. Pinned by `statsMissingProjectsFolder` (Task 2).

Accepted, not tested: a transcript that can never be read keeps days from being stored (the row still shows live numbers); a time-zone change mid-week can leave one stored day short.

---

### Task 1: Day buckets and read-failure reporting in the shared parser

**Files:**
- Modify: `Sources/ClaudeVitals/Models.swift` (new `DayTotals`, `Effort.days`)
- Modify: `Sources/ClaudeVitals/TranscriptParser.swift` (`init(calendar:)`, `read(path:)`, the counting loop)
- Modify: `Sources/ClaudeVitals/Collector.swift` (`parseStamp` factored out of `lastStamp`, new `dayKey`)
- Modify: `Sources/ClaudeVitals/Entry.swift` (`runSelfCheck`)

**Interfaces:**
- Produces:
  - `struct DayTotals: Codable, Sendable, Equatable { var inTok = 0, outTok = 0, cw = 0, cr = 0; var cost = 0.0; var estimated = false; mutating func add(_ o: DayTotals) }` with `CodingKeys` mapping `inTok -> "in"`, `outTok -> "out"`, `estimated -> "est"`. `add` sums the numbers and ORs `estimated`.
  - `Effort.days: [String: DayTotals]` (day key -> what this file counted on that day)
  - `func parseStamp(_ ts: String) -> Date?` and `func dayKey(_ date: Date, _ calendar: Calendar) -> String`
  - `TranscriptParser.init(calendar: Calendar = .current)`, `let calendar: Calendar`
  - `TranscriptParser.read(path: String) -> (effort: Effort, ok: Bool)`; `effort(path:)` stays and returns `read(path:).effort`

- [ ] **Step 1: Write the checks.** In `runSelfCheck`, give the existing `effortOf` helper a second parameter `calendar: Calendar = .current` that it passes to `TranscriptParser(calendar:)`. Then add, after the existing cost checks:

```swift
// 7-day stats: a fixed zone and fixed stamps, so the checks do not depend on this machine.
var cal = Calendar(identifier: .gregorian)
cal.timeZone = TimeZone(identifier: "Europe/Bratislava")!   // UTC+1 in November: local midnight is 23:00Z
func usageLine(_ id: String, _ ts: String?, out: Int) -> String {
    let stamp = ts.map { #""timestamp":"\#($0)","# } ?? ""
    return #"{"type":"assistant","uuid":"\#(UUID().uuidString)",\#(stamp)"message":{"id":"\#(id)","model":"claude-opus-5-5","usage":{"output_tokens":\#(out)}}}"#
}
check("dayKeyIsLocalDay", dayKey(parseStamp("2026-11-28T22:59:59.000Z")!, cal) == "2026-11-28"
      && dayKey(parseStamp("2026-11-28T23:00:00.000Z")!, cal) == "2026-11-29" && parseStamp("soon") == nil)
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
```

- [ ] **Step 2: Build.** Expected: the build fails on `dayKey`, `parseStamp`, `DayTotals`, `days`, `read(path:)`.

- [ ] **Step 3: Add `DayTotals` and `Effort.days`** in `Models.swift`, as in Interfaces.

- [ ] **Step 4: Add `parseStamp` and `dayKey`** in `Collector.swift`. `parseStamp` is the ISO 8601 parse that `lastStamp` does inline today; make `lastStamp` call it. `dayKey` formats the calendar's year, month and day as `%04d-%02d-%02d`.

- [ ] **Step 5: Bucket by day in the counting loop.** `TranscriptParser` stores the calendar from `init`. In the loop, inside the existing `if let u = msg.usage` branch (so it sits below the id gate and is counted once), add this message's four token counts, cost and estimated flag to `e.days[dayKey(...)]` when `l.timestamp` parses. A line with no usable timestamp changes nothing in `days`. Add `// ponytail:` comments at the id gate naming the two accepted ceilings from the spec: first-line counting undercounts sub-agent output written before 2026-11-04, and dedupe is per file, so a session copied into a new file would count twice.

- [ ] **Step 6: Report read failures.** Rename the body of `effort(path:)` to `read(path:)` returning `(effort, ok)`. `ok` is false when the file cannot be opened or the read throws; in that case do not set `parsed` or `mtime` and do not store the entry, so the next call tries again. Gotcha: `try? fh.readToEnd()` cannot tell an error from an empty read, because `try?` flattens the optional; use `do`/`catch`. The unchanged-file fast path returns `ok: true`.

- [ ] **Step 7: Run the checks.** Expected: the seven new `ok` lines, every earlier check still `ok`, `exit=0`.

- [ ] **Step 8: Commit**

```bash
git add Sources/ClaudeVitals/Models.swift Sources/ClaudeVitals/TranscriptParser.swift Sources/ClaudeVitals/Collector.swift Sources/ClaudeVitals/Entry.swift
git commit -m "feat(parser): bucket usage by local day and report read failures"
```

---

### Task 2: Stats file, the refresh rule and `--stats`

**Files:**
- Create: `Sources/ClaudeVitals/Stats.swift`
- Modify: `Sources/ClaudeVitals/TranscriptParser.swift` (`STATS_VERSION` next to `RATES`)
- Modify: `Sources/ClaudeVitals/Entry.swift` (`--stats` branch, `runStats()`, `runSelfCheck`)
- Modify, only if Step 7 says so: `Sources/ClaudeVitals/Collector.swift` (`parseLines`)

**Interfaces:**
- Consumes: `DayTotals`, `Effort.days`, `parseStamp`, `dayKey`, `TranscriptParser.calendar`, `read(path:)`, `prune(keep:)` from Task 1; `VITALS_DIR`, `PROJ`, `human`, `usd`.
- Produces:
  - `let STATS_VERSION = 1` (in `TranscriptParser.swift`, directly under `RATES`), `let STATS_FILE = VITALS_DIR.appendingPathComponent("stats.json")`, `let STATS_CLOSE_GRACE: TimeInterval = 600`
  - `struct StatDay: Sendable, Equatable, Identifiable { let key: String; let date: Date; let totals: DayTotals; var id: String { key } }` (`date` = start of that day)
  - `struct WeekStats: Sendable, Equatable { let days: [StatDay]; let complete: Bool; var total: DayTotals { get } }` (`days` is always 7 entries, oldest first, today last; `total` is computed, their sum; `complete` is false when the scan could not read everything)
  - `func statsFiles(root: URL, since: Date) -> [String]?`
  - `func loadStats(_ url: URL) -> [String: DayTotals]`, `func saveStats(_ days: [String: DayTotals], to url: URL) -> Bool`
  - `func refreshStats(parser: TranscriptParser, root: URL, file: URL, now: Date, write: Bool, cancelled: () -> Bool = { false }) -> WeekStats?`
  - `actor StatsCollector { func refresh() -> WeekStats? }`

- [ ] **Step 1: Write the checks.** After the Task 1 checks:

```swift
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
check("statsFilesFindsAllDepths", statsFiles(root: sroot, since: .distantPast)?.count == 3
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
```

- [ ] **Step 2: Build.** Expected: the build fails on `refreshStats`, `statsFiles`, `loadStats`, `saveStats`, `WeekStats`.

- [ ] **Step 3: Add `STATS_VERSION`** under `RATES`, with a comment that says when to bump it: a change that would alter days already stored (a counting rule, a corrected price, a model added that was priced as an estimate before), and that a bump discards the stored days.

- [ ] **Step 4: Write `Stats.swift`: the file and the listing.**
  - `statsFiles`: every `*.jsonl` under `root` at any depth whose modification date is `>= since`. Nil when `root` is missing or any folder below it cannot be listed (use the enumerator's error handler).
  - `loadStats`: `[:]` when the file is missing, does not decode, or its `v` differs from `STATS_VERSION`.
  - `saveStats`: creates the parent folder, encodes `{ "v": STATS_VERSION, "days": ... }` with `JSONEncoder` and `outputFormatting = [.sortedKeys]` (no pretty printing), writes with `.atomic`. Returns whether the write succeeded.

- [ ] **Step 5: Write `refreshStats` and `StatsCollector`.** The rule, using `parser.calendar` throughout:
  1. The window is the 7 local days ending with `now`'s day. `stored = loadStats(file)`. `missing` = window days before today that `stored` lacks.
  2. `since` = start of the earliest missing day, or start of today when none is missing.
  3. `files = statsFiles(root:since:)`. For each file call `parser.read(path:)` and add its `effort.days` into a per-day sum. Check `cancelled()` before each file and return nil at once when it is true. Afterwards `parser.prune(keep:)` to the files just listed.
  4. `complete` = the listing was not nil and every read was `ok`.
  5. When `write && complete && !missing.isEmpty && now >= startOfToday + STATS_CLOSE_GRACE`: store the scanned sum for each missing day (a day with nothing is stored as `DayTotals()`), leave every day already stored untouched, and `saveStats`. Check `cancelled()` once more immediately before `saveStats` and return nil when it is true: the switch can go off while the last file is being read.
  6. Return the 7 days: a stored value when there is one, otherwise the scanned sum. Today always comes from the scan.

  `StatsCollector` owns one `TranscriptParser()` and its `refresh()` calls `refreshStats(parser:, root: PROJ, file: STATS_FILE, now: Date(), write: true, cancelled: { Task.isCancelled })`.

- [ ] **Step 6: Add `--stats`.** In `Entry.main`, next to `--dump`: `runStats()` calls `refreshStats` with a fresh parser, `PROJ`, `STATS_FILE`, `write: false`, and prints one line per day (`key`, `human(in + out) tok`, `usd(cost)`, cache written and read) and a `last 7 days` total line, plus `scan incomplete` when `complete` is false. It ignores the switch.

- [ ] **Step 7: Run the checks, then measure the cold scan on real data.**

Run: `swift build 2>&1 | tail -1 && .build/debug/ClaudeVitals --selfcheck; echo "exit=$?"`
Expected: the thirteen new `ok` lines, `exit=0`.

Run: `swift build -c release 2>&1 | tail -1 && time .build/release/ClaudeVitals --stats`
Expected: seven day lines and a total; in + out over the week in the tens of millions on the owner's machine (files changed in the 7 days before 2026-11-29 held about 21.9M). No `~/.claude-vitals/stats.json` is created by this run.

If `real` is 10 seconds or less, skip to Step 8. If it is more: give `parseLines` a parameter `mustContain: Data? = nil` that skips, before decoding, any line that does not contain those bytes, and have `TranscriptParser.read` pass the bytes of `"assistant"` (quotes included, no `"type":` prefix, so the spacing of the JSON does not matter). Build, rerun `--selfcheck` (`spacedJsonStillCounts` and every cost check must stay `ok`) and measure again.

- [ ] **Step 8: Commit.** Put both timings (or the one, if no change was needed) in the commit body.

```bash
git add Sources/ClaudeVitals/Stats.swift Sources/ClaudeVitals/TranscriptParser.swift Sources/ClaudeVitals/Entry.swift
git add Sources/ClaudeVitals/Collector.swift   # only if parseLines changed
git commit -m "feat(stats): daily totals file, 7-day refresh rule and --stats"
```

---

### Task 3: Store loop, right-click switch, popover row, README

**Files:**
- Modify: `Sources/ClaudeVitals/Store.swift`
- Modify: `Sources/ClaudeVitals/App.swift` (`installContextMenu`, new `toggleStats`)
- Modify: `Sources/ClaudeVitals/Views.swift` (new `StatsRowView`, `PopoverView`)
- Modify: `README.md`

**Interfaces:**
- Consumes: `StatsCollector.refresh() -> WeekStats?`, `WeekStats`, `StatDay`, `DayTotals` from Task 2; `human`, `usd`, `Theme`.
- Produces: `Store.stats: WeekStats?` (published, nil while the first scan runs and while off), `Store.showStats: Bool` (published, `UserDefaults` key `showStats`, default true), `StatsRowView(stats: WeekStats?, narrow: Bool)`.

- [ ] **Step 1: Drive the scan from `Store`.**
  - `showStats` follows the `showTimeMark` pattern; its `didSet` saves the value and calls `startStats()` or `stopStats()`. `init` calls `startStats()` only when `showStats` is true.
  - `startStats()` cancels any earlier loop, then runs `Task(priority: .utility)`: `await statsCollector.refresh()`, and when the task is not cancelled and the result is non-nil and differs from `stats`, publish it; then sleep 60 s while `popoverOpen`, 600 s otherwise. Keep the sleep in a `statsNap` task, as the poll loop does with `nap`.
  - `popoverOpen`'s `didSet` also cancels `statsNap` when the popover opens.
  - `stopStats()` cancels the loop and the nap and sets `stats = nil`. `deinit` cancels both.
  - Nothing else may call `statsCollector.refresh()`: with the switch off there is no scan and no write.

- [ ] **Step 2: Add the switch to the right-click menu.** Directly after the "Show Time Mark" item, a checkmark item titled `Show 7-Day Stats`, state from `store.showStats`, action `toggleStats` (toggles it), tooltip `Tokens and cost for the last 7 days, kept in ~/.claude-vitals/stats.json. Off stops the scan and the writes.`

- [ ] **Step 3: Add `StatsRowView`.** One `HStack(spacing: 8)`, `.padding(.horizontal, 24)`, `.frame(height: 32)`, `.background(Theme.scrim)`:
  - Caption `LAST 7 DAYS`, or `7 DAYS` when `narrow`: size 9, tracking 0.4, `Theme.textTertiary`, `.fixedSize()` (the usage strip's caption style).
  - Seven bars, bottom-aligned, spacing 2, each 4 wide with corner radius 1. Height `max(2, 14 * cost / highest cost of the week)` in `Theme.accent`; a day with zero cost, and every bar while `stats` is nil, is 2 high in `Theme.hairline`. Oldest left, today right. Each bar's `.help`: `"\(day.date.formatted(.dateTime.weekday(.abbreviated).day().month(.abbreviated))): \(human(in + out)) tok, \(usd(cost, estimated:))"`.
  - `Spacer(minLength: 6)`, then `human(total.inTok + total.outTok) + " tok"` and `usd(total.cost, estimated: total.estimated)`: size 12 semibold, `.monospacedDigit()`, `Theme.textPrimary`, `.fixedSize()`. While `stats` is nil show a single `…` in `Theme.textTertiary` instead.
  - `.help` on the two numbers: `"Last 7 calendar days, today included (not the subscription week). All sessions on this Mac, sub-agents included: \(in) in + \(out) out, plus \(cw) cache written and \(cr) cache read. Cost at API list prices (not billed on a subscription)"`, with the header's existing `~` sentence appended when `total.estimated`. Numbers via `.formatted()`.

- [ ] **Step 4: Place the row.** In `PopoverView.body`, after the usage-strip block and before the divider above the cards: when `store.showStats`, a `Divider().overlay(Theme.hairline)` and `StatsRowView(stats: store.stats, narrow: cols == 1)`. It does not depend on `store.freshUsage`. Take 33 more off `maxGridHeight` when `store.showStats` (32 row + 1 divider).

- [ ] **Step 5: README.** Add the row and the switch to "What it shows"; add a "Last 7 days" entry to the data-layer list (every transcript at all three depths, bucketed by local day, finished days kept in `~/.claude-vitals/stats.json`, today recounted, `--stats` prints it); change the opening paragraph, which says the app only reads, to say it also writes that one file; reword the note that sub-agent transcripts "are not included yet" (cards leave them out, the 7-day row includes them); add `Stats.swift` to the source map.

- [ ] **Step 6: Build and verify.**

Run: `swift build 2>&1 | tail -1 && .build/debug/ClaudeVitals --selfcheck; echo "exit=$?"` then `bash Tests/e2e-liveness-check.sh`
Expected: `Build complete!`, `exit=0`, and the e2e script passes as before.

Then by hand (the owner, or the session driving this plan; an implementer subagent stops here and reports these as pending). Run `./make_app.sh`, quit the running Claude Vitals, `open "Claude Vitals.app"`:
  - The row sits under the usage bars: placeholder first, then numbers. Cards keep refreshing while it loads.
  - It fits without truncation with one session open (one column, `7 DAYS`), two, and five or more.
  - The total matches `.build/release/ClaudeVitals --stats`. Hovering a bar and the numbers shows the tooltips.
  - `~/.claude-vitals/stats.json` appears with six day keys and nothing but numbers.
  - Right-click: `Show 7-Day Stats` is checked. Uncheck it: the row goes and the popover shrinks. Delete `stats.json`, keep the popover open for two minutes: the file does not come back. Check it again: the row returns and the file is rewritten.

- [ ] **Step 7: Commit**

```bash
git add Sources/ClaudeVitals/Store.swift Sources/ClaudeVitals/App.swift Sources/ClaudeVitals/Views.swift README.md
git commit -m "feat(ui): last-7-days row with a right-click switch"
```
