# Claude Vitals (Swift / SwiftUI)

A native macOS **menu-bar** app showing live Claude Code session status across every codebase —
side-by-side cards with state, context-fill ring, and effort/cost. Reads `~/.claude` and the process
list only, and writes one small file of its own, `~/.claude-vitals/stats.json` (daily totals, numbers
only). **No network, no API, no Apple Developer account.**

---

## Run

**Dev (unbundled):**
```bash
cd claude-vitals
swift run                # menu-bar app
swift run ClaudeVitals --dump   # headless: print the snapshot and exit (data-layer test)
swift run ClaudeVitals --stats  # headless: print the last 7 days' totals and exit (never writes)
```

**Real app (bundled — enables notifications + launch-at-login):**
```bash
./make_app.sh            # builds release, wraps into an ad-hoc-signed "Claude Vitals.app"
open "Claude Vitals.app"
# or: ./make_app.sh --install   # moves it to /Applications and relaunches; rerun after each change
```

Requires only the Swift toolchain (Xcode Command Line Tools). Built/verified on Swift 6.2 / macOS 26.

---

## What it shows

**Menu bar:** a **usage loader ring** + text.
- The ring = `max(5h, weekly)` **subscription usage %**, green→amber→red, filled center at **≥100% (limit exceeded)**. This is the primary glyph whenever fresh usage data exists.
- Text = running session count while busy, else the usage %; `🔔` prefix when a session is waiting.
- When there's no fresh usage data (no session has rendered a status line lately), the ring falls back to a status dot: `○` idle · `●N` N running · 🔔 waiting.

**Popover (click the glyph):**
- **Header** — running count, sub-agents running, and total tokens / cost *this session*.
- **Cards** (1–3 column grid, one per active session):
  - **Context ring** — circular gauge, green→amber→orange→red as the window fills, % + token count.
  - **State badge** - 🟢 running model · 🔧 running tool · 🟡 waiting prompt · ⚪️ idle · 🗜️ compacting · 🔴 failed (API error) (pulses while running; compacting and failed need the plugin).
  - repo name, git branch, model.
  - **Effort row** — ↑input ↓output tokens, cache, $cost, turns, tool-calls.
  - **Sub-agent chips** — a dot per running sub-agent + total.
- **Last 7 days row** - under the usage bars: a bar per day, plus tokens and cost for the last 7 calendar days (all sessions on this Mac, sub-agents included). Hover for the breakdown.
- **Footer** — icon buttons: Refresh, theme switch (Classic/Aurora), sound on/off, Quit.
- **Right-click the menu-bar icon** - Launch at Login (bundled only), Show 7-Day Stats (off stops the scan and the writes), Quit.

**Alerts** - when a session transitions running → waiting, needs permission, or failed (failed
needs the plugin), a one-shot chime (always) + notification (bundled). Edge-triggered, so no repeated dinging.

---

## Subscription usage loader (5h / weekly)

Shows the **real** 5-hour ("session") and 7-day ("weekly") utilization — the same numbers as
`/usage`. The values aren't stored on disk anywhere; they arrive only in Anthropic's
**unified rate-limit response headers**. So the app reads them directly:

- `RateLimitFetcher` reads the Claude Code OAuth token from the Keychain
  (`security find-generic-password -s "Claude Code-credentials"`), then makes a **minimal
  `/v1/messages` call** (`max_tokens: 1`, ~1 token — `count_tokens` doesn't return the headers).
- Parses `anthropic-ratelimit-unified-{5h,7d}-utilization` (→ %), `-reset` (→ countdown), `-status`.
- Polled every **2 min**; the glyph shows `max(5h, 7d)%`. On auth/network failure it keeps the last
  good value (Claude Code refreshes the token as you use it).

The popover strip shows each window as a caption (`5-HOUR  resets in 4h34m  11%`) over a bar; side
by side they line up with the card columns, in one column they stack. A faint band ending in a mark
shows how much of the window has passed: fill past the mark means usage is running ahead of time
(hover the mark for the elapsed time). The footer shows when usage was last fetched.

**Notes:** this uses your own subscription token against the API (unofficial — could change), and each
check spends ~1 token of your quota. First run may show a one-time Keychain prompt — click
**Always Allow**. No token or credential is ever written or logged.

## How it works (data layer)

Data sources, all verified:

- **Live sessions** - Claude Code's session registry, `~/.claude/sessions/<pid>.json` (the data behind
  `claude agents --json`): one entry per running session with its `sessionId` and `cwd`. An entry is
  live when its pid is running and that process started no later than the session, which rules out a
  stale file whose pid was reused. The entry's `status` turns `idle` (or `shell` while a background
  Bash runs) as soon as a turn finishes, so the card shows "waiting prompt" within about a second
  without the plugin; while background agents are still running it stays `busy` and the card flips
  after 5s of quiet, as before. When the registry directory does not exist (older Claude Code) the
  app falls back to `pgrep` + `lsof` and treats the newest transcript per repo as the live one; an
  existing but empty directory means nothing is running.
- **Transcripts** - `~/.claude/projects/<encoded-path>/<uuid>.jsonl`; file mtime = activity (a transcript ending in bookkeeping lines, untimestamped or `queue-operation`, is dated from its last real timestamped line).
- **State** — scans the tail backward for the last `user`/`assistant` line (transcripts end with
  non-conversational lines) + file age.
- **Context %** - latest real `usage` line (API-error placeholder lines skipped), or the post-compaction size right after a compaction (approximate until the next reply, since it leaves out the system prompt and tool definitions); `input + cache_read + cache_creation` ÷ window (200k, or 1M).
- **Effort/cost** - incremental byte-offset parse (only newly appended bytes each poll), each API
  message priced once at its own model's rate, 1-hour cache writes included.
- **Sub-agents** - `<uuid>/subagents/agent-*.jsonl`; mtime < 10s ⇒ running. With the plugin installed a sub-agent also counts from `SubagentStart` until `SubagentStop` (capped at 15 min of silence).
- **Last 7 days** - every transcript at all three depths (sessions, sub-agents, nested), bucketed by local day. Finished days are kept in `~/.claude-vitals/stats.json`, today is recounted on each scan, and `--stats` prints it.

Refresh is event-driven: a file watcher on the transcripts and the session registry rebuilds within about a second of any write. A backstop poll catches what no write announces (time thresholds, a crashed process): **2s** while a session runs and no session is hook-driven, or while the popover is open, **15s** otherwise. Parsing runs off the main thread
(a `Collector` actor); the UI publishes on the main actor.

---

## Fast triggers (optional plugin)

For instant, precise status (permission prompts, turn/ tool transitions, subagent activity, API failures, compaction) install the
bundled Claude Code plugin once:

    /plugin install ./plugin/claude-vitals

Existing plugin installs pick the new events up with `/plugin update` (plugin 0.2.0); `install.sh` users re-run it. The hooks need Claude Code 2.1.89 or newer.

At user scope it applies to every session in every repo. Its hooks push lifecycle events over a Unix
domain socket (`~/.claude-vitals/vitals.sock`) to the running app, which uses them as the authoritative,
low-latency source of session state while the transcript stays the source of tokens/context/cost. Hook
state stays authoritative while the session registry confirms the session is alive, and falls back to
transcript polling when it can't be confirmed (a fresh hook still wins for one short window regardless)
or the transcript advances without new hook events.
Without the plugin the app falls back to watching the transcripts. Disable anytime via
`/plugin`.

---

## Source map

| File | Responsibility |
|---|---|
| `Entry.swift` | `@main`; `--dump`/`--stats`/`--selfcheck` branches vs launching the GUI; sets `.accessory` (no Dock icon). |
| `App.swift` | `MenuBarExtra(.window)` scene + `AppDelegate`. |
| `Models.swift` | Tolerant Codable transcript subset; `Dot`/`Block`/`Snapshot`/`Effort`. |
| `SessionRegistry.swift` | Claude Code session registry: tolerant read, pid liveness + pid-reuse check, entry -> transcript. |
| `Collector.swift` | Liveness (registry, pgrep/lsof fallback), candidate files, state/context/sub-agents, `buildSnapshot`, `Collector` actor. |
| `TranscriptParser.swift` | Incremental effort cache (mtime+offset gated) + pricing. |
| `Stats.swift` | Daily-totals file (`~/.claude-vitals/stats.json`), the 7-day refresh rule, `StatsCollector` actor. (`runStats`, behind `--stats`, lives in `Entry.swift`.) |
| `Store.swift` | `@MainActor` observable store, file-watch-driven refresh loop with a backstop poll, running→waiting edge detection. |
| `Views.swift` | Popover, header, session card, context ring, pulse dot, footer, menu-bar label. |
| `Integrations.swift` | Notifications, chime, launch-at-login (all bundle-guarded). |
| `Theme.swift` | Dark color tokens. `AppEnv.swift` | bundle detection gating bundle-only APIs. |
| `make_app.sh` | Wrap release binary into a signed `.app` (Info.plist, `LSUIElement`). |

---

## Notes

- **Personal use needs no signing/account** — `make_app.sh` ad-hoc signs (`codesign -s -`), which is
  enough for notifications and launch-at-login on your own machine. Sharing with others would need
  notarization.
- **Cost is an API list-price estimate** (not what a subscription is billed). A `~` marks a model
  missing from the price table. The cards leave sub-agent transcripts out; the 7-day row includes them.
- Built quality-checked: a multi-lens adversarial review pass fixed cache-invalidation,
  liveness-detection, animation-restart, and state-detection edge cases.
