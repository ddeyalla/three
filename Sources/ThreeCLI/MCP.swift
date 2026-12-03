import ArgumentParser
import Foundation
import MCP
import ThreeCore

struct MCPCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(commandName: "mcp", abstract: "Serve Three tools and resources over stdio.")

    func run() async throws {
        do {
            let context = try ScheduledPlanningContext(environment: ProcessInfo.processInfo.environment)
            let adapter = ThreeMCP(store: try store(), scheduled: context)
            if let context { try adapter.store.validateScheduledContext(context) }
            let server = Server(name: "three", version: "1.0.0",
                                instructions: "Read three://plan-day-guide. Propose drafts with commit=false for human review. Calendar, free time and manual blocking are unsupported.",
                                capabilities: .init(resources: .init(), tools: .init()))
            await server.withMethodHandler(ListTools.self) { _ in .init(tools: adapter.definitions) }
            await server.withMethodHandler(ValidatedMethod<CallTool>.self) { parameters in
                let params = try parameters.requireValue()
                return adapter.call(name: params.name, arguments: params.arguments ?? [:])
            }
            await server.withMethodHandler(ListResources.self) { _ in
                .init(resources: [
                    Resource(name: "Today", uri: "three://today", mimeType: "application/json"),
                    Resource(name: "Plan the day", uri: "three://plan-day-guide", mimeType: "text/markdown"),
                ])
            }
            await server.withMethodHandler(ValidatedMethod<ReadResource>.self) { parameters in
                let params = try parameters.requireValue()
                switch params.uri {
                case "three://today":
                    do {
                        return .init(contents: [.text(try mcpJSON(MCPDay(try adapter.store.snapshot())), uri: params.uri, mimeType: "application/json")])
                    } catch { throw MCPError.internalError("Could not read today.") }
                case "three://plan-day-guide":
                    guard let url = planDayGuideURL(),
                          let text = try? String(contentsOf: url, encoding: .utf8) else {
                        throw MCPError.internalError("Planning guide is unavailable.")
                    }
                    let scheduledGuide = context.map { "\n\nScheduled mode targets \($0.day.rawValue). Only reads and one plan_day with commit=false are permitted. Do not carry, edit, drop, commit, or start focus. If context is insufficient, explain what is missing and leave the day unchanged.\n" } ?? ""
                    return .init(contents: [.text(text + scheduledGuide, uri: params.uri, mimeType: "text/markdown")])
                default: throw MCPError.invalidParams("Unknown resource URI.")
                }
            }
            try await server.start(transport: StdioTransport())
            await server.waitUntilCompleted()
            await server.stop()
        } catch {
            throw ValidationError("MCP server could not start. Check the database path and permissions.")
        }
    }
}

private func planDayGuideURL() -> URL? {
    // The real executable, not argv[0]: run through PATH, argv[0] is just "three" and resolves against the cwd.
    let executableDirectory = Bundle.main.executableURL?.resolvingSymlinksInPath().deletingLastPathComponent()
    let directories = [Bundle.main.resourceURL, Bundle.main.bundleURL, executableDirectory,
                       executableDirectory?.deletingLastPathComponent().appendingPathComponent("Resources")].compactMap { $0 }
    for directory in directories {
        if let bundle = Bundle(url: directory.appendingPathComponent("Three_ThreeCLI.bundle")),
           let url = bundle.url(forResource: "PlanDay", withExtension: "md") { return url }
    }
    return nil
}

private enum ValidatedMethod<Base: MCP.Method>: MCP.Method {
    static var name: String { Base.name }
    typealias Result = Base.Result
    struct Parameters: Codable, Hashable, Sendable {
        let value: Base.Parameters?
        init(from decoder: Decoder) throws { value = try? Base.Parameters(from: decoder) }
        func encode(to encoder: Encoder) throws { try value.encode(to: encoder) }
        func requireValue() throws -> Base.Parameters {
            guard let value else { throw MCPError.invalidParams("Invalid parameters for \(Base.name).") }
            return value
        }
    }
}

private enum MCPTool: String, CaseIterable {
    case getToday = "get_today", getDay = "get_day", planDay = "plan_day", commitDay = "commit_day"
    case addTask = "add_task", updateTask = "update_task", removeTask = "remove_task", moveTask = "move_task"
    case setTaskStatus = "set_task_status", carryTask = "carry_task", scheduleTask = "schedule_task"
    case listCategories = "list_categories", upsertCategory = "upsert_category"
    case startFocus = "start_focus", pause, resume, stop, extend, startBreak = "start_break", finishFocus = "finish_focus"
    case getStatus = "get_status", getCarryover = "get_carryover", getHistory = "get_history"
    case getHistoryReport = "get_history_report"
    case getStats = "get_stats"
    case getRecovery = "get_recovery", decideRecovery = "decide_recovery"
    case getDayClose = "get_day_close", closeDay = "close_day", dismissCarry = "dismiss_carry"
    case getBlockStatus = "get_block_status", addBlockRule = "add_block_rule", setTaskStrict = "set_task_strict"

    private var spec: (text: String, fields: [Field.Property], required: [String], readOnly: Bool) {
        switch self {
        case .getToday:
            ("Read today's plan, task details, sources and sessions. Calendar and free time are unsupported.", [], [], true)
        case .getDay:
            ("Read a local day's plan and sessions.", [("date", .date)], ["date"], true)
        case .planDay:
            ("Replace untouched tasks in a draft. Defaults to commit=false for human review. Committed days require explicit commit=true replanning. Closed days are immutable. Untouched means todo, never focused and not carried in. Worked, done, partial, dropped and carried tasks and accepted carry-over copies remain; all but dropped and carried count toward five. Do not re-add carried work. Warns above three.", [("date", .date), ("tasks", .array(of: .task, maxItems: Rules.maxTasks)), ("commit", .boolean(default: false))], ["date", "tasks"], false)
        case .commitDay:
            ("Commit a draft only on the person's request. No calendar events are written before v0.5.", [("date", .date)], ["date"], false)
        case .addTask:
            ("Add a task to a day. Uses source=mcp and enforces five tasks.", Field.taskProperties + [("date", .date)], ["date", "title", "category", "block_minutes"], false)
        case .updateTask:
            ("Edit supported fields on a live task. Use separate tools for status, ordering, scheduling and strictness.", [("id", .id), ("title", .string()), ("category", .string()), ("block_minutes", .blockMinutes), ("notes", .string())], ["id"], false)
        case .removeTask:
            ("Remove an untouched task or drop a worked task, preserving focus history. Ends its running session.", [("id", .id)], ["id"], false)
        case .moveTask:
            ("Move a task within its plan using a zero-based index. Indices beyond the list append.", [("id", .id), ("index", .integer(minimum: 0))], ["id", "index"], false)
        case .setTaskStatus:
            ("Set todo, done, partial or dropped, with optional task notes. Active requires start_focus. To move work to a later day use carry_task, which marks the original carried and creates its copy. Closed days and deleted tasks cannot reopen.", [("id", .id), ("status", .oneOf(StatusInput.settable)), ("note", .string())], ["id", "status"], false)
        case .carryTask:
            ("Accept open work onto a later date, defaulting to its plan's next day. Copies metadata, steps and tags with lineage and preserves source sessions. Closed sources are allowed. Repeats return the same copy. Refuses pending reflections, running tasks and full or closed destinations.", [("id", .id), ("date", .date)], ["id"], false)
        case .dismissCarry:
            ("Dismiss unfinished planned work, including a closed source, without creating another task. Durable and safe to repeat. Conflicts with prior acceptance.", [("id", .id)], ["id"], false)
        case .getDayClose:
            ("Read the frozen day-close summary, or null when none was saved. Includes original outcomes, commitment evidence, focus and known break decisions. Does not close a day.", [("date", .date)], ["date"], true)
        case .closeDay:
            ("Check and close an eligible committed day. Defers active focus, reflection and recovery. Repeats return the saved summary. Never creates tomorrow's tasks or changes a timer.", [("date", .date)], ["date"], false)
        case .scheduleTask:
            ("Move a task to a day, or to the inbox with date=inbox. Refuses running, deleted and carried tasks and closed days.", [("id", .id), ("date", .string(description: "today, tomorrow, yesterday, yyyy-MM-dd, or inbox"))], ["id", "date"], false)
        case .listCategories:
            ("Read categories, including archived ones.", [], [], true)
        case .upsertCategory:
            ("Create with name and color_hex. Update an existing category by exact id, including archive state. Omitting id always creates.", [("id", .id), ("name", .string()), ("color_hex", .string(pattern: "^#[0-9A-Fa-f]{6}$")), ("archived", .boolean())], [], false)
        case .startFocus:
            ("Start focus on an exact task id, or the next open task today. Commits a draft and ends a running break. Refuses a second focus timer. Launches Three outside scratch databases.", [("task_id", .id), ("minutes", .integer(1...480))], [], false)
        case .pause, .resume, .stop:
            ("\(rawValue.capitalized) the running timer. Stop leaves a focused task partial. Fails when nothing runs.", [], [], false)
        case .extend:
            ("Add minutes to the running timer. Overruns extend from now.", [("minutes", .integer(1...480))], ["minutes"], false)
        case .startBreak:
            ("Start a break using Store defaults or explicit minutes. Refuses a running focus session.", [("minutes", .integer(1...120))], [], false)
        case .finishFocus:
            ("Finish the current focus session with reflection. Does not start another session.", [("outcome", .oneOf(Outcome.allCases)), ("rating", .integer(in: FocusRating.allCases.map(\.rawValue))), ("note", .string()), ("mark_task_done", .boolean())], ["outcome", "rating", "mark_task_done"], false)
        case .getStatus:
            ("Read the running timer and remaining seconds, or null.", [], [], true)
        case .getRecovery:
            ("Read observed interruptions and pending Keep or Trim reviews with affected sessions and eligible seconds. Does not observe events, decide, or change timers. Manual channel only.", [], [], true)
        case .decideRecovery:
            ("Explicitly keep recorded work or trim the saved eligible absence for an exact gap UUID. The first durable decision wins across retries. Unreliable clocks permit Keep only. Never changes a newer timer. Manual channel only.", [("id", .recoveryID), ("decision", .oneOf(RecoveryDecision.allCases))], ["id", "decision"], false)
        case .getCarryover:
            ("Read unfinished planned tasks before date. Excludes undated inbox tasks. Does not move anything.", [("date", .date)], ["date"], true)
        case .getHistory:
            ("Read sessions and reflections by inclusive local start date. At most 366 days. No calendar or trend model is implied.", [("from", .date), ("to", .date)], ["from", "to"], true)
        case .getHistoryReport:
            ("Read shared month/day/task/session history with focus and derived planned totals. Includes empty dates and deleted references. Inclusive local start dates, at most 366 days. Does not modify records.", [("from", .date), ("to", .date)], ["from", "to"], true)
        case .getStats:
            ("Read shared daily focus/average, weekly commitment completion, actual/planned accuracy, recorded focus quality, block rates, per-tag values and bounded streak. Defaults to 28 local dates through today, maximum 366; no future dates. Denominators, partial periods, coverage and missing evidence are explicit. Read-only.", [("from", .date), ("to", .date)], [], true)
        case .getBlockStatus:
            ("Read current blocker policy, rules, focus hours, today's hits and browser coverage.", [], [], true)
        case .addBlockRule:
            ("Tighten blocking by adding or re-enabling a domain or app rule. Omit kind to let Three decide: a .app path, an installed app's bundle ID, or reverse-DNS like com.apple.Music is an app; anything else, like app.slack.com, is a domain. Repeats return the covering rule. Never removes, disables or grants exceptions.", [("kind", .oneOf(BlockRuleKind.allCases)), ("value", .string())], ["value"], false)
        case .setTaskStrict:
            ("Mark a live task strict. One-way and safe to repeat. No false or disable parameter exists.", [("id", .id)], ["id"], false)
        }
    }

    /// The input contract every call is checked against before it runs.
    var input: Field {
        let spec = spec
        return .object(spec.fields, required: spec.required)
    }

    var definition: Tool {
        let spec = spec
        return Tool(name: rawValue, description: spec.text, inputSchema: input.json,
                    annotations: .init(readOnlyHint: spec.readOnly, openWorldHint: false))
    }
}

/// One tool input: the JSON Schema published in tools/list and the check run before a call. Both come from
/// this one description, so what agents are told and what the server accepts cannot drift apart. The check
/// covers the keywords the schemas use; `format`, `default` and `description` only inform.
private struct Field: Sendable {
    typealias Property = (name: String, field: Field)

    indirect enum Kind: Sendable {
        case string, integer, boolean
        case array(Field)
        case object([Property], required: [String])
    }

    let kind: Kind
    var allowed: [Value]?
    var minLength: Int?
    var pattern: String?
    var format: String?
    var minimum: Int?
    var maximum: Int?
    var minItems: Int?
    var maxItems: Int?
    var defaultValue: Value?
    var description: String?

    static func string(minLength: Int? = nil, pattern: String? = nil, format: String? = nil, description: String? = nil) -> Field {
        Field(kind: .string, minLength: minLength, pattern: pattern, format: format, description: description)
    }

    /// A string that must be one of `choices`, listed in their declared order.
    static func oneOf<Choice: RawRepresentable>(_ choices: some Sequence<Choice>) -> Field where Choice.RawValue == String {
        .oneOf(choices.map(\.rawValue))
    }

    static func oneOf(_ choices: [String]) -> Field { Field(kind: .string, allowed: choices.map(Value.string)) }

    static func integer(minimum: Int? = nil, maximum: Int? = nil) -> Field {
        Field(kind: .integer, minimum: minimum, maximum: maximum)
    }

    static func integer(_ range: ClosedRange<Int>) -> Field { .integer(minimum: range.lowerBound, maximum: range.upperBound) }

    /// An integer from the smallest to the largest of `values`.
    static func integer(in values: [Int]) -> Field { .integer(minimum: values.min(), maximum: values.max()) }

    static func boolean(default value: Bool? = nil, only allowed: Bool? = nil) -> Field {
        Field(kind: .boolean, allowed: allowed.map { [.bool($0)] }, defaultValue: value.map(Value.bool))
    }

    static func array(of items: Field, minItems: Int? = nil, maxItems: Int? = nil) -> Field {
        Field(kind: .array(items), minItems: minItems, maxItems: maxItems)
    }

    static func object(_ properties: [Property], required: [String]) -> Field {
        Field(kind: .object(properties, required: required))
    }

    static let id = Field.string(minLength: 1, description: "Exact Store UUID, never a list position or prefix.")
    static let recoveryID = Field.string(pattern: "^[0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{12}$",
                                         description: "Exact recovery gap UUID from get_recovery. Preserve its spelling.")
    static let date = Field.string(description: "today, tomorrow, yesterday, or a real yyyy-MM-dd local date.")
    static let blockMinutes = Field.integer(5...480)
    static let taskProperties: [Property] = [
        ("title", .string(minLength: 1)), ("category", .string()), ("block_minutes", .blockMinutes),
        ("scheduled_start", .string(pattern: #"^[0-9]{4}-[0-9]{2}-[0-9]{2}T(?:[01][0-9]|2[0-3]):[0-5][0-9]:[0-5][0-9](?:\.[0-9]+)?(?:Z|[+-](?:[01][0-9]|2[0-3]):[0-5][0-9])$"#, format: "date-time")),
        ("strict", .boolean()), ("linear", .string()), ("notes", .string()), ("tags", .array(of: .string())),
    ]
    static let task = Field.object(taskProperties, required: ["title", "category", "block_minutes"])

    var json: Value {
        var schema: [String: Value]
        switch kind {
        case .string: schema = ["type": "string"]
        case .integer: schema = ["type": "integer"]
        case .boolean: schema = ["type": "boolean"]
        case .array(let items): schema = ["type": "array", "items": items.json]
        case .object(let properties, let required):
            schema = ["type": "object", "properties": .object(Dictionary(properties.map { ($0.name, $0.field.json) }) { $1 }),
                      "required": .array(required.map(Value.string)), "additionalProperties": false]
        }
        if let allowed { schema["enum"] = .array(allowed) }
        if let minLength { schema["minLength"] = .int(minLength) }
        if let pattern { schema["pattern"] = .string(pattern) }
        if let format { schema["format"] = .string(format) }
        if let minimum { schema["minimum"] = .int(minimum) }
        if let maximum { schema["maximum"] = .int(maximum) }
        if let minItems { schema["minItems"] = .int(minItems) }
        if let maxItems { schema["maxItems"] = .int(maxItems) }
        if let defaultValue { schema["default"] = defaultValue }
        if let description { schema["description"] = .string(description) }
        return .object(schema)
    }

    /// Refuses `value` naming the field at fault: an object's own name for unknown or missing keys, the array's
    /// name for any of its items, and otherwise the property. Properties are checked in schema order.
    func check(_ value: Value, field name: String = "arguments") throws {
        let invalid = ThreeError.invalid("Invalid field \(name). See tools/list for supported fields and types.")
        if let allowed, !allowed.contains(value) { throw invalid }
        switch kind {
        case .object(let properties, let required):
            guard let object = value.objectValue,
                  object.keys.allSatisfy({ key in properties.contains { $0.name == key } }),
                  required.allSatisfy({ object[$0] != nil }) else { throw invalid }
            for property in properties {
                if let item = object[property.name] { try property.field.check(item, field: property.name) }
            }
        case .string:
            guard let string = value.stringValue, string.count >= minLength ?? 0 else { throw invalid }
            if let pattern, string.range(of: pattern, options: .regularExpression) != string.startIndex..<string.endIndex {
                throw invalid
            }
        case .integer:
            guard let integer = value.intValue, integer >= minimum ?? .min, integer <= maximum ?? .max else { throw invalid }
        case .boolean:
            guard value.boolValue != nil else { throw invalid }
        case .array(let items):
            guard let array = value.arrayValue, array.count >= minItems ?? 0, array.count <= maxItems ?? .max else { throw invalid }
            for item in array { try items.check(item, field: name) }
        }
    }
}

private struct ThreeMCP: Sendable {
    let store: Store
    let scheduled: ScheduledPlanningContext?

    var tools: [MCPTool] {
        scheduled == nil ? MCPTool.allCases : [.getToday, .getDay, .planDay, .listCategories, .getStatus, .getCarryover, .getHistory, .getBlockStatus]
    }

    var definitions: [Tool] {
        tools.map { tool in
            guard tool == .planDay, let scheduled else { return tool.definition }
            let input = Field.object([("date", .oneOf([scheduled.day.rawValue])), ("tasks", .array(of: .task, minItems: 1, maxItems: Rules.maxTasks)),
                                      ("commit", .boolean(only: false))], required: ["date", "tasks"])
            return Tool(name: tool.rawValue, description: "Create one draft for \(scheduled.day). Preserves all existing plans. Never commits or starts a timer.",
                        inputSchema: input.json, annotations: .init(readOnlyHint: false, openWorldHint: false))
        }
    }

    func call(name: String, arguments: [String: Value]) -> CallTool.Result {
        guard let tool = MCPTool(rawValue: name) else { return failure("unknown_tool", "Unknown or unsupported tool.") }
        do {
            guard tools.contains(tool) else { return failure("scheduled_only", "Scheduled mode permits reads and draft creation only.") }
            if let scheduled { try store.validateScheduledContext(scheduled) }
            // Scheduled plan_day is held to the ordinary contract here and to its narrower one in perform.
            try tool.input.check(.object(arguments))
            return try perform(tool, MCPInput(arguments: arguments))
        } catch let error as ThreeError {
            let code: String = switch error {
            case .tooManyTasks, .replanFull: "too_many_tasks"
            case .noSuchTask: "no_such_task"
            case .noSuchCategory: "no_such_category"
            case .noRunningSession: "no_running_session"
            case .alreadyRunning: "already_running"
            case .nothingToStart: "nothing_to_start"
            case .invalid: "invalid_input"
            }
            return failure(code, String(error.localizedDescription.prefix(512)))
        } catch let error as BlockError {
            return failure("block_rule_error", String(error.localizedDescription.prefix(512)))
        } catch {
            FileHandle.standardError.write(Data("three mcp: operation failed.\n".utf8))
            return failure("internal_error", "Operation failed. Check the database and try again.")
        }
    }

    private func perform(_ tool: MCPTool, _ input: MCPInput) throws -> CallTool.Result {
        switch tool {
        case .getToday: return try result(MCPDay(store.snapshot()))
        case .getDay: return try result(MCPDay(store.snapshot(for: parsePlanDay(input(DateInput.self).date))))
        case .planDay:
            let plan = try input(PlanDayInput.self)
            let day = try parsePlanDay(plan.date)
            let tasks = try plan.tasks.map { try $0.newTask() }
            if let scheduled {
                guard plan.date == scheduled.day.rawValue, day == scheduled.day, plan.commit != true else {
                    return failure("scheduled_only", "Scheduled mode only creates an uncommitted draft for its target date.")
                }
                try store.createScheduledDraft(tasks, context: scheduled)
            } else {
                try store.setPlan(tasks, day: day, source: .mcp, commit: plan.commit ?? false)
            }
            let snapshot = try store.snapshot(for: day)
            return try result(MCPPlanResult(day: MCPDay(snapshot), warnings: snapshot.activeTaskCount > Rules.idealTasks ? ["More than three tasks are planned. Leave room for buffer."] : []))
        case .commitDay: try store.commit(day: parsePlanDay(input(DateInput.self).date))
        case .addTask:
            let task = try input(TaskInput.self)
            return try result(store.addTask(task.newTask(), day: parsePlanDay(input(DateInput.self).date), source: .mcp))
        case .updateTask:
            let edit = try input(UpdateTaskInput.self)
            try store.updateTask(edit.id, title: edit.title, category: edit.category, blockMinutes: edit.blockMinutes, notes: edit.notes)
        case .removeTask: try store.removeTask(input(IDInput.self).id)
        case .moveTask:
            let move = try input(MoveTaskInput.self)
            try store.moveTask(move.id, to: move.index)
        case .setTaskStatus:
            let change = try input(StatusInput.self)
            try store.updateTask(change.id, status: change.status, notes: change.note)
        case .carryTask:
            let carry = try input(CarryInput.self)
            return try result(store.carry(carry.id, to: carry.date.map { CarryDestination.day(try parsePlanDay($0)) } ?? .dayAfterPlan))
        case .dismissCarry: return try result(store.dismissCarry(input(IDInput.self).id))
        case .getDayClose: return try result(store.dayCloseSummary(for: parsePlanDay(input(DateInput.self).date)))
        case .closeDay: return try result(store.closeDay(parsePlanDay(input(DateInput.self).date)))
        case .scheduleTask:
            let move = try input(ScheduleInput.self)
            try store.schedule(move.id, on: move.date == "inbox" ? nil : parsePlanDay(move.date))
        case .listCategories: return try result(store.categories())
        case .upsertCategory:
            let category = try input(CategoryInput.self)
            if let id = category.id {
                try store.updateCategory(id, name: category.name, colorHex: category.colorHex, archived: category.archived)
            } else {
                guard category.archived != true else { throw ThreeError.invalid("Create an active category before archiving it.") }
                guard let name = category.name else { throw ThreeError.invalid("Missing string field name.") }
                guard let colorHex = category.colorHex else { throw ThreeError.invalid("Missing string field color_hex.") }
                return try result(store.addCategory(name: name, colorHex: colorHex))
            }
        case .startFocus:
            let start = try input(StartFocusInput.self)
            let session = try store.startFocus(taskId: start.taskId, minutes: start.minutes)
            ensureAppRunning()
            return try result(session)
        case .pause: try store.pause()
        case .resume:
            try store.resume()
            ensureAppRunning()
        case .stop: try store.stop()
        case .extend:
            try store.extend(minutes: input(ExtendInput.self).minutes)
            ensureAppRunning()
        case .startBreak:
            let session = try store.startBreak(minutes: input(BreakInput.self).minutes)
            ensureAppRunning()
            return try result(session)
        case .finishFocus:
            let finish = try input(FinishFocusInput.self)
            try store.finishFocus(outcome: finish.outcome, rating: finish.rating, note: finish.note, markTaskDone: finish.markTaskDone)
        case .getStatus: return try result(dayJSON(store.snapshot()).running)
        case .getRecovery: return try result(store.recoveryStatus())
        case .decideRecovery:
            let decision = try input(RecoveryInput.self)
            return try result(store.decideRecovery(decision.id, decision: decision.decision))
        case .getCarryover: return try result(store.carryover(before: parsePlanDay(input(DateInput.self).date)).map(MCPTask.init))
        case .getHistory:
            let range = try input(RangeInput.self)
            return try result(store.history(from: parsePlanDay(range.from), through: parsePlanDay(range.to)))
        case .getHistoryReport:
            let range = try input(RangeInput.self)
            return try result(store.historyReport(from: parsePlanDay(range.from), through: parsePlanDay(range.to)))
        case .getStats:
            let range = try input(OpenRangeInput.self)
            return try result(store.stats(from: range.from.map(parsePlanDay), through: range.to.map(parsePlanDay)))
        case .getBlockStatus: return try result(BlockStatusJSON(store.blockStatus(), now: Date()))
        case .addBlockRule:
            let rule = try input(BlockRuleInput.self)
            let target: BlockTarget = switch rule.kind {
            case nil: try BlockTarget(classifying: rule.value, isInstalledApp: isInstalledApp)
            case .domain?: .domain(try BlockDomain(parsing: rule.value))
            case .app?: try BlockTarget(app: rule.value)
            }
            let added = try store.addBlockRule(target)
            return try result(AddedBlockRuleJSON(rule: added, status: BlockStatusJSON(store.blockStatus(), now: Date())))
        case .setTaskStrict: try store.setTaskStrict(input(IDInput.self).id)
        }
        return try result(["ok": true])
    }
}

/// A call's arguments after they passed the tool's input contract, read as that tool's typed input.
private struct MCPInput {
    let arguments: [String: Value]

    func callAsFunction<Input: Decodable>(_: Input.Type) throws -> Input {
        do {
            return try JSONDecoder().decode(Input.self, from: JSONEncoder().encode(arguments))
        } catch {
            // The contract check already passed, so this means the typed input and the schema disagree.
            throw ThreeError.invalid("Invalid field arguments. See tools/list for supported fields and types.")
        }
    }
}

private struct DateInput: Decodable { let date: String }
private struct IDInput: Decodable { let id: String }
private struct RangeInput: Decodable { let from: String, to: String }
private struct OpenRangeInput: Decodable { let from: String?, to: String? }
private struct MoveTaskInput: Decodable { let id: String, index: Int }
private struct CarryInput: Decodable { let id: String, date: String? }
private struct ScheduleInput: Decodable { let id: String, date: String }
private struct ExtendInput: Decodable { let minutes: Int }
private struct BreakInput: Decodable { let minutes: Int? }
private struct RecoveryInput: Decodable { let id: String, decision: RecoveryDecision }
private struct PlanDayInput: Decodable { let date: String, tasks: [TaskInput], commit: Bool? }

private struct StatusInput: Decodable {
    /// Active needs start_focus and carried needs carry_task, so neither can be set directly.
    static let settable = TaskStatus.allCases.filter { $0 != .active && $0 != .carried }
    let id: String, status: TaskStatus, note: String?
}

private struct UpdateTaskInput: Decodable {
    let id: String, title: String?, category: String?, blockMinutes: Int?, notes: String?
    enum CodingKeys: String, CodingKey { case id, title, category, blockMinutes = "block_minutes", notes }
}

private struct CategoryInput: Decodable {
    let id: String?, name: String?, colorHex: String?, archived: Bool?
    enum CodingKeys: String, CodingKey { case id, name, colorHex = "color_hex", archived }
}

private struct StartFocusInput: Decodable {
    let taskId: String?, minutes: Int?
    enum CodingKeys: String, CodingKey { case taskId = "task_id", minutes }
}

private struct FinishFocusInput: Decodable {
    let outcome: Outcome, rating: FocusRating, note: String?, markTaskDone: Bool
    enum CodingKeys: String, CodingKey { case outcome, rating, note, markTaskDone = "mark_task_done" }
}

private enum BlockRuleKind: String, CaseIterable, Decodable { case domain, app }
private struct BlockRuleInput: Decodable { let kind: BlockRuleKind?, value: String }

private struct TaskInput: Decodable {
    let title: String, category: String, blockMinutes: Int
    let scheduledStart: String?, strict: Bool?, linear: String?, notes: String?, tags: [String]?
    enum CodingKeys: String, CodingKey {
        case title, category, blockMinutes = "block_minutes", scheduledStart = "scheduled_start", strict, linear, notes, tags
    }

    func newTask() throws -> NewTask {
        var start: Date?
        if let raw = scheduledStart {
            guard DayKey(String(raw.prefix(10))) != nil else {
                throw ThreeError.invalid("scheduled_start needs a valid calendar date.")
            }
            start = ISO8601DateFormatter().date(from: raw)
            if start == nil {
                let formatter = ISO8601DateFormatter()
                formatter.formatOptions.insert(.withFractionalSeconds)
                start = formatter.date(from: raw)
            }
            guard start != nil else { throw ThreeError.invalid("scheduled_start needs an ISO 8601 timestamp with timezone.") }
        }
        return NewTask(title: title, category: category, blockMinutes: blockMinutes, scheduledStart: start, strict: strict ?? false,
                       linearRef: linear, notes: notes ?? "", tags: tags ?? [])
    }
}

private struct MCPTask: Encodable {
    let task: FocusTask
    let category: ThreeCore.Category
    let focusedSeconds: TimeInterval
    let steps: [Step]
    let tags: [Tag]
    init(_ row: TaskRow) { task = row.task; category = row.category; focusedSeconds = row.focusedSeconds; steps = row.steps; tags = row.tags }
}

private struct MCPDay: Encodable {
    let date: DayKey
    let plan: DayPlan?
    let tasks: [MCPTask]
    let sessions: [Session]
    let running: Session?
    let runningTask: MCPTask?
    let takenAt: Date
    let plannedMinutes: Int
    init(_ snapshot: DaySnapshot) {
        date = snapshot.day; plan = snapshot.plan; tasks = snapshot.tasks.map(MCPTask.init)
        sessions = snapshot.sessions; running = snapshot.running; runningTask = snapshot.runningTask.map(MCPTask.init)
        takenAt = snapshot.takenAt; plannedMinutes = snapshot.plannedMinutes
    }
}
private struct MCPPlanResult: Encodable { let day: MCPDay; let warnings: [String] }
private func mcpJSON<T: Encodable>(_ value: T) throws -> String {
    let encoder = JSONEncoder()
    encoder.dateEncodingStrategy = .iso8601
    encoder.outputFormatting = [.sortedKeys]
    return String(decoding: try encoder.encode(value), as: UTF8.self)
}
private func result<T: Encodable>(_ value: T) throws -> CallTool.Result { .init(content: [.text(text: try mcpJSON(value), annotations: nil, _meta: nil)], isError: false) }
private func failure(_ code: String, _ message: String) -> CallTool.Result {
    struct Failure: Encodable { let code: String; let message: String }
    // Two strings always encode; the literal only keeps this path free of a crash.
    let text = (try? mcpJSON(Failure(code: code, message: message))) ?? #"{"code":"internal_error","message":"Operation failed."}"#
    return .init(content: [.text(text: text, annotations: nil, _meta: nil)], isError: true)
}

/// The blocker status with the rule that now covers the value, so an agent sees whether it became an app or a domain.
struct AddedBlockRuleJSON: Encodable {
    struct Rule: Encodable { let id: String, kind: String, value: String }
    let rule: BlockRule, status: BlockStatusJSON

    private enum Key: String, CodingKey { case added }

    func encode(to encoder: any Encoder) throws {
        try status.encode(to: encoder)
        var container = encoder.container(keyedBy: Key.self)
        try container.encode(Rule(id: rule.id, kind: rule.target.kind, value: rule.target.value), forKey: .added)
    }
}
