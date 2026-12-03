# Three MCP reference

`three mcp` serves local MCP over newline-delimited JSON-RPC on stdin and stdout. It uses the official [Swift MCP SDK](https://github.com/modelcontextprotocol/swift-sdk) pinned to `0.12.1`. The MCP API version is `1.0.0`, independent of the app release version. The server has no network listener, subprocess CLI adapter, model calls, or calendar permissions.

The app, CLI, and MCP share the same SQLite Store. `THREE_DB` selects another database. Each successful Store write posts the existing Darwin change signal that the app observes. Timer tools launch Three in the background when necessary, except when `THREE_DB` is set. Sounds, notifications, and app blocking still need the native app.

## Client configuration

Replace `/Users/YOUR_NAME/.local/bin/three` with the absolute path to the installed binary. A client does not expand `~` in a command path.

Claude Desktop, Claude Code, and clients with `mcpServers` use this JSON.

```json
{
  "mcpServers": {
    "three": {
      "command": "/Users/YOUR_NAME/.local/bin/three",
      "args": ["mcp"]
    }
  }
}
```

Codex uses this entry in `~/.codex/config.toml`.

```toml
[mcp_servers.three]
command = "/Users/YOUR_NAME/.local/bin/three"
args = ["mcp"]
```

For an isolated client, add `"env": {"THREE_DB": "/absolute/scratch/three.sqlite"}` to the JSON server entry. The equivalent Codex setting is `env = { THREE_DB = "/absolute/scratch/three.sqlite" }`. These configurations change which database the tools edit.

## Input conventions

`tools/list` publishes the complete JSON Schema for every tool. Every tool argument object rejects unknown fields. Optional fields must be omitted rather than set to `null`. Values are type checked without coercion. Task IDs are exact Store UUIDs. Positions and ID prefixes accepted by the human CLI are unsupported in MCP.

Dates accept `today`, `tomorrow`, `yesterday`, or a real local date in `yyyy-MM-dd` format. Session timestamps and output dates use ISO 8601. `scheduled_start` requires a real calendar date, seconds, optional fractional seconds, and either `Z` or a `±HH:mm` timezone offset. It does not accept `24:00` or leap seconds. Categories accept an existing category's ID or case-insensitive name.

A new task has these fields.

| Field | Type | Required | Meaning |
|---|---|---|---|
| `title` | string | yes | Nonempty after trimming whitespace. |
| `category` | string | yes | Existing category name or ID. |
| `block_minutes` | integer | yes | 5 through 480 minutes. |
| `scheduled_start` | string | no | ISO 8601 timestamp. |
| `strict` | boolean | no | Defaults to false. |
| `linear` | string | no | Optional issue reference. No remote lookup occurs. |
| `notes` | string | no | Defaults to empty. |
| `tags` | string array | no | Names. Store creates missing tags. |

## Tools

A `?` marks an optional field. All other fields are required unless a row says otherwise.

| Tool | Fields | Result and behavior |
|---|---|---|
| `get_today` | none | Today's day object. |
| `get_day` | `date` | A day object, including an empty day without a plan. |
| `plan_day` | `date`, `tasks`, `commit?` | `{day, warnings}`. `tasks` is an array of zero through five new tasks. `commit` defaults to false. More than three counted tasks produces a warning. |
| `commit_day` | `date` | `{ok:true}`. Commits an existing draft. It does not write calendar events. |
| `add_task` | `date`, new task fields | The created task record with `createdBy=mcp`. |
| `update_task` | `id`, `title?`, `category?`, `block_minutes?`, `notes?` | `{ok:true}`. Other create fields are unsupported for updates. |
| `remove_task` | `id` | `{ok:true}`. Deletes an untouched task or drops a worked task. Stops its running session. |
| `move_task` | `id`, `index` | `{ok:true}`. Zero-based integer index at least zero. Larger indices append. |
| `set_task_status` | `id`, `status`, `note?` | `{ok:true}`. Status is `todo`, `done`, `partial`, or `dropped`. `carried` is refused: use `carry_task`, which marks the original carried and creates its copy. `note` replaces task notes. Active status requires `start_focus`. |
| `carry_task` | `id`, optional `date` | Accepts unfinished work onto a later date, defaulting to the original plan's next day. Preserves metadata, steps, tags and lineage. Marks the original `carried` without moving its sessions. Closed sources are allowed. Repeats return the same copy, and are refused once that copy was removed. Refuses running or reflection-pending sources and full or closed destinations. |
| `dismiss_carry` | `id` | Durably dismisses unfinished planned work, including a closed source. Creates no task. Repeats return the original decision; prior acceptance conflicts. Reopening the task with `schedule_task` or `set_task_status` clears the dismissal, so it can be carried again. |
| `get_day_close` | `date` | Frozen close summary, or null if none was recorded. Includes original task outcomes, prospective commitment evidence, focus seconds and recorded break decisions. Read-only. |
| `close_day` | `date` | Attempts eligible closure. Returns the saved summary, deferral reason or ineligibility reason. Active focus, reflection and recovery defer closure. No forced close or implicit carry. |
| `schedule_task` | `id`, `date` | `{ok:true}`. Moves a task. Also accepts `date=inbox`. Does not copy it. |
| `list_categories` | none | Category records, including archived categories. |
| `upsert_category` | `id?`, `name?`, `color_hex?`, `archived?` | Without `id`, requires `name` and `color_hex` and returns a new active category. With `id`, edits the existing category and returns `{ok:true}`. Colors use `#RRGGBB`. Cannot archive the last active category. |
| `start_focus` | `task_id?`, `minutes?` | The new session record. Without ID, uses the next open task today. Minutes range from 1 through 480. Store defaults apply when omitted. |
| `pause` | none | `{ok:true}`. Repeating pause on a paused timer is harmless. A pause that reaches 15 minutes ends the session as `stopped` at that mark, with the task left partial, as `stop` would. |
| `resume` | none | `{ok:true}`. Repeating resume on an unpaused timer is harmless. After a pause has reached 15 minutes the session has ended, and `resume` reports "Nothing is running." |
| `stop` | none | `{ok:true}`. Ends a timer without reflection. A focused task becomes partial. |
| `extend` | `minutes` | `{ok:true}`. Adds 1 through 480 minutes. An overrun extends from now. |
| `start_break` | `minutes?` | The new break session. Explicit minutes range from 1 through 120. |
| `finish_focus` | `outcome`, `rating`, `mark_task_done`, `note?` | `{ok:true}`. Outcome is `done`, `progress`, or `stuck`. Rating is 1, 2, or 3. `mark_task_done` is a boolean. Records reflection and ends focus without continuation. |
| `get_status` | none | The running timer summary or `null`. Includes `remainingSeconds`, which is negative during overrun. `null` once a pause has reached 15 minutes. |
| `get_recovery` | none | Shared `RecoveryStatus` with an optional observing gap, pending reviews, affected sessions, saved eligible trim seconds, and sorted unresolved session IDs. Read-only. Manual channel only. |
| `decide_recovery` | `id`, `decision` | Shared `RecoveryGap` after explicit `keep` or `trim`. Requires an exact gap UUID with its original spelling. The first durable decision wins, including contradictory retries. Trim refuses an unreliable clock or an interruption still being observed. Corrects only the saved affected sessions. Manual channel only. |
| `get_carryover` | `date` | Task rows for unfinished planned tasks before the given date, oldest day first. Undated inbox tasks are excluded. Reads do not move tasks. Closed-day work remains read-only. |
| `get_history` | `from`, `to` | Session records, including reflections. Inclusive local start dates. The range must be ordered and span at most 366 days. |
| `get_history_report` | `from`, `to` | Typed month/day/task/session report with empty dates, category totals, and deleted references. Uses the same bounded dates and shared accounting as native History and `three history --from DATE --to DATE --json`. Planned totals are explicitly derived from current task rows. |
| `get_stats` | Optional `from`, `to` | Shared five trends, per-tag values, and bounded streak. Defaults to 28 local dates through today, maximum 366; future ranges are rejected. Ratios include explicit numerators and denominators, with null values when undefined. Prospective commitments define completion and accuracy. Missing ratings, break decisions, historical commitments and blocker coverage remain explicit. Same result as `three stats --from DATE --to DATE --json`. |
| `get_block_status` | none | The existing CLI blocker status object, including reason, rules, focus hours, hits, exceptions, browser connections, and coverage limits. |
| `add_block_rule` | `kind?`, `value` | Blocker status after adding or re-enabling a rule, plus `added: {id, kind, value}` for the rule that now covers the value. Kind is `domain` or `app`; other kinds are refused. Without a kind, Three decides with the same rule as `three block add` and Settings: an existing `.app` at an absolute or `~` path, an installed app's bundle ID, or a reverse-DNS name is an app. Reverse-DNS means three or more parts, the first `com`, `org`, `net`, `io`, `edu`, `gov`, `app`, `dev`, `co` or `me`, and either a capital letter after the first part (`com.apple.Music`) or a last part that isn't a TLD (`com.tinyspeck.slackmacgap`). Everything else, such as `app.zoom.us`, is a domain, because a wrong app rule silently blocks nothing. Pass `kind: app` for other bundle IDs, such as `us.zoom.xos`. A repeated domain may return its covering parent rule without adding a duplicate. |
| `set_task_strict` | `id` | `{ok:true}`. One-way change to strict. Repeats are harmless. No false parameter exists. |

The five-task ceiling counts every live task except dropped and carried tasks. The Store checks additions, moves between days, carry-over, replanning, and status changes inside write transactions. Dropping a task frees a slot. Reopening it requires another free slot. A carried task cannot reopen because its copy already exists.

A draft `plan_day` refuses committed and closed plans before changing rows. Explicit `commit=true` replanning can replace untouched tasks on a committed day. Untouched means `todo`, with no session history, and not an accepted carry-over copy. Every other task remains: worked, done, partial, dropped and carried tasks, and carried-in copies. Retained tasks other than dropped and carried ones count toward five. A closed day cannot be edited or reopened. Starting focus commits a draft. Only one timer runs at a time. A focus start can end an existing break, but cannot replace another focus session.

An upgrade normalizes date spellings accepted by older CLI versions. If two stored spellings identify one day, it retains the canonical plan ID when possible and merges tasks without losing sessions, steps, or tags. The more restrictive live plan status wins. A historical collision can expose more than five existing tasks. No task is discarded or moved automatically, and new admissions remain blocked until there is room. Removing a carried original is refused so its copied work cannot be duplicated by reopening it. Checklist and tag edits also respect closed and deleted tasks.

Mutations are not globally replay-safe. Repeating `add_task` creates another task. Repeating a draft `plan_day` replaces untouched rows with new IDs. Read the result after an uncertain write before retrying. The Store makes each write atomic and preserves session history. It does not provide a client idempotency key.

## Results and resources

### Scheduled planning channel

The app's local planning runner supplies `THREE_PLANNING_RUN`, `THREE_PLANNING_DATE`, and an absolute `THREE_DB` to its MCP helper. A partial or malformed environment fails startup. The run must exist, remain active, and match today's local target date and deadline.

This mode retains exactly eight tools. They are `get_today`, `get_day`, `plan_day`, `list_categories`, `get_status`, `get_carryover`, `get_history`, and `get_block_status`. It refuses every other registered name even when called directly, including `get_recovery`, `decide_recovery`, `get_stats`, `get_history_report`, and day-close tools. `plan_day` requires the exact target date, at least one task, and `commit=false`. It creates one new draft with source `routine`. Existing plans, running timers, a prior draft write, expiry, or a completed claim refuse the write atomically. No commit or timer tool is exposed in this mode.

The normal MCP channel retains the manual tools listed above. The configured shell command is trusted and can invoke other programs or channels. This protocol restriction does not sandbox its external actions. See [Scheduled planning](scheduled-planning.md) for settings, limits, crash recovery, and fixture verification.

Successful tool results contain one text content item with JSON and `isError=false`. Output object keys use the Store's existing camelCase names. Input tool fields use snake_case as listed above.

A day object contains `date`, `plan`, `tasks`, `sessions`, `running`, `runningTask`, `takenAt`, and `plannedMinutes`. Optional nil properties are omitted. Each task row contains its complete `task` and `category` records, `focusedSeconds`, `steps`, and `tags`. `plan.source` and `task.createdBy` preserve provenance. Dropped and carried rows remain available in these reads.

`get_status` returns `id`, `kind`, optional `taskId`, `startedAt`, `plannedEnd`, `paused`, and `remainingSeconds`. A session returned by history or a timer mutation contains the Store session fields, including optional `outcome`, `focusRating`, `note`, and the `reflectionPending` flag.

Reads that report the timer or sessions (`get_today`, `get_day`, `get_status`, `get_block_status`, `get_history`, `get_history_report` and `get_stats`) first persist the end of a pause that has passed 15 minutes, as `stop` would. That is the only write they make, and only when such a pause exists.

`get_recovery` returns the existing Core `RecoveryStatus`. `observing` is omitted when no interruption is open. `reviews` contains ordered `{gap,sessions}` records. Each session review contains the complete `session`, optional `taskTitle`, and saved `eligibleSeconds`. `unresolvedSessionIDs` is a sorted array. Gap states are `observing`, `review`, `notRequired`, `kept`, and `trimmed`. A decision returns the gap with its saved state and optional `decidedAt`. An unknown gap fails with `invalid_input`. A retry on a settled gap returns its original result. A `notRequired` gap stays unchanged. Status reads neither close an observing gap nor decide it.

The human CLI exposes the same results through `three recovery --json` and `three recovery-decide ID --decision keep|trim --json`. Decisions have no default. Keep preserves recorded work. Trim subtracts the saved eligible absence once through `Session.elapsed`, so History, Stats, and task totals share the correction. An ended session stays ended. A newer timer stays unchanged. Unresolved recovery defers day-close at the Store boundary. Native sleep and lock observation belongs to the app. No public MCP tool or CLI command simulates physical events.

`resources/list` publishes two resources. `three://today` returns the same JSON day object as `get_today`. `three://plan-day-guide` returns the bundled `Resources/PlanDay.md` as markdown. Resources have no subscriptions or change notifications. Read them again after edits.

## Errors and unsupported operations

Tool failures return `isError=true` with one text item containing `{code,message}`. Domain error messages are at most 512 characters. Unexpected failures return a generic message and write a fixed diagnostic to stderr. Request contents and database errors are not logged. Stdout contains protocol messages only. SDK transport logging stays disabled.

| Code | Meaning |
|---|---|
| `invalid_input` | A field has the wrong type or value, a required field is missing, an unknown field is present, or a lifecycle guard refuses the change. |
| `too_many_tasks` | The write would exceed five counted tasks. When a `plan_day` replan fails because the tasks it keeps already use slots, the message says how many it keeps and how many new tasks still fit. |
| `no_such_task` | The exact task ID is missing or deleted. |
| `no_such_category` | The category does not exist. |
| `no_running_session` | The timer operation has no applicable running session. |
| `already_running` | A focus timer already runs. |
| `nothing_to_start` | No open task exists today. |
| `block_rule_error` | A domain or bundle ID is invalid, unsupported, or exceeds the existing rule limit. |
| `unknown_tool` | The tool does not exist or is unsupported. |
| `internal_error` | An unexpected Store or encoding failure occurred. |

Invalid `tools/call` or `resources/read` parameter envelopes return JSON-RPC `-32602`. An unknown resource also returns `-32602`. The SDK handles malformed JSON with `-32700` and unknown methods with `-32601`. SDK `0.12.1` uses a generated response ID when malformed input has no recoverable request ID. Resource read failures return `-32603` without database details.

`get_meetings`, free-time calculations, calendar writes, and `block_now` are unsupported. `get_history` preserves its session-array response; detailed history and trends have explicit read operations. Manual timed blocking has no Store lifecycle, so no tool exposes it. There are no blocker removal, disable, exception, rule replacement, focus-hours reduction, or strictness-loosening tools. Human blocker controls remain in the app.

## Verification

The standalone protocol check builds no app window, launches no installed app, and uses a disposable `THREE_DB` under this checkout's `build` directory.

```sh
./scripts/swift.sh build --product three
python3 scripts/test-mcp.py --binary "$(./scripts/swift.sh build --show-bin-path)/three"
./scripts/swift.sh test --filter ThreeCoreTests
```

After packaging with `./scripts/bundle.sh`, `python3 scripts/test-recovery.py --binary build/Three.app/Contents/Helpers/three` checks explicit recovery decisions and shared History/Stats accounting through the packaged helper. It uses disposable recovery fixtures and launches no app.

`scripts/test-mcp.py` verifies real initialize, list, call and resource messages; malformed and unknown input; repeated reads; persistence across restart; cross-process CLI reads and writes; the Darwin signal used by the app; transaction rollback; two-server five-task and timer admission; focus controls; category edits; carry-over with steps and tags; and tightening-only blocker operations. It does not prove a native window refresh, physical menu bar, notification delivery, Chrome redirects, or app hiding.

SwiftPM builds `Three_ThreeCLI.bundle` beside `three`. Distribution must preserve that resource bundle beside the CLI or in the bundle resource location. BPRO-398 owns app packaging and installation of the canonical planning guide.
