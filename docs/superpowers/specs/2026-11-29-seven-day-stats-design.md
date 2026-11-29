# Last-7-days stats: tokens and cost, kept in ~/.claude-vitals

## Intent

The popover only knows about sessions that are open right now. Once a session ends, its tokens and
cost vanish from the app, and nothing says how much was used over the week. Add one row that shows
tokens and list-price cost for the last 7 days, backed by a small local file of daily totals, with a
switch to turn the whole thing off.

Assumed, not confirmed by the owner: the row is a glance at weekly volume and spend, read next to the
subscription bars. Nothing here depends on a more specific reason.

## Goals

- A "LAST 7 DAYS" row in the popover: tokens, cost, and one small bar per day.
- It counts everything Claude Code wrote on this machine in that time: every session (finished ones
  too), every repo, sub-agents and workflow agents included.
- Days when the app was not running still show up, filled from the transcripts on the next start.
- Daily totals are kept in `~/.claude-vitals/stats.json`, so a day survives after Claude Code
  deletes its transcripts.
- A switch turns it off: no scanning, no writing, no row.

## Non-goals

- No breakdown per repo, per model or per session.
- No window other than 7 days, and no history view beyond the 7 bars.
- No alignment with the subscription week (the "Weekly" bar and its reset).
- No change to the card and header numbers. They keep covering the sessions shown, without sub-agents.
- No export, no pruning of old days, no deleting the file when the switch goes off.

## Anti-goals

- A total that counts a message twice, or silently leaves out sub-agents (close to half the volume, see below).
- Anything but numbers and dates in the stats file. No paths, repo names, session ids or prompt text.
- A slower launch or slower card refresh. The first scan reads hundreds of megabytes.
- A row that reads as the subscription "Weekly" window. They are different 7-day spans.

## Facts this rests on

Measured on the owner's machine on 2026-11-29, over all 2,830 transcripts on disk (3.2 GB, 30 days).

- Every assistant line with usage carries a `timestamp` (198,722 of 198,722), so bucketing by day works.
- No message id appears in more than one file (93,988 ids). Dedupe per file is enough.
- Within a file an id can come back after other ids (1,572 cases), so the per-file id set stays; a
  "last id" check is not enough. `TranscriptParser` already does this.
- Sub-agents are about 45% of output tokens (34.0M of 76.4M). Leaving them out would halve the row.
- Transcripts sit at three depths under a project folder: `<uuid>.jsonl`,
  `<uuid>/subagents/*.jsonl` and `<uuid>/subagents/workflows/wf_*/*.jsonl`.
- The last 7 days by file date: 532 files, 793 MB, of which assistant lines are 187 MB. The largest
  single transcript is 27 MB.
- Files changed in the last 7 days hold lines from as far back as 2026-10-01. A file's date says
  nothing about which day a line belongs to; only the line's own timestamp does.
- Older Claude Code wrote a near-empty first usage line for some sub-agent messages and the real one
  later (1,365 ids, newest 2026-11-04, about 2.1M output tokens). Nothing newer does this.

## Behavior

### What is counted

- A message is counted once per file, on the first line that carries its id, exactly as
  `TranscriptParser` counts today: replayed lines are dropped by line `uuid` first, then repeats by
  message `id`. Both sets stay. Synthetic API-error lines are skipped. Cost comes from
  `messageCost`, so it is the same list-price estimate the cards show, with the same `~` for a model
  missing from `RATES`.
- A message belongs to the local calendar day of that first line. Timestamps in the files are UTC
  strings, parsed the way `lastStamp` already parses them; the day is taken in the system time zone
  at scan time.
- A usage line with a missing or unparseable timestamp is left out of the daily totals. None exists
  in the data above. The cards are not affected.
- "Last 7 days" means today plus the six days before it. The total grows during the day and drops
  at midnight when the oldest day leaves.
- All three transcript depths are scanned.

Two known ceilings, both accepted:

- The partial-first-line case above undercounts output for transcripts written before 2026-11-04.
  None has appeared since, so first-line counting stays.
- Dedupe is per file. If Claude Code ever copies a session's history into a new file (a fork or a
  resume), those messages count twice. Not seen in 93,988 ids on this machine.

### The stats file

`~/.claude-vitals/stats.json` (the folder already holds the hook socket):

```json
{
  "v": 1,
  "days": {
    "2026-11-28": { "in": 1200, "out": 880000, "cw": 4100000, "cr": 190000000, "cost": 142.31, "est": false }
  }
}
```

- Only finished days are written. Today is never stored; it is recounted from the transcripts.
- A day that is already in the file is never rewritten. A later rescan could only find less, because
  Claude Code deletes old transcripts.
- A finished day inside the 7-day window that is missing from the file is filled from the
  transcripts on the next refresh. A day with no activity is written as zeros, so it is not looked
  for again.
- Days are written only after a complete scan: the projects folder listed, every file in scope
  opened and read to its end, the task not cancelled and the switch still on. If any of that fails,
  nothing is written in that round and the next refresh tries again. This matters because a stored
  day is final: one bad scan would freeze a wrong number or a false zero. Today the shared loop
  hides a failed open (it counts nothing and marks the file parsed), so it has to report it.
- Written atomically. An unreadable file or an unknown `v` is treated as empty and rebuilt from
  whatever the transcripts still cover.
- `v` is a constant kept next to `RATES`, with a comment there. It is bumped by hand when a change
  would alter days already stored: a counting rule, a corrected price, or a model added that was
  priced as an estimate before. Stored days are never repriced any other way. After a bump, days
  older than the transcripts are lost, which is fine while only 7 days are shown.
- Nothing prunes the file. It grows by one small entry per day.

### One refresh, one rule

Every refresh does the same thing, which covers first run, a gap while the app was closed, midnight
passing and the live number for today:

1. Work out the 7 days and which finished ones are missing from the file.
2. Take every transcript changed since the start of the earliest missing day, or since the start of
   today when none is missing. A file last changed before a day cannot hold lines of that day.
3. Count each file per day, incrementally (only bytes added since the last refresh).
4. Write the missing finished days. Sum the stored days plus today for the row.

### When it runs

- Off the main thread and apart from the `Collector` actor, at low priority. The first scan on this
  machine reads about 800 MB, and the cards must keep refreshing while it runs.
- On launch, when the popover opens, and on a slow timer. While the popover is open, today's number
  is at most about a minute old. A finished day is written within the hour even if the popover is
  never opened.
- The cold 7-day scan should take roughly 10 seconds or less on the data above. That is a target to
  measure, not a gate; the hard rules are that the cards never wait for it and launch is no slower.
  If it misses, skip non-assistant lines before decoding (they are 76% of the bytes). The shared
  loop already ignores those lines, so the cards' numbers do not change. One risk to guard with a
  check: the skip matches the exact text `"type":"assistant"`, so a change in how Claude Code
  writes JSON would zero the row.

### What the user sees

A row under the subscription usage strip, above the cards, in the same caption style. Numbers here
are made up:

```
LAST 7 DAYS   ▂ ▅ █ ▇ ▅ ▃ ▁        21.9M tok   $1,912
```

- Tokens are input + output, the same convention as the header. The tooltip gives the full split
  (in, out, cache written, cache read), says that sub-agents are included and that cost is a
  list-price estimate, and says the span is calendar days, not the subscription week.
- The bars are cost per day, oldest on the left, today on the right, scaled to the highest day.
  Hovering a bar shows that day's date, tokens and cost.
- The row is shown whether or not subscription usage is available.
- Until the first scan finishes the row is there with a placeholder, at its final height, so the
  popover does not jump.
- A new `--stats` flag prints the 7 days and their total, then exits. It reads the stats file,
  fills missing days in memory from the transcripts, never writes, and ignores the switch.
  `--dump` stays as it is, so `Tests/e2e-liveness-check.sh` (which calls it repeatedly) is not slowed.

### The switch

- "Show 7-Day Stats" in the right-click menu, a checkmark item next to "Show Time Mark". Stored in
  `UserDefaults`, on by default.
- Off: the row is hidden, nothing is scanned and nothing is written. The file stays where it is.
- Back on: refresh at once. Missing days are filled as far as the transcripts reach.

## Approaches considered

- **No file, rescan on every launch.** Least code and nothing to keep in sync. But it re-reads about
  800 MB at every start, history ends where Claude Code's cleanup begins, and the owner asked for a
  local store.
- **Chosen: daily totals for finished days, today recounted live.** The file holds no cursors and no
  dedupe state, because a finished day never changes. That removes every "is the cache still valid"
  question. Cost: each launch re-reads the files changed today, and a first run reads 7 days.
- **Daily totals plus per-file read positions.** Fastest launch, only new bytes are read. But the
  id sets would have to be saved too, or a restart could count a replayed line twice, and a replaced
  or truncated transcript needs its own handling. Too much state for saving a few seconds.
- **One record per message in an append-only log.** Any window and any grouping later. But it grows
  by tens of thousands of lines a week, needs compaction, and answers questions nobody asked.

Calls made by the author, not by the owner: calendar days over the subscription week, sub-agents
included, off means stop collecting and keep the file, the row's place and its bars, tokens shown
as input + output, no write after an incomplete scan, the scan time as a target, `v` bumped by
hand, a separate `--stats` flag.

## Left to the builder

- Type and file names, the `UserDefaults` key, the exact timer intervals within the limits above.
- How the counting loop is shared with `TranscriptParser` (per-day buckets on `Effort`, or the loop
  factored out). It must be one loop, not a copy, and the cards' `Effort` (tools, turns, model)
  must come out unchanged. The stats scan needs its own parser instance, since the cards' instance
  is pruned on every tick to their candidate set (live, recently touched and hook-seeded files).
- When files that can no longer matter are dropped from the in-memory cache.
- Exact layout of the row in one, two and three columns, and the placeholder.
- The projects folder and the stats file path are parameters, so `--selfcheck` runs on temp folders.

## Verification

`swift build`, then `Tests/e2e-liveness-check.sh` still passes unchanged, `--stats` prints sane
numbers on real data, and `--selfcheck` gains checks for:

- one id on two lines on different local days counts once, on the first line's day
- lines on either side of local midnight land in different days
- sub-agent and workflow-agent files are counted
- a stored day is not overwritten by a rescan that finds less; a missing day is filled; an empty day
  is stored as zeros
- a scan with an unreadable file or a missing projects folder writes nothing
- garbage or an unknown `v` in the file reads as empty
- with the switch off, no file is written
- the cards' effort for a sample transcript is the same as before the change

README: add the row and the file to "What it shows" and the data layer section, correct the opening
line (the app now also writes `~/.claude-vitals/stats.json`), and reword the sub-agent note (cards
leave them out, the 7-day row includes them).
