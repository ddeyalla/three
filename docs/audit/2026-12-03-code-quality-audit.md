# Code quality, bugs, performance and security audit (2026-12-03)

Six independent reviewers read the whole codebase (not a diff), each from one angle:

| Reviewer | Scope |
| --- | --- |
| Thermo-nuclear code quality | `Sources/ThreeCore`, `Sources/ThreeCLI` |
| Thermo-nuclear code quality | `Sources/ThreeApp` |
| Correctness (bugs) | Core, CLI, MCP, with every confirmed bug reproduced on a scratch copy of ThreeCore |
| Adversarial (bugs) | App timers, notch, blocking, Chrome extension, native host |
| Performance | Whole repo, with EXPLAIN QUERY PLAN and microbenchmarks on 1-year and 3-year fixtures |
| Security | Extension, native messaging, MCP, scheduled planning, build and signing |

The findings were merged and de-duplicated, and each has a status:

- **Fixed:** confirmed, small to medium, with a clear owning layer.
- **Deferred:** real, but the blast radius or design work needs its own change.
- **Decision:** needs a product decision before code changes.

The [Metrics](#metrics) section defines what we measure and records the baseline. The [Results](#results) section records the numbers after the first round of fixes, and [Deferred items, second round](#deferred-items-second-round) records the round that fixed every item first marked deferred. Rows below that say "fixed (round 2)" were deferred in the first round.

## Bugs

| ID | Sev | Status | Where | Problem |
| --- | --- | --- | --- | --- |
| BUG-CORE-1 | high | fixed | `Operations.swift` `setPlan`, `carry` | Replanning a day soft-deletes an accepted carry copy (it has no session). The source stays `carried`, so the work cannot be reopened, re-carried, or dismissed. Data loss in the normal "plan tomorrow including carry-over" flow. Re-carrying returns the deleted copy as success. |
| BUG-CORE-2 | med | fixed | `Operations.swift` `setPlan` | Replanning soft-deletes tasks marked done without a timer. They vanish from Done, the streak, and completion stats. |
| BUG-CORE-3 | med | fixed | `Operations.swift` `updateTask`, MCP `set_task_status` | Setting status `carried` directly creates no copy and no decision, and strands the task for good. |
| BUG-CORE-4 | med | fixed | `Three.swift` `done` | `three done` on the running task records a focus rating of `okay` that the user never gave (MCP and app record none). It also ends whatever session is running, not necessarily that task's. |
| BUG-CORE-6 | low | fixed | `Capture.swift` `schedule` | Scheduling a dropped task onto its own day returns early and never reopens it, although the error message tells the user to do exactly that. |
| BUG-CORE-7 | low | fixed | `Capture.swift` `parseMinutes` | `1h-30m` parses as 30 minutes and `2h-30m` as 90 minutes. |
| CQ-CORE-12 | low | fixed | `Three.swift` inbox JSON | `three inbox --json` hard-codes `focusedMinutes: 0`. |
| CQ-CORE-14 | low | fixed | `Three.swift` `Tags.id` | Tag lookup does not use `Tag.clean`, so `three tags rename "my tag" x` cannot find the stored `my-tag`. |
| CQ-CORE-4 | low | fixed | `MCP.swift` | MCP `resume` and `extend` do not launch the app (the CLI does), so a resumed block can end with no chime and no reflection. |
| BUG-APP-1 | med | fixed | `AppModel.swift` | Finish → Esc leaves `reflectedBlock` set, so at 0:00 no reflection, chime, or auto-defer appears and the session overruns with no limit. |
| BUG-APP-4 | low | fixed | `AppModel.swift` | After a CLI or MCP pause while Three was closed, a stale "Time's up" banner fires mid-pause. |
| BUG-APP-5 | low | fixed | `Extensions/Chrome/background.js` | A disconnect write can be overtaken by a queued `connected: true`, so the block page hides "not connected". |
| BUG-APP-2 | med | fixed (round 2) | timer reads | PRODUCT §6 says a pause over 15 minutes ends the session as stopped. Nothing implements it, so a forgotten pause blocks scheduled planning and day close until the user stops the timer. It changes every running-session read path and needs its own change. |
| BUG-APP-3 | med | fixed (round 2) | extension | The browser Back button may restore a swept blocked page from the back/forward cache. Needs the `tabs` permission and a real Chrome run. |
| BUG-APP-7 | low | fixed (round 2) | native host | A rule list over 1 MiB stops all state messages. Needs about 4,000 rules with 95-character domains. |
| CQ-CORE-13 | low | fixed (round 2) | `planRow`, `UNIQUE(day)` | A soft-deleted plan makes its day unplannable (`UNIQUE` violation). Only reachable from legacy or hand-edited databases. |
| BUG-CORE-5 | low | decision | `startFocus` | Starting a task from tomorrow's draft commits that draft today and freezes its commitment snapshot early. |
| BUG-APP-6 | low | decision | `Blocker.swift` | Pausing during overrun stretches blocking past the 15-minute bound in PRODUCT §7.1. The code comment says this is intended. |
| — | — | decision | `Reflections.swift`, `Stats.swift` | Auto-deferred reflections store `progress`/`okay`, and Stats counts them as real ratings, which contradicts "no inferred scores". |

## Performance

| ID | Impact | Status | Where | Problem |
| --- | --- | --- | --- | --- |
| PERF-2 | high | fixed | `Models.swift` `DayKey` | `formatter` is a computed `static var`, so every `DayKey(Date)`, `DayKey(String)`, `adding(days:)`, `startDate` and every database or JSON decode of a day builds a new `DateFormatter`, at about 150 to 290 µs each, depending on the run, against under 1 µs with calendar components. This is the root cause of most History, Stats, logbook and tag-summary cost. |
| PERF-6 | med | fixed | `PlanningController.check` via `AppModel.tick` | The 1 Hz tick clears a 1-second throttle on every tick, so the app opens two IMMEDIATE write transactions per second (`claimPlanningRun`, which opens even when planning is disabled, and `takePlanningNotice` on the main actor). That is about 120 writer-lock acquisitions per idle minute, competing with the CLI, MCP and the native host. |
| PERF-1 | high | fixed (round 2) | `Tags.swift` `tagSummaries` | Runs on the main thread on every reload over all history. PERF-2 removes most of the per-row cost. Moving it off the reload path is part of the deferred AppModel work. |
| PERF-3 | high | fixed (round 2) | `AppModel.perform` + `ChangeSignal` | Every action reloads twice (once from `perform`, once from its own Darwin notification). Each reload is about 19 transactions. Coalescing needs a design, because Darwin notify does not say who posted. |
| PERF-4 | med | fixed (round 2) | History, Trends, Day Close views | Reports are keyed on `snapshot.takenAt`, so every reload recomputes them, and detached reads are not cancelled. |
| PERF-5 | med | fixed (round 2) | `Stats.swift` | Aggregation is O(days × events × (1 + tags)). Bucket events by day once. |
| PERF-7 | med | fixed (round 2) | `BlockStore`, `Stats`, `Reflections`, `Tags`, `DayClose` | Full-table scans on paths that run every 15 s and on every reload. Fixing them needs a v13 migration (partial indexes), which needs its own migration review. |
| PERF-8, PERF-9 | low | fixed (round 2) | timeline view, `setPlan`, task lookup | Smaller per-tick and per-call costs. |
| CQ-APP-5 (part) | med | fixed | `ReflectionPanel.swift` | `breakMinutes` reads the database inside a body that re-renders every second. |

## Security

| ID | Sev | Status | Where | Problem |
| --- | --- | --- | --- | --- |
| SEC-4 | low | fixed | `Extensions/Chrome/block.js` | `block.html` is web-accessible to `<all_urls>`, so any site can frame it and clickjack Back to work into closing or navigating the tab. Fix: refuse to run inside a frame. |
| SEC-5 | low | fixed | `MCP.swift`, `PlanningRun.swift` | Resource and helper lookup uses `argv[0]`. When `three` is launched by bare name, that resolves against the current directory, so a cloned repo could serve a fake plan-day guide. `Block.swift` already uses `Bundle.main.executableURL`. |
| SEC-1 | med | decision | `ScheduledPlanning.swift`, `PlanningCommand.swift` | The daily planning command is read from the database and run in a login shell. Anything that can write the database (for example a sandboxed agent with write access to Application Support) gains persistent, unsandboxed execution. Proposed: store a hash of the UI-approved command outside the database and refuse a mismatch. |
| SEC-2 | low | decision | `PlanningController.swift` | The planning agent's working directory is `$HOME`. If the user switches the default read-only sandbox to `workspace-write`, the whole home folder (including the database, see SEC-1) becomes writable. Proposed: a dedicated empty folder. |
| SEC-3 | low | decision | MCP `add_block_rule` | A prompt-injected agent can block Terminal or editors and mark the task strict. The user can still stop the timer. |
| SEC-6 | low | fixed (round 2) | `scripts/bundle.sh` | Ad-hoc signing without hardened runtime. |
| SEC-7 | info | fixed (round 2), one part kept | `Store.swift`, `Blocking.swift` | Database file mode under a custom `THREE_DB`, the `THREE_CHROME_DATA` test hook in release builds, and the extension copy checked by version only. |

The security reviewer found native messaging, the extension's message handling and state parsing, the planning process supervision, SQL parameterization and secrets handling clean.

## Structure (code-judo opportunities)

Every source file is under 1,000 lines. The structural debt is duplication across layers and a god object, not file size.

| ID | Sev | Status | Finding |
| --- | --- | --- | --- |
| CQ-CORE-7 | med | fixed (with BUG-CORE-1) | `status != .dropped && status != .carried` is inlined 7 times. A `TaskStatus.countsTowardPlan` helper keeps the cap, planned minutes, the commitment snapshot, the close summary and History in agreement. Also: the live-plan lookup is inlined 7 times (3 more skip `deletedAt`), and the running-session filter 5 times. |
| CQ-CORE-2 | high | fixed (round 2) | Carry has three entry points with different default destinations (`pushToTomorrow`, `carryForward`, `carryTask`). Collapse to one `carry(_:to:)`. This changes MCP `carry_task` without a date. |
| CQ-CORE-3 | high | fixed (round 2) | The MCP contract is hand-written enum strings, a home-made schema validator and force unwraps (`TaskStatus(rawValue:)!`). Derive the enums from `CaseIterable` and decode one `Decodable` struct per tool. |
| CQ-CORE-5 | med | fixed (round 2) | Read-modify-write across separate transactions: CLI `settings`, step toggle, `tags add` (one transaction per tag). |
| CQ-CORE-6 | med | fixed (round 2) | The "commit a plan" transition is written three times with three different `committedAt` expressions. |
| CQ-CORE-8 | med | fixed (round 2) | Quick-add policy is implemented in both the CLI and the app, and they disagree. Move it to a `Store.capture(_:defaultDay:)`. |
| CQ-CORE-9 | med | partly fixed by PERF-2 | Calendar-date maths is implemented four times (`DayKey`, `canonicalizePlanDates`, `HistoryRange`, Stats helpers). |
| CQ-CORE-10 | med | fixed (round 2) | Three preference blobs, three hand-written stores, two corruption policies and three time-of-day types. |
| CQ-CORE-11 | med | fixed (round 2) | `finishFocus` accepts illegal argument combinations and rejects them only after doing the work. Model the decision in the type. |
| CQ-CORE-15 | low | fixed (round 2), file names kept | Dead public API (`planCommitment(for:)`, `setTags`, `setBlockRule`), files named after something other than their contents, and five writes that bypass the change-signal helper. |
| CQ-APP-1 | high | fixed (round 2) | `AppModel` (708 lines) owns the snapshot cache, navigation, notification scheduling, the reflection state machine and blocking, and three controllers hold `unowned` back-references. Extract `TimerNotificationScheduler`, `ReflectionCoordinator`, `BlockingCoordinator` and `NavigationState`. |
| CQ-APP-3 | high | fixed (round 2) | `model.store` is called from 57 sites in 11 view files. Blocking writes bypass `perform` and use racy read-before-write duplicate checks. |
| CQ-APP-4 | med | fixed (round 2) | One global error string drawn in six places, and callers re-check it instead of using `perform`'s result. The problem row is pasted six times. |
| CQ-APP-6 | med | fixed (round 2) | Blocking domain logic lives in the app target and has drifted from the CLI ("Mon–Fri" vs "Mon-Fri", different overnight test). |
| CQ-APP-7 | med | fixed (round 2) | `TaskViews.swift` (742 lines, 13 types) and `BlockingSettings.swift` (694 lines) should be split. `StepList` and `TagAdder` are the same component. |
| CQ-APP-8 to 12, 14 | low–med | fixed (round 2), except CQ-APP-9 | AppBlocker, AppModel and BlockOverlay are tangled; timer controls are built four times; panel presenters and report loaders are copy-pasted; small teardown gaps; duplicated formatting helpers; design-token drift. |
| CQ-APP-13 | low | fixed | Dead code: `AppModel.allTasks`, `AppModel.task(_:)`, `BlockingState.accessibilityLabel`, and an unreachable `case .openMain`. |

## Metrics

Each metric has a script or test that reproduces it.

| Metric | How it is measured | Why it matters |
| --- | --- | --- |
| Confirmed open bugs (high / med / low) | This document | The user-visible correctness debt |
| Swift tests, extension tests, pass rate | `make test` | Regression safety net |
| Compiler warnings in `make test` | `make test` output | Noise hides real warnings |
| `DayKey` cost, µs per call | Microbenchmark, release (`-O`) | Root cause of read latency |
| History and Stats read medians (ms) | `CONFIG=release ./scripts/bundle.sh`, then `python3 scripts/verification/read-performance.py --output build/verification/non-calendar/<run> --through <today> --samples 5` (frozen 366-day fixture: 1,830 tasks, 4,758 sessions, 12,810 block events) | What the user waits for in the Review sheet and from `three history` / `three stats` |
| Idle write transactions per minute | Code path count: write transactions opened by `AppModel.tick` with no user action | Writer-lock contention with CLI, MCP and the native host, and main-thread stalls |
| Static code health: source files over 500 lines, `try!`, `@unchecked Sendable`, `DateFormatter()` constructions | `scripts/metrics.sh` | Structure and crash-risk trend |

### Baseline (before any fix)

| Metric | Baseline |
| --- | --- |
| Open bugs | 1 high, 6 medium (BUG-APP-3 plausible, not reproduced), 9 low. BUG-CORE-5 needs a product decision before it counts as a bug, so it is not included |
| Tests | 319 Swift (229 core, 90 app) + 22 extension, all passing; `make test` 1 min 47 s |
| Warnings | 5, all in tests (plus linker search-path notices from the toolchain) |
| `DayKey(Date)` / `DayKey(String)` | 229 µs / 290 µs per call in the first run. Re-measured beside the fix, in the run Results uses: 146 / 185 µs |
| History and Stats Store-query medians (frozen 366-day fixture, 5 samples, release) | History month 120 ms, History 366 days 1,694 ms, Stats 28 days 285 ms, Stats 366 days 6,423 ms |
| Same reads through the CLI (parsed) | 164 / 1,746 / 310 / 6,620 ms |
| Same reads through MCP (parsed) | 287 / 3,742 / 471 / 8,497 ms |
| Idle write transactions per minute | about 120 (2 per tick) |
| Static | 60 source files, 15,640 lines; 7 files over 500 lines; 5 `try!`; 3 `@unchecked Sendable`; 7 `DateFormatter()` constructions |

## Results

Measured after all items marked fixed landed, on the same frozen fixture and driver as the baseline.

| Metric | Before | After |
| --- | --- | --- |
| Open bugs from the original findings | 1 high, 6 med, 9 low | 0 high, 2 med (BUG-APP-2; BUG-APP-3, plausible only), 2 low (BUG-APP-7, CQ-CORE-13), all deferred. The independent review below added 1 medium decision and 4 low items |
| Tests | 319 Swift + 22 extension | 340 Swift (246 core, 94 app) + 24 extension, all passing |
| Compiler warnings in tests | 5 | 0 |
| `DayKey` µs per call: init(Date) / init(String) / adding / startDate | 146 / 185 / 332 / 186 | 0.31 / 0.27 / 0.52 / 0.20 (about 470x to 930x) |
| History month, Store query | 120 ms | 4.4 ms (27x) |
| History 366 days, Store query | 1,694 ms | 49 ms (35x) |
| Stats 28 days, Store query | 285 ms | 24 ms (12x) |
| Stats 366 days, Store query | 6,423 ms | 1,075 ms (6x; the rest is PERF-5) |
| CLI parsed (month / 366 / 28 / 366) | 164 / 1,746 / 310 / 6,620 ms | 41 / 231 / 64 / 1,312 ms |
| MCP parsed (month / 366 / 28 / 366) | 287 / 3,742 / 471 / 8,497 ms | 162 / 1,887 / 196 / 3,056 ms (the rest is MCP value encoding) |
| Idle write transactions per minute | about 120 | 0 with scheduled planning off; about 4 with it on |
| Static: files over 500 lines / `try!` / `@unchecked Sendable` / `DateFormatter()` | 7 / 5 / 3 / 7 | 7 / 5 / 3 / 5 (structural items are deferred) |

All four History and Stats reports are identical before and after, once fixture-generated ids and timestamps are set aside. On the final tree, `make test` and all eight integration scripts pass: `test-mcp`, `test-day-close`, `test-history`, `test-stats`, `test-recovery` and `test-planning-supervisor` against the debug `three`, and `test-draft-review` and `test-scheduled-planning` against the debug `Three.app`.

`DayKey` was additionally checked against the old `DateFormatter` implementation with no mismatches over every `yyyy-MM-dd` string from 0000 to 9999 with months 00 to 13 and days 00 to 32, valid or not (4.6 million cases), day arithmetic on every valid day (14.6 million), every time zone across 2024 to 2027 DST transitions (6.6 million), and local midnight for every zone and day 2024 to 2027.

### Independent review of the fixes

A separate reviewer read the combined diff cold. It found no regressions. Its open points:

| Sev | Status | Finding |
| --- | --- | --- |
| med | decision | Deleting an untouched accepted carry copy (Delete or MCP `remove_task`) soft-deletes it, and its source stays `carried`, so the work can't be carried again. `docs/MCP.md` and `scripts/test-mcp.py` treat deletion as intended (the user discarded the work), unlike the silent deletion on replan that BUG-CORE-1 fixed. Decide whether Delete on a copy should drop it instead, so it stays reopenable. |
| low | fixed (round 2) | Reopening a carry-dismissed task (by schedule or status) keeps its `dismissed` decision, so the task can sit in Carry-over with no way to accept it. This existed before; the same-day reopen makes it easier to reach. Clear the decision when reopening. |
| low | fixed (round 2) | A timer request left by a session that ended while Three was closed (for example `three stop`) can still show a stale "Time's up" banner after relaunch. Remove every timer request that isn't the running session's on the first reconcile. |
| low | fixed (round 2) | The reflection's break button label is now refreshed once a minute, so near the long-break threshold it can name a 5-minute break that starts as 15 minutes. Pass the shown minutes through the break continuation. |
| low | decision | Closing a reflection after the block's end (Esc on the automatic 0:00 prompt, or on an early prompt left open past 0:00) leaves the block overrunning with no further prompt or auto-defer. This is the existing design. Decide whether a closed overrun should prompt again. |
| low | fixed (round 2) | A replan that keeps done or partial tasks can now fail as a whole with "too many tasks". The error doesn't say that kept tasks used the slots. |

## Deferred items, second round

Every item first marked deferred was fixed, except the two parts noted below. The work landed in three waves, each verified before the next began.

| Item | What changed |
| --- | --- |
| BUG-APP-2 | A paused session past its 15-minute limit ends as `stopped` at the limit, for every reader: the app, CLI, MCP, the blocker, day close and scheduled planning. Timer reads may write that ending (`docs/MCP.md` says which reads write). |
| BUG-APP-3 | Reproduced first in headless Chrome for Testing with the real host: Back restored the swept page from the back/forward cache with no request. The extension now reloads a tab that finishes loading on a site in force; the rule redirects the reload, and the block page takes that history entry, so Back still leaves. A redirected reload finishes on the block page, so a reloaded tab whose next finished load is a web page again was not redirected and is left alone, however long that load took; any other finished load clears the mark, so a second Back soon after still works. Verified in Chrome for Testing with the real host: one entry, two same-site entries, a trailing-dot host, and a form POST result, which Chrome does not restore from the back/forward cache: Back to it makes a request the rule redirects, with no resubmit prompt. No new permission. Limit: the restored page shows for a moment. |
| BUG-APP-7 | `BrowserState` keeps the oldest rules that fit Chrome's 1 MiB message and 4,000-rule caps and counts the rest in `omittedRules`; `three block status` says so. |
| CQ-CORE-13 | A soft-deleted plan row is revived as a fresh draft (its tasks stay deleted, its stale commitment is dropped), and a closed day is refused. |
| PERF-1, PERF-4 | Tag summaries are read off the main thread, only while the Tags view is open. History, Trends, Tags and Day Close are keyed on the data revision and day; History, Trends and Tags read off the main thread and cancel a superseded read. |
| PERF-3 | Migration v14 adds a one-row `dataRevision` bumped by triggers for app data changes; heartbeat-only `browserClient.seenAt` updates are excluded. The app uses it to skip duplicate change-signal reloads, so an action reloads once, not twice. Timer, recovery, day and day-close transitions still reload on the tick. |
| PERF-5 | Stats buckets events by day and tag once, and works out tag focus once per session. |
| PERF-7 | Migration v13 adds the indexes for the reads that run every reload and every 15 seconds (index-only). |
| PERF-8, PERF-9 | The timeline lays out once per update, `setPlan` reads only the candidate tasks, and `task(matching:)` tries the exact id first. |
| SEC-6 | Release bundles are signed with the hardened runtime. Debug bundles carry only `get-task-allow`, so lldb can attach. |
| SEC-7 | New folders are created 0700 and the database 0600 under any `THREE_DB`, and the extension copy is compared by content, not version. The `THREE_CHROME_DATA` hook is kept on purpose: release-bundle QA uses it. |
| CQ-CORE-2, 6, 11 | One `carry(_:to:)` with a `CarryDestination`, one plan-commit helper, and a `FocusEnding` type that admits only legal continuation and break pairs. The old shims are deleted. MCP and CLI output is unchanged. |
| CQ-CORE-3 | Each MCP tool's input is described once; the `tools/list` schema and the pre-call check both come from it, and every tool decodes its own `Decodable` input. Enums come from `CaseIterable`. Output is byte-identical on a 119-call capture. |
| CQ-CORE-5, 8, 10 | `updatePreferences`, `toggleStep`, `addTags` and quick add (`Store.capture`) each run in one transaction, and the CLI and app both use them. The three preference blobs share one store with an explicit corruption policy per key, and one time-of-day type. |
| CQ-CORE-15 | `planCommitment(for:)` is internal, `setTags` and `setBlockRule` are gone, and every conditional write posts the change signal through `write(signalIf:)`. Files keep their names. |
| CQ-APP-1 | `AppModel` (759 lines) became a façade of 445 + 66 lines over `TimerNotificationScheduler`, `ReflectionCoordinator`, `BlockingCoordinator` and `NavigationState`. No `unowned` reference is left. |
| CQ-APP-3, 4 | Views write only through `perform` or the blocking coordinator. The duplicate-site check runs inside the insert's transaction (six concurrent stores adding one site: exactly one reports it new). One `ProblemRow` replaces six pasted rows; Category settings keeps its own red text so it looks the same. |
| CQ-APP-6 | Blocking facts (`FocusHoursGroup`, `DaySpan`, unblock options) live in Core and serve the CLI and the app. Overnight means `end <= start` everywhere; each surface keeps its own day-range wording. |
| CQ-APP-7, 8, 10 to 12, 14 | `TaskViews` and `BlockingSettings` are split, steps and tags share one add field, the blocker and overlay take a store and closures instead of `AppModel`, one glass panel and one report loader, shutdown stops every observer, formatting lives in `Format.swift`, and spacing uses `Space` tokens. |
| CQ-APP-9 | Not done. The four timer controls differ in button order, labels, widths and shortcuts, so one shared control would visibly change the UI. |
| Review follow-ups | Reopening clears a carry dismissal, stale timer requests are removed on the first reconcile, the break starts at the length the button names, and a refused replan says how many tasks it keeps and how many fit. |

### New findings in this round

| Sev | Finding | Fix |
| --- | --- | --- |
| high | The Chrome native host crashed at launch (`MainActor.assumeIsolated` trap) on `main` and in the installed build, so Chrome blocking never received a state. Crash reports name Chrome as the parent process. | The host runs as an async command on the main actor; `make test` now builds `three` and runs the native host check. |
| med | Two processes opening a brand-new database at once collided ("table already exists", disk I/O errors while switching to WAL), because GRDB's migrator reads applied migrations outside its transaction. Chrome can start two hosts. | `Store.init` holds an exclusive lock on a file beside the database while it creates the file, switches to WAL and migrates. A test opens six stores at once, five rounds; it failed before. |

An independent correctness review of `a696d2b..HEAD` found nothing serious and three low items, all fixed: a retain cycle between the block overlay and the app blocker, the missing reload guard in the extension above, and a failed reload at the pause limit that was not retried.

### Results, second round

Same fixture and driver as the baseline. Read medians measured at 4318d80; later commits changed report views and tag loading, but not the Core `History.swift` or `Stats.swift` query implementations.

| Metric | Baseline | After round 1 | After round 2 |
| --- | --- | --- | --- |
| Open bugs from the original findings | 1 high, 6 med, 9 low | 2 med, 2 low (deferred) | 0. Decisions remain (below) |
| Tests | 319 Swift + 22 extension | 340 Swift + 24 extension | 400 Swift (295 core, 105 app) + 28 extension, all passing, plus 11 native host checks |
| Compiler warnings in tests | 5 | 0 | 0 |
| Stats 366 days, Store query | 6,423 ms | 1,075 ms | 187 ms |
| Stats 28 days, Store query | 285 ms | 24 ms | 15 ms |
| History 366 days / month, Store query | 1,694 / 120 ms | 49 / 4.4 ms | 50 / 4.5 ms |
| CLI parsed (month / 366 / 28 / 366) | 164 / 1,746 / 310 / 6,620 ms | 41 / 231 / 64 / 1,312 ms | 41 / 239 / 54 / 408 ms |
| MCP parsed (month / 366 / 28 / 366) | 287 / 3,742 / 471 / 8,497 ms | 162 / 1,887 / 196 / 3,056 ms | 140 / 1,721 / 163 / 1,991 ms (the rest is MCP value encoding) |
| Reloads per local action / per external change | 2 / 2 | 2 / 2 | 1 / 1 |
| Idle write transactions per minute | about 120 | 0 (planning off) | 0 (planning off) |
| Static: source files / lines | 60 / 15,640 | not recorded | 77 / 16,777 |
| Static: files over 500 lines / `try!` / `@unchecked Sendable` / `DateFormatter()` | 7 / 5 / 3 / 7 | 7 / 5 / 3 / 5 | 4 / 4 / 3 / 3 (counting only standalone `DateFormatter()`; the earlier columns also counted the two `ISO8601DateFormatter()` calls. The review fixes brought it to 2) |

All four History and Stats reports are identical to the baseline once fixture ids and timestamps are set aside, and MCP output is byte-identical on the 119-call capture. On the final tree `make test`, all six CLI integration scripts and both app scripts pass. No file in `ThreeApp` is over 500 lines; the four still over are `Three.swift` (767), `Operations.swift` (760), `MCP.swift` (574) and `Blocker.swift` (559).

### Next, in order of value

1. The product decisions: SEC-1, SEC-2, SEC-3, BUG-CORE-5, BUG-APP-6, placeholder ratings, deleting an accepted carry copy, and Esc after 0:00.
2. MCP value encoding, now most of a year-long History or Stats call through MCP.
3. Split the four files still over 500 lines, and decide whether the four timer controls (CQ-APP-9) should look the same.
4. Install this build (`make install`): the installed native host crashes, so Chrome blocking is off until it is replaced.
