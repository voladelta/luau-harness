--!strict

local load_options: () -> any = assert(host.load(host.extensions._options, "=hx/ext/_options"))
local check_options: typeof(require("./_options")) = load_options()

export type Direction = "minimize" | "maximize"
export type SwarmMode = "greedy" | "isolated"
export type HintTier = "tight" | "medium" | "bold"
export type StopReason = "completed" | "plateau_reset" | "budget_reached" | "timed_out" | "failed"
export type BudgetDecision = "grant" | "wait" | "exhausted"
export type OverlayPurpose = "stage" | "checkpoint" | "seed" | "apply"
export type OverlayHook = (string, { string }, OverlayPurpose) -> ()

export type BindOptions = {
	on_overlay: OverlayHook?,
}

export type EvalOptions = {
	network: boolean?,
	env: { [string]: string }?,
	on_overlay: OverlayHook?,
}

export type TokenRates = {
	input: number,
	cached: number?,
	output: number,
}

export type UsageCounts = {
	requests: number,
	input: number,
	cached: number,
	output: number,
	usd: number,
}

export type Plan = {
	goal: string,
	keep: { string },
	eval_command: string,
	direction: Direction,
	unit: string,
	baseline_score: number,
	hint_first_leg: boolean,
	targets: { number },
	min_score: number?,
	max_score: number?,
	eval_timeout_secs: number,
	eval_network: boolean?,
	eval_env: { [string]: string }?,
	worker_prompt_suffix: string?,
	referee_prompt_suffix: string?,
	leg_max_requests: number?,
	max_requests: number?,
	leg_max_output_tokens: number?,
	max_output_tokens: number?,
	leg_max_seconds: number?,
	max_seconds: number?,
	leg_budget_usd: number?,
	budget_usd: number?,
	rates: TokenRates?,
}

export type StepDigest = {
	note: string,
	tool: string,
	command_summary: string,
	output_summary: string,
	is_code_write: boolean,
	at_secs: number,
	duration_secs: number?,
}

export type EvalEvent = {
	score: number,
	improved: boolean,
	elapsed_secs: number,
}

export type RefereeRecord = {
	live_context_tokens: number,
	tool_calls: number,
	plateau_score: number,
	threshold: number,
	decision: "CONTINUE" | "RESET",
	reason: string,
	usage: UsageCounts,
}

export type LegRecord = {
	leg: number,
	island: number,
	swarm_mode: SwarmMode,
	model: string,
	hint_tier: HintTier?,
	target_hint: number?,
	starting_score: number,
	plateau_threshold: number,
	consecutive_stalls_at_start: number,
	leg_best_score: number?,
	island_best_after: number,
	incumbent_after: number,
	improved_island: boolean,
	improved_incumbent: boolean,
	turns: number,
	usage: UsageCounts,
	stop_reason: StopReason,
	referee_checks: { RefereeRecord },
}

export type IslandState = {
	island: number,
	best_score: number,
	best_hash: string,
	legs_completed: number,
	consecutive_stalls: number,
	usage: UsageCounts,
	score_history: { number },
}

export type RunState = {
	incumbent_score: number,
	incumbent_leg: number?,
	pool_consecutive_stalls: number,
	total_usage: UsageCounts,
	islands: { IslandState },
	completed_legs: { LegRecord },
}

export type TargetChoice =
	{ kind: "unhinted" }
	| { kind: "milestone", value: number }
	| { kind: "dynamic" }

type EvalOutcome = {
	ok: boolean,
	score: number?,
	duration_ms: number,
	output_tail: string,
	error: string?,
}

type Assignment = {
	leg_number: number,
	model: string,
	target_leg_idx: number,
	slot_wave: number,
	starting_score: number,
	seed_dir: string,
	score_history: { number },
	consecutive_stalls: number,
}

type IpcState =
	{ phase: "connecting" }
	| { phase: "connected", dir: string, last_rev: string?, last_tel_rev: string?, last_poll: number, has_tmp: boolean }

type RefereeState =
	{ phase: "idle" }
	| { phase: "checking", child_id: number, for_finish: boolean }

type LegLifecycle =
	{ phase: "running" }
	| { phase: "stopping", reason: StopReason }

type ActiveLeg = {
	leg_number: number,
	slot_idx: number,
	island_id: number,
	model: string,
	hint_tier: HintTier?,
	target_hint: number?,
	starting_score: number,
	seed_hash: string,
	consecutive_stalls: number,
	plateau_threshold: number,
	context_window: number,
	leg_dir: string,
	work_dir: string,
	host_leg_dir: string,
	ipc: IpcState,
	worker_child: number,
	started_at: number,
	turns: number,
	hint_usage: UsageCounts,
	worker_usage: UsageCounts,
	referee_usage: UsageCounts,
	steps: { StepDigest },
	live_ctx: number,
	peak_ctx: number,
	last_check_ctx: number,
	last_check_steps: number,
	last_check_time: number,
	eval_events: { EvalEvent },
	referee_checks: { RefereeRecord },
	leg_best_score: number?,
	referee: RefereeState,
	eval_children: { [number]: boolean },
	claimed_reqs: { [string]: boolean },
	last_finish_steps: number?,
	lifecycle: LegLifecycle,
}

type SlotState =
	{ phase: "idle" }
	| { phase: "backoff", failures: number, retry_after: number }
	| { phase: "hinting", failures: number }
	| { phase: "running", leg: ActiveLeg, failures: number }
	| { phase: "done" }

type HintChild = { kind: "hint", slot_idx: number, assignment: Assignment, tier: HintTier }
type WorkerChild = { kind: "worker", slot_idx: number, leg: ActiveLeg }
type EvalChild = { kind: "eval", leg: ActiveLeg, req_id: string, stage_dir: string }
type RefereeChild = { kind: "referee", leg: ActiveLeg, live_ctx: number, tool_calls: number }
type ChildEntry = HintChild | WorkerChild | EvalChild | RefereeChild
type PendingEval = { leg: ActiveLeg, req_id: string, stage_dir: string }

local DEFAULT_STATE_DIR = ".hx/climb"
local DEFAULT_PLATEAU_THRESHOLD = 80
local DEFAULT_REFEREE_WALL_SECS = 720
local DEFAULT_MIN_CALLS_BEFORE_REFEREE = 8
local DEFAULT_EVAL_TIMEOUT_SECS = 180
local DEFAULT_LEG_MAX_REQUESTS = 160
local DEFAULT_LEG_MAX_SECONDS = 3600
local DEFAULT_CONTEXT_WINDOW = 200000
local MAX_PLAUSIBLE_SCORE = 1e100
local CONTEXT_CHECK_DIVISOR = 20
local STALL_HEADROOM_DIVISOR = 10
local MAX_STALL_HEADROOM_STEPS = 4
local RECENT_STEPS_WINDOW = 18
local MAX_MILESTONES_SHOWN = 12
local MAX_EVALS_SHOWN = 16
local RECENT_EVALS_KEPT = 8
local MAX_EARLIER_BESTS = 8
local MIN_REMAINING_STEP_FRACTION = 0.25
local MIN_ABSOLUTE_SCORE_DELTA = 1e-9
local COMMAND_SUMMARY_MAX = 500
local OUTPUT_SUMMARY_MAX = 300
local OUTPUT_TAIL_MAX = 1200
local MAX_SLOT_RETRIES = 4
local MAX_ACTIVE_SPAWNS = 56
local POLL_MIN_SECS = 0.05
local POLL_MAX_SECS = 0.5
local POLL_BACKOFF_FACTOR = 1.5
local WORKER_POLL_MAX_SECS = 0.25
local IPC_FALLBACK_POLL_SECS = 1.0
local USD_MIN_FLOOR = 0.25
local USD_MIN_CAP = 3.5
local REQ_MIN_FLOOR = 2
local REQ_MIN_CAP = 8
local OUT_MIN_FLOOR = 500
local OUT_MIN_CAP = 4000

local ALWAYS_EXCLUDED: { [string]: boolean } = {
	[".git"] = true,
	[".hx"] = true,
	[".claude"] = true,
	[".agents"] = true,
	[".nanoclimb"] = true,
	[".nanocode"] = true,
	["nohup.out"] = true,
}

local CONTINUATION_PROMPT = "This optimization session is still active with budget remaining—do not wrap up or "
	.. "summarize yet. Continue exploring genuine algorithmic or structural improvements to beat the verified score "
	.. "further, and call `climb_eval()` whenever you have a new candidate to test and checkpoint. "
	.. "Do not game or subvert the evaluator; if you are certain a hard mathematical bound is already met, say so without editing."

local climb = {}

local function is_finite(value: any): boolean
	return type(value) == "number" and value == value and value ~= math.huge and value ~= -math.huge
end

local function scores_equal(a: number, b: number): boolean
	return math.abs(a - b) <= MIN_ABSOLUTE_SCORE_DELTA
end

local function trim(text: string): string
	return (text:gsub("^%s+", ""):gsub("%s+$", ""))
end

local function quoted(path: string): string
	return "'" .. path:gsub("'", "'\\''") .. "'"
end

local function is_not_found(err: string?): boolean
	return type(err) == "string" and err:find("No such file or directory", 1, true) ~= nil
end

local function decode_table(raw: string): { [string]: any }?
	local decoded = json.decode(raw)
	return if type(decoded) == "table" then decoded else nil
end

local function zero_usage(): UsageCounts
	return { requests = 0, input = 0, cached = 0, output = 0, usd = 0 }
end

local function copy_usage(u: UsageCounts): UsageCounts
	return { requests = u.requests, input = u.input, cached = u.cached, output = u.output, usd = u.usd }
end

local function compute_usd(u: UsageCounts, rates: TokenRates?): number
	if not rates then
		return u.usd or 0
	end
	local uncached = math.max(0, u.input - u.cached)
	local cached_rate = rates.cached or rates.input
	return (uncached * rates.input + u.cached * cached_rate + u.output * rates.output) / 1000000
end

local function add_usage(target: UsageCounts, delta: UsageCounts, rates: TokenRates?)
	target.requests += delta.requests
	target.input += delta.input
	target.cached += delta.cached
	target.output += delta.output
	target.usd = if rates then compute_usd(target, rates) else target.usd + delta.usd
end

local function leg_usage(leg: ActiveLeg, rates: TokenRates?): UsageCounts
	local out = zero_usage()
	add_usage(out, leg.hint_usage, rates)
	add_usage(out, leg.worker_usage, rates)
	add_usage(out, leg.referee_usage, rates)
	return out
end

local function usage_over_cap(
	u: UsageCounts,
	elapsed: number,
	cap_req: number?,
	cap_out: number?,
	cap_sec: number?,
	cap_usd: number?,
	rates: TokenRates?
): boolean
	return (cap_req ~= nil and u.requests >= cap_req)
		or (cap_out ~= nil and u.output >= cap_out)
		or (cap_sec ~= nil and elapsed >= cap_sec)
		or (cap_usd ~= nil and rates ~= nil and u.usd >= cap_usd)
end

local function reply_usage(usage: any, rates: TokenRates?): UsageCounts
	local u = if type(usage) == "table" then usage else nil
	local function num(field: string): number
		return if u and type(u[field]) == "number" then u[field] else 0
	end
	local counts: UsageCounts = {
		requests = 1,
		input = num("total_input_tokens"),
		cached = num("total_cached_tokens"),
		output = num("total_output_tokens") + num("total_thought_tokens"),
		usd = 0,
	}
	counts.usd = compute_usd(counts, rates)
	return counts
end

local function now_ms(): number
	local sec, ns = host.wall_time()
	return math.floor(sec * 1000 + ns / 1e6)
end

local function sanitize_snippet(text: string, max_len: number): string
	local clean = trim((text:gsub("[%s]+", " ")))
	if #clean <= max_len then
		return clean
	end
	return clean:sub(1, math.max(1, max_len - 3)) .. "..."
end

local function tail_chars(text: string, max_len: number): string
	return if #text <= max_len then text else text:sub(#text - max_len + 1)
end

local function sample_evenly<T>(items: { T }, limit: number): { T }
	if #items <= limit then
		return items
	end
	local sampled = {}
	local last = #items - 1
	local denom = limit - 1
	for i = 0, denom do
		local pos = math.floor((i * last + math.floor(denom / 2)) / denom) + 1
		table.insert(sampled, items[pos])
	end
	return sampled
end

function climb.parse_direction(raw: string): Direction
	local lower = trim(raw):lower()
	if lower == "min" or lower == "minimize" or lower == "lower" then
		return "minimize"
	elseif lower == "max" or lower == "maximize" or lower == "higher" then
		return "maximize"
	end
	error("direction must be minimize or maximize, got " .. tostring(raw), 0)
end

function climb.parse_swarm_mode(raw: string): SwarmMode
	local lower = trim(raw):lower()
	if lower == "greedy" or lower == "global" or lower == "pool" then
		return "greedy"
	elseif lower == "isolated" or lower == "independent" then
		return "isolated"
	end
	error("swarm_mode must be greedy or isolated, got " .. tostring(raw), 0)
end

function climb.comparator_phrase(direction: Direction): string
	return if direction == "minimize" then "below" else "above"
end

function climb.score_in_bounds(score: number, min_score: number?, max_score: number?): boolean
	if not is_finite(score) or math.abs(score) > MAX_PLAUSIBLE_SCORE then
		return false
	end
	if min_score ~= nil and score < min_score then
		return false
	end
	if max_score ~= nil and score > max_score then
		return false
	end
	return true
end

function climb.clamp_target(target: number, min_score: number?, max_score: number?): number
	local out = target
	if min_score ~= nil and out < min_score then
		out = min_score
	end
	if max_score ~= nil and out > max_score then
		out = max_score
	end
	return out
end

function climb.default_context_window(model: string?): number
	local raw = trim(tostring(model or "")):lower()
	local base = raw:match("([^/]+)$") or raw
	if base:find("opus%-5")
		or base:find("sonnet%-5")
		or base:find("haiku%-5")
		or base:find("fable%-5")
		or base:find("mythos%-5")
		or base:find("opus%-4%-8")
		or base:find("opus%-4%-7")
		or base:find("gemini")
		or base:find("deepseek%-v4")
		or (base:find("deepseek") and base:find("flash")) then
		return 1000000
	end
	if base:find("6%.3%-astra")
		or base:find("6%.2%-sol")
		or base:find("6%.2%-astra")
		or base:find("6%-astra")
		or base:find("6%.1%-sol")
		or base:find("6%.1%-terra") then
		return 500000
	end
	if base:find("^gpt%-") or base:find("^o1") or base:find("^o3") or base:find("^o4") then
		return 272000
	end
	return DEFAULT_CONTEXT_WINDOW
end

function climb.greedy_budget_decision(
	total_cap: number,
	per_leg_cap: number?,
	committed: number,
	completed_count: number,
	sibling_inflight: { number },
	workers: number,
	abs_min_floor: number,
	cap_min_floor: number
): BudgetDecision
	local leg_ref = if per_leg_cap ~= nil then math.min(per_leg_cap, total_cap) else total_cap
	local min_leg = math.min(leg_ref, math.max(abs_min_floor, math.min(cap_min_floor, leg_ref * 0.25)))
	local inflight_sum = 0
	for _, v in sibling_inflight do
		inflight_sum += v
	end
	local live_unspent = total_cap - (committed + inflight_sum)
	if live_unspent < min_leg then
		return "exhausted"
	end
	if #sibling_inflight == 0 then
		return "grant"
	end
	local expected_leg: number
	if completed_count <= 0 then
		local w1 = if per_leg_cap ~= nil then per_leg_cap / 3 else total_cap / math.max(1, workers)
		expected_leg = math.max(min_leg, math.min(w1, total_cap / math.max(1, workers)))
	else
		local mean_leg = committed / completed_count
		expected_leg = math.max(min_leg, if per_leg_cap ~= nil then math.min(mean_leg, per_leg_cap) else mean_leg)
	end
	local expected_reserved = 0
	for _, v in sibling_inflight do
		expected_reserved += math.max(v, expected_leg)
	end
	local unreserved = total_cap - committed - expected_reserved
	local min_grant = math.max(min_leg, expected_leg / 2)
	if unreserved >= min_grant then
		return "grant"
	end
	return "wait"
end

function climb.is_better(direction: Direction, candidate: number, incumbent: number): boolean
	if not is_finite(candidate) or not is_finite(incumbent) then
		return false
	end
	if direction == "minimize" then
		return candidate < incumbent - MIN_ABSOLUTE_SCORE_DELTA
	end
	return candidate > incumbent + MIN_ABSOLUTE_SCORE_DELTA
end

function climb.format_score(score: number): string
	if not is_finite(score) then
		return tostring(score)
	end
	local rounded = math.floor(score + 0.5)
	if scores_equal(score, rounded) and math.abs(rounded) < 1e15 then
		return string.format("%.0f", rounded)
	end
	return (string.format("%.6f", score):gsub("0+$", ""):gsub("%.$", ""))
end

local function unit_pad(unit: string): string
	local t = trim(unit)
	return if t == "" then "" else " " .. t
end

function climb.validate_keep_path(raw: string): string
	assert(type(raw) == "string", "keep path must be a string")
	local trimmed = trim(raw)
	assert(trimmed ~= "" and not trimmed:find("%z"), "keep path must be non-empty")
	assert(trimmed:sub(1, 1) ~= "/", "keep path must be relative: " .. trimmed)
	local parts = {}
	for _, part in trimmed:split("/") do
		if part == "" or part == "." then
			continue
		end
		assert(part ~= "..", "keep path must not traverse upward: " .. trimmed)
		if #parts == 0 and ALWAYS_EXCLUDED[part] then
			error("keep path cannot live under " .. part .. ": " .. trimmed, 0)
		end
		table.insert(parts, part)
	end
	assert(#parts > 0, "keep path resolves to root: " .. trimmed)
	return table.concat(parts, "/")
end

local function normalize_prompt_suffix(name: string, raw: any): string?
	if raw == nil then
		return nil
	end
	assert(type(raw) == "string", name .. " must be a string")
	local cleaned = trim(raw)
	return if cleaned ~= "" then cleaned else nil
end

local function append_prompt_suffix(base: string, suffix: string?): string
	return if type(suffix) == "string" and suffix ~= "" then base .. "\n\n" .. suffix else base
end

local function normalize_eval_env(raw: any): { [string]: string }?
	if raw == nil then
		return nil
	end
	assert(type(raw) == "table", "eval_env must be a table")
	local out: { [string]: string } = {}
	local any_entry = false
	for k, v in raw do
		assert(type(k) == "string" and k ~= "", "eval_env keys must be non-empty strings")
		local vt = type(v)
		assert(vt == "string" or vt == "number" or vt == "boolean", "eval_env values must be string, number, or boolean: " .. k)
		out[k] = tostring(v)
		any_entry = true
	end
	return if any_entry then out else nil
end

local function merge_eval_env(base_env: { [string]: string }?, override_env: { [string]: string }?): { [string]: string }?
	if base_env == nil and override_env == nil then
		return nil
	end
	local out: { [string]: string } = {}
	local any_entry = false
	if base_env ~= nil then
		for k, v in base_env do
			out[k] = v
			any_entry = true
		end
	end
	if override_env ~= nil then
		for k, v in override_env do
			out[k] = v
			any_entry = true
		end
	end
	return if any_entry then out else nil
end

local function normalize_state_dir(raw: string?): string
	local chosen = if raw and trim(raw) ~= "" then trim(raw) else DEFAULT_STATE_DIR
	chosen = (chosen:gsub("/+$", ""))
	assert(chosen ~= "" and chosen ~= "." and chosen ~= "..", "invalid state_dir")
	return chosen
end

local function parent_dir(path: string): string?
	local dir = path:match("^(.*)/[^/]+$")
	return if dir and dir ~= "" then dir else nil
end

local function sh_failed(res: { code: number, signal: number?, timed_out: boolean? }): boolean
	return res.timed_out == true or res.signal ~= nil or res.code ~= 0
end

local function sh_detail(res: { out: string?, err: string?, code: number, signal: number?, timed_out: boolean? }): string
	local text = trim(if res.err and res.err ~= "" then res.err else (res.out or ""))
	if text ~= "" then
		return text
	end
	if res.timed_out then
		return "timed out"
	end
	if res.signal then
		return "killed by signal " .. tostring(res.signal)
	end
	return "exit " .. tostring(res.code)
end

local function mkdir_p(dir: string)
	local res = host.sh({ "mkdir", "-p", "--", dir }, { timeout = 30 })
	if sh_failed(res) then
		error("mkdir failed for " .. dir .. ": " .. sh_detail(res), 0)
	end
end

local function rm_f(path: string)
	local res = host.sh({ "rm", "-f", "--", path }, { timeout = 10 })
	if sh_failed(res) then
		error("rm failed for " .. path .. ": " .. sh_detail(res), 0)
	end
end

local function remove_tree(path: string)
	local st, st_err = host.stat(path)
	if not st then
		if is_not_found(st_err) then
			return
		end
		error(("stat failed for %s: %s"):format(path, tostring(st_err)), 0)
	end
	host.sh({ "chmod", "-R", "u+rwX", "--", path }, { timeout = 60 })
	local rm = host.sh({ "rm", "-rf", "--", path }, { timeout = 60 })
	if sh_failed(rm) then
		error("rm failed for " .. path .. ": " .. sh_detail(rm), 0)
	end
end

local function cleanup_leg_dirs(leg: ActiveLeg)
	remove_tree(leg.leg_dir)
	local tmp = if leg.ipc.phase == "connected" then parent_dir(leg.ipc.dir) else nil
	if tmp and tmp:find("/spawn%-") then
		remove_tree(tmp)
	end
end

local atomic_seq = 0

local function write_json_atomic(path: string, value: any)
	atomic_seq += 1
	local tmp = ("%s.tmp.%d.%d"):format(path, now_ms(), atomic_seq)
	assert(host.write(tmp, json.encode(value, { indent = 2 }) .. "\n"))
	local moved = host.sh({ "mv", "-f", "--", tmp, path }, { timeout = 30 })
	if sh_failed(moved) then
		local cleaned, clean_err = pcall(rm_f, tmp)
		local msg = "atomic rename failed for " .. path .. ": " .. sh_detail(moved)
		if not cleaned then
			msg ..= " (cleanup: " .. tostring(clean_err) .. ")"
		end
		error(msg, 0)
	end
end

local function append_jsonl(path: string, value: any)
	local dir = parent_dir(path)
	if dir then
		mkdir_p(dir)
	end
	local existing, read_err = host.read(path)
	if existing == nil then
		if not is_not_found(read_err) then
			error(("read failed for %s: %s"):format(path, tostring(read_err)), 0)
		end
		existing = ""
	end
	assert(host.write(path, existing .. json.encode(value) .. "\n"))
end

local function wait_json_file(path: string, timeout_secs: number, poll_secs: number, remove_after: boolean?): any?
	local deadline = os.clock() + timeout_secs
	local step = poll_secs
	while true do
		local raw, read_err = host.read(path)
		if raw ~= nil then
			if remove_after then
				rm_f(path)
			end
			local decoded, decode_err = json.decode(raw)
			if decoded == nil and decode_err ~= nil then
				error(("corrupt JSON in %s: %s"):format(path, tostring(decode_err)), 0)
			end
			return decoded
		end
		if not is_not_found(read_err) then
			error(("read failed for %s: %s"):format(path, tostring(read_err)), 0)
		end
		local remaining = deadline - os.clock()
		if remaining <= 0 then
			return nil
		end
		host.sleep(math.min(step, remaining))
		step = math.min(WORKER_POLL_MAX_SECS, step * POLL_BACKOFF_FACTOR)
	end
end

local EXCLUDE_FIND_EXPR = (function(): string
	local names = {}
	for name in ALWAYS_EXCLUDED do
		table.insert(names, "-name " .. quoted(name))
	end
	table.sort(names)
	return table.concat(names, " -o ")
end)()

local function copy_clean_tree(from_dir: string, to_dir: string, exclude_rel: string?)
	remove_tree(to_dir)
	mkdir_p(to_dir)
	local clean_excl = if exclude_rel then (exclude_rel:gsub("^%./", ""):gsub("/+$", "")) else nil
	local exclude_top = if clean_excl and not clean_excl:find("/", 1, true) then clean_excl else nil
	local entries, list_err = host.list(from_dir)
	if not entries then
		error(("copy_clean_tree: cannot list %s: %s"):format(from_dir, tostring(list_err)), 0)
	end
	local sources = {}
	for _, entry in entries do
		local bare = (entry:gsub("/$", ""))
		if not ALWAYS_EXCLUDED[bare] and bare ~= exclude_top then
			table.insert(sources, quoted(from_dir .. "/" .. bare))
		end
	end
	if #sources > 0 then
		local cmd = ("copy() { cp -a --reflink=auto -- \"$@\" 2>/dev/null || cp -a -- \"$@\"; }; copy %s %s/")
			:format(table.concat(sources, " "), quoted(to_dir))
		local res = host.sh(cmd, { timeout = 300 })
		if sh_failed(res) then
			error("copy_clean_tree failed: " .. sh_detail(res), 0)
		end
	end
	if clean_excl and clean_excl ~= "" and clean_excl:sub(1, 1) ~= "/" then
		remove_tree(to_dir .. "/" .. clean_excl)
	end
	local prune = ("find %s -mindepth 1 \\( %s \\) -prune -exec rm -rf {} +")
		:format(quoted(to_dir), EXCLUDE_FIND_EXPR)
	local prune_res = host.sh(prune, { timeout = 120 })
	if sh_failed(prune_res) then
		error("copy_clean_tree prune failed: " .. sh_detail(prune_res), 0)
	end
end

function climb.overlay_keep_files(
	source_root: string,
	dest_root: string,
	keep: { string },
	purpose: OverlayPurpose?,
	on_overlay: OverlayHook?
)
	assert(#keep > 0, "keep must list at least one file")
	for _, raw in keep do
		local rel = climb.validate_keep_path(raw)
		local src = source_root .. "/" .. rel
		local st = host.stat(src)
		assert(st and st.type == "file", "submission file missing or not a regular file: " .. src)
		local dst = dest_root .. "/" .. rel
		local pdir = parent_dir(dst)
		if pdir then
			mkdir_p(pdir)
		end
		local dst_st = host.stat(dst)
		if dst_st and dst_st.type == "link" then
			rm_f(dst)
		elseif dst_st then
			host.sh({ "chmod", "u+w", "--", dst }, { timeout = 10 })
		end
		local cp = host.sh({ "cp", "-p", "--", src, dst }, { timeout = 60 })
		if cp.code ~= 0 then
			error("copy keep file failed for " .. rel .. ": " .. trim(cp.out), 0)
		end
	end
	if on_overlay ~= nil and purpose ~= nil then
		on_overlay(dest_root, keep, purpose)
	end
end

local function stage_candidate(
	raw_path: string?,
	base_dir: string,
	stage_dir: string,
	keep: { string },
	on_overlay: OverlayHook?
)
	remove_tree(stage_dir)
	mkdir_p(stage_dir)
	if raw_path == nil then
		climb.overlay_keep_files(base_dir, stage_dir, keep, "stage", on_overlay)
		return
	end
	assert(type(raw_path) == "string" and trim(raw_path) ~= "", "candidate path must be a non-empty string")
	local resolved = if raw_path:sub(1, 1) == "/" then raw_path else base_dir .. "/" .. raw_path
	local st = host.stat(resolved)
	assert(st, "candidate path not found: " .. raw_path)
	if st.type == "dir" then
		climb.overlay_keep_files(resolved, stage_dir, keep, "stage", on_overlay)
		return
	end
	assert(st.type == "file", "candidate path must be a regular file or directory: " .. raw_path)
	local target_rel: string
	if #keep == 1 then
		target_rel = climb.validate_keep_path(keep[1])
	else
		climb.overlay_keep_files(base_dir, stage_dir, keep, "stage", on_overlay)
		local cand_base = resolved:match("([^/]+)$")
		local matched = {}
		for _, k in keep do
			local rel = climb.validate_keep_path(k)
			if (rel:match("([^/]+)$") or rel) == cand_base then
				table.insert(matched, rel)
			end
		end
		assert(#matched == 1,
			("multi-file submission (%s) requires a directory or a file matching one keep basename")
				:format(table.concat(keep, ", ")))
		target_rel = matched[1]
	end
	local dst = stage_dir .. "/" .. target_rel
	local pdir = parent_dir(dst)
	if pdir then
		mkdir_p(pdir)
	end
	assert(host.sh({ "cp", "-p", "--", resolved, dst }, { timeout = 30 }).code == 0, "stage candidate failed")
	if on_overlay ~= nil then
		on_overlay(stage_dir, keep, "stage")
	end
end

local function hash_step(h: number, byte: number, prime: number): number
	local x = bit32.bxor(h, byte)
	local lo = bit32.band(x, 0xffff)
	local hi = bit32.rshift(x, 16)
	local p_lo = bit32.band(prime, 0xffff)
	local p_hi = bit32.rshift(prime, 16)
	return bit32.band(lo * p_lo + ((lo * p_hi + hi * p_lo) % 65536) * 65536, 0xffffffff)
end

function climb.hash_keep_files(root: string, keep: { string }): string
	local h1 = 0x811c9dc5
	local h2 = 0x01000193
	local function feed(byte: number)
		h1 = hash_step(h1, byte, 0x01000193)
		h2 = hash_step(h2, byte, 0x85ebca6b)
	end
	for _, raw in keep do
		local rel = climb.validate_keep_path(raw)
		for i = 1, #rel do
			feed(string.byte(rel, i))
		end
		local data = assert(host.read(root .. "/" .. rel), "missing keep file: " .. rel)
		local prev_ws = false
		for i = 1, #data do
			local b = string.byte(data, i)
			if b == 32 or (b >= 9 and b <= 13) then
				if not prev_ws then
					feed(32)
					prev_ws = true
				end
			else
				prev_ws = false
				feed(b)
			end
		end
	end
	return string.format("%08x%08x", h1, h2)
end

local SCORE_PREFIXES = {
	"climb_score=",
	"climb_score:",
	"nanoclimb_score=",
	"nanoclimb_score:",
	"score=",
	"score:",
}

local function parse_finite_number(token: string): number?
	local cleaned = trim(token):gsub("[,;]+$", "")
	if cleaned == "" then
		return nil
	end
	local val = tonumber(cleaned)
	return if is_finite(val) then val else nil
end

function climb.parse_score(stdout: string): number?
	local lines: { string } = {}
	for line in (stdout .. "\n"):gmatch("([^\r\n]*)\r?\n") do
		local t = trim(line)
		if t ~= "" then
			table.insert(lines, t)
		end
	end
	for i = #lines, 1, -1 do
		local line = lines[i]
		local lower = line:lower()
		for _, prefix in SCORE_PREFIXES do
			local pos: number? = lower:find(prefix, 1, true)
			if pos then
				local after = trim(line:sub(pos + #prefix))
				local val = parse_finite_number(after:match("^(%S+)") or after)
				if val ~= nil then
					return val
				end
			end
		end
		if line:sub(1, 1) == "{" then
			local decoded = decode_table(line)
			if decoded and is_finite(decoded.score) then
				return decoded.score
			end
		end
	end
	return if #lines > 0 then parse_finite_number(lines[#lines]) else nil
end

function climb.extract_json_object(text: string): any?
	local starts, ends = {}, {}
	for i = 1, #text do
		local b = string.byte(text, i)
		if b == 123 then
			table.insert(starts, i)
		elseif b == 125 then
			table.insert(ends, i)
		end
	end
	for si = #starts, 1, -1 do
		local s = starts[si]
		for ei = #ends, 1, -1 do
			local e = ends[ei]
			if e <= s then
				break
			end
			local decoded = decode_table(text:sub(s, e))
			if decoded then
				return decoded
			end
		end
	end
	return nil
end

function climb.select_hint_tier(
	slot_idx: number,
	slot_wave: number,
	consecutive_stalls: number,
	parallel_portfolio: boolean
): HintTier
	if consecutive_stalls >= 2 then
		return "tight"
	end
	if not parallel_portfolio then
		return if consecutive_stalls == 0 then "medium" else "tight"
	end
	local phase = ((slot_idx - 1) + math.max(0, slot_wave - 1)) % 3
	if consecutive_stalls == 1 then
		return if phase == 1 then "medium" else "tight"
	end
	return if phase == 0 then "medium" elseif phase == 1 then "bold" else "tight"
end

function climb.select_target(plan: Plan, leg_index: number, current_best: number): TargetChoice
	assert(is_finite(current_best), "current_best must be finite")
	if leg_index == 0 and not plan.hint_first_leg then
		return { kind = "unhinted" }
	end
	local anchor = plan.baseline_score
	for _, rung in plan.targets do
		if climb.is_better(plan.direction, rung, current_best) then
			local step = math.abs(rung - anchor)
			local remaining = math.abs(rung - current_best)
			if step <= MIN_ABSOLUTE_SCORE_DELTA or remaining >= MIN_REMAINING_STEP_FRACTION * step then
				return { kind = "milestone", value = rung }
			end
		end
		anchor = rung
	end
	return { kind = "dynamic" }
end

function climb.fallback_stretch_target(direction: Direction, current_best: number, tier: HintTier): number
	local frac = if tier == "tight" then 0.02 elseif tier == "medium" then 0.05 else 0.09
	local delta = math.max(math.abs(current_best), 1) * frac
	if direction == "minimize" then
		if current_best > 0 then
			return math.min(current_best * (1 - frac), current_best - 1e-6)
		end
		return current_best - delta
	end
	return current_best + delta
end

function climb.min_context_tokens_before_referee(context_window: number, consecutive_stalls: number): number
	local capped = math.min(math.max(0, math.floor(consecutive_stalls)), MAX_STALL_HEADROOM_STEPS)
	return math.floor(context_window / STALL_HEADROOM_DIVISOR) * capped
end

local function format_minutes(secs: number): string
	return string.format("%.1fm", math.max(0, secs) / 60)
end

local function format_duration(secs: number): string
	local clamped = math.max(0, secs)
	if clamped < 1 then
		return "<1s"
	elseif clamped < 120 then
		return string.format("%.1fs", clamped)
	end
	return string.format("%.1fm", clamped / 60)
end

local function summarize_eval_entries(seed_entry: string, eval_items: { { entry: string, is_best: boolean } }): string
	local n = #eval_items
	if n <= MAX_EVALS_SHOWN then
		local out = { seed_entry }
		for _, item in eval_items do
			table.insert(out, item.entry)
		end
		return table.concat(out, ", ")
	end
	local recent_start = n - RECENT_EVALS_KEPT + 1
	local earlier_bests: { number } = {}
	for idx = 1, recent_start - 1 do
		if eval_items[idx].is_best then
			table.insert(earlier_bests, idx)
		end
	end
	local ordered = sample_evenly(earlier_bests, MAX_EARLIER_BESTS)
	for idx = recent_start, n do
		table.insert(ordered, idx)
	end
	local out = { seed_entry }
	local prev: number? = nil
	for _, idx in ordered do
		if (prev == nil and idx > 1) or (prev ~= nil and idx > prev + 1) then
			table.insert(out, "...")
		end
		table.insert(out, eval_items[idx].entry)
		prev = idx
	end
	return table.concat(out, ", ")
end

local function summarize_earlier_milestones(steps: { StepDigest }, earlier_end: number): string
	if earlier_end <= 0 then
		return "(none — session just started)"
	end
	local milestones = {}
	for idx = 1, earlier_end do
		local step = steps[idx]
		if step.is_code_write then
			table.insert(milestones, ("Step %d @%s (%s): %s"):format(
				idx, format_minutes(step.at_secs), step.tool, sanitize_snippet(step.command_summary, 120)))
		end
	end
	if #milestones == 0 then
		return ("(%d earlier exploration/read/test steps)"):format(earlier_end)
	end
	return table.concat(sample_evenly(milestones, MAX_MILESTONES_SHOWN), "\n")
end

local function format_recent_steps(steps: { StepDigest }, start_idx: number, elapsed_secs: number): string
	if start_idx > #steps then
		return "(no steps yet)"
	end
	local blocks = {}
	for idx = start_idx, #steps do
		local step = steps[idx]
		local dur_tag = if step.duration_secs ~= nil
			then format_duration(step.duration_secs)
			elseif idx == #steps and elapsed_secs > step.at_secs + 1 then "running " .. format_duration(elapsed_secs - step.at_secs)
			else "<1s"
		local lines = { ("[Step %d | @%s, %s]"):format(idx, format_minutes(step.at_secs), dur_tag) }
		if step.note ~= "" then
			table.insert(lines, "Thought: " .. step.note)
		end
		table.insert(lines, step.tool .. ": " .. step.command_summary)
		if step.output_summary ~= "" then
			table.insert(lines, "  -> Out: " .. step.output_summary)
		end
		table.insert(blocks, table.concat(lines, "\n"))
	end
	return table.concat(blocks, "\n\n")
end

function climb.build_referee_prompt(
	plan: Plan,
	starting_score: number,
	eval_events: { EvalEvent },
	steps: { StepDigest },
	elapsed_secs: number
): string
	local effective_elapsed = math.max(0, elapsed_secs)
	for _, step in steps do
		effective_elapsed = math.max(effective_elapsed, step.at_secs + (step.duration_secs or 0))
	end
	for _, ev in eval_events do
		effective_elapsed = math.max(effective_elapsed, ev.elapsed_secs)
	end
	local unit = unit_pad(plan.unit)
	local task_summary = ("%s (submission file(s): %s; metric direction: %s%s; baseline: %s).")
		:format(plan.goal, table.concat(plan.keep, ", "), plan.direction, unit, climb.format_score(plan.baseline_score))
	local best_so_far = starting_score
	local any_improvement = false
	local eval_items = {}
	for idx, ev in eval_events do
		local imp = climb.is_better(plan.direction, ev.score, best_so_far)
		if imp then
			best_so_far = ev.score
			any_improvement = true
		end
		local is_best = imp or ev.improved
		local tag = if is_best then " [NEW BEST]" else ""
		table.insert(eval_items, {
			entry = ("eval#%d@%s:%s%s"):format(idx, format_minutes(ev.elapsed_secs), climb.format_score(ev.score), tag),
			is_best = is_best,
		})
	end
	local submissions_summary = summarize_eval_entries("inherited_seed=" .. climb.format_score(starting_score), eval_items)
	local imp_status = if any_improvement then "improved over inherited seed in this session" else "no verified improvement over inherited seed yet"
	local total_calls = #steps
	local win_len = math.min(total_calls, RECENT_STEPS_WINDOW)
	local earlier_end = total_calls - win_len
	local prompt = (
		"Decide whether this autonomous problem-solving session should CONTINUE or RESET "
		.. "(restart with a clean context from its best verified solution).\n\n"
		.. 'Recommend `"decision": "RESET"` ONLY when BOTH are clearly true from the session history:\n'
		.. "1. Beyond initial exploration: The agent has already completed full build-and-test work "
		.. "beyond just an initial probe or its very first prototype, so it has had a fair chance "
		.. "to explore and pivot.\n"
		.. "2. Locked into local tuning: The agent is no longer writing or debugging new core "
		.. "structural/algorithmic mechanisms, and is instead repeating parameter or seed sweeps, "
		.. "background hill-climbing polls, tiny constant tweaks, or failed minor variants around "
		.. "a frozen architecture.\n\n"
		.. "Active new structural or feature code in the latest steps, an initial parameter fit for "
		.. 'a newly added feature, or steady incremental `[NEW BEST]` gains from new mechanisms all '
		.. 'count as genuine progress (`"CONTINUE"`) — evaluation speed and step sizes vary widely '
		.. "across tasks, so do not reset merely because elapsed wall-clock time is long or recent "
		.. "numeric gains are small. Because premature resets are much more damaging than continuing "
		.. 'a bit longer, choose `"CONTINUE"` whenever there is reasonable doubt.\n\n'
		.. "Respond with ONLY valid JSON:\n"
		.. '{"plateau_score": <int 0..100, certainty that both conditions hold>, '
		.. '"decision": "CONTINUE" | "RESET", "reason": "<one concise sentence>"}\n\n'
		.. "=== TASK SUMMARY ===\n" .. task_summary .. "\n\n"
		.. "=== SESSION PROGRESS SO FAR ===\n"
		.. ("Total tool calls executed in this session: %d (elapsed wall-clock: %s)\n"):format(total_calls, format_minutes(effective_elapsed))
		.. "Verified evaluations so far (chronological): " .. submissions_summary .. "\n"
		.. ("Best verified score so far: %s%s (%s)\n\n"):format(climb.format_score(best_so_far), unit, imp_status)
		.. ("=== EARLIER SESSION CODE-EDIT MILESTONES (STEPS 1 .. %d) ===\n"):format(earlier_end)
		.. summarize_earlier_milestones(steps, earlier_end) .. "\n\n"
		.. ("=== RECENT ACTIVITY WINDOW (LAST %d STEPS) ===\n"):format(win_len)
		.. format_recent_steps(steps, earlier_end + 1, effective_elapsed)
	)
	return append_prompt_suffix(prompt, plan.referee_prompt_suffix)
end

local TIER_GUIDANCE: { [HintTier]: string } = {
	tight = "Aggression tier: TIGHT NEAR-FRONTIER STEP — pick a concrete, physically reachable "
		.. "structural target modestly past the current solution (roughly a 1.5%–3% step or the "
		.. "size of one clean structural mechanism, so it remains realistic even near hard "
		.. "mathematical or hardware limits while still requiring more than trivial seed tuning).",
	medium = "Aggression tier: MEDIUM ARCHITECTURAL STRETCH — pick a solid multi-mechanism target "
		.. "past the current solution (roughly a 4%–6% jump away from natural bounds) that "
		.. "minor constant or seed sweeps on the current code cannot reach.",
	bold = "Aggression tier: BOLD PARADIGM-SHIFT STRETCH — pick an aggressive, high-ambition "
		.. "target (roughly an 8%–12% leap while strictly respecting natural mathematical/physical "
		.. "bounds) that forces rethinking the core algorithm or data layout from scratch.",
}

function climb.build_stretch_hint_prompt(
	plan: Plan,
	session_scores: { number },
	current_best: number,
	tier: HintTier
): string
	local unit = unit_pad(plan.unit)
	local task_summary = ("%s (metric direction: %s%s; initial repository baseline: %s%s).")
		:format(plan.goal, plan.direction, unit, climb.format_score(plan.baseline_score), unit)
	local start_idx = if #session_scores > 0 and scores_equal(session_scores[1], plan.baseline_score) then 2 else 1
	local history = { "Initial baseline: " .. climb.format_score(plan.baseline_score) .. unit }
	local last_score: number? = nil
	for i = start_idx, #session_scores do
		last_score = session_scores[i]
		table.insert(history, ("Session %d best verified score: %s%s")
			:format(i - start_idx + 1, climb.format_score(session_scores[i]), unit))
	end
	if (last_score == nil or not scores_equal(last_score, current_best))
		and not scores_equal(current_best, plan.baseline_score) then
		table.insert(history, "Current best verified score: " .. climb.format_score(current_best) .. unit)
	end
	return (
		"You are setting a numeric stretch goal for one worker in a parallel optimization pool.\n\n"
		.. "Task summary:\n" .. task_summary .. "\n\n"
		.. "Best verified score progression so far:\n" .. table.concat(history, "\n") .. "\n\n"
		.. TIER_GUIDANCE[tier] .. "\n\n"
		.. "Pick ONE concrete numeric stretch target for the next session that:\n"
		.. ("1. Respects the metric's optimization direction (%s) and any natural mathematical bounds implied by the task "
			.. "(e.g., 0, 100%%, positivity), ignoring any huge initial jump from an unoptimized starter template.\n"):format(plan.direction)
		.. ("2. Matches the requested aggression tier (%s) relative to the current solution (%s%s).\n")
			:format(tier, climb.format_score(current_best), unit)
		.. "3. Gives NO algorithmic advice, bottleneck theories, or implementation ideas "
		.. "(so the fresh session starts completely unanchored to any specific approach).\n\n"
		.. "Respond with ONLY a single valid JSON object (no markdown fences, no extra text):\n"
		.. '{"target": <number>, "direction": "below" | "above", "hint": "<one short sentence>"}'
	)
end

function climb.build_worker_prompt(plan: Plan, starting_score: number, target: number?): string
	local files = table.concat(plan.keep, ", ")
	local unit = unit_pad(plan.unit)
	local start_str = climb.format_score(starting_score)
	local target_block = if target ~= nil
		then ("Stretch target: push for a valid solution scoring %s %s%s "
			.. "(every verified improvement over %s%s is automatically saved by `climb_eval()`, "
			.. "and keep optimizing even further past %s if you beat it).")
			:format(climb.comparator_phrase(plan.direction), climb.format_score(target), unit,
				start_str, unit, climb.format_score(target))
		else ("Objective: %s the valid score as far as possible%s, and keep iterating until this session ends.")
			:format(plan.direction, unit)
	local prompt = (
		"Task: " .. plan.goal .. "\n\n"
		.. ("Submission file(s): `%s` (current verified score: %s%s).\n\n"):format(files, start_str, unit)
		.. target_block .. "\n\n"
		.. "Rules:\n"
		.. "- Call `climb_eval()` (or `climb_eval(path)` on an alternative candidate file or directory) in Luau at any "
		.. "time to validate correctness in a clean checkout, measure your official score, and automatically "
		.. "checkpoint any new session best. Call `climb_eval()` early to confirm your baseline and immediately "
		.. "whenever any candidate improves your score—this session can reset at any moment, and un-evaluated "
		.. "scratch files are discarded.\n"
		.. "- Every candidate evaluated must be completely self-contained and must not import or rely on temporary helper files.\n"
		.. "- Never game, spoof, or subvert the evaluator (for example by faking container lengths, monkey-patching test "
		.. "harnesses, hardcoding test seeds, or bypassing the work being measured). Only genuine algorithmic, structural, "
		.. "or implementation improvements count.\n"
		.. "- Feel free to build fast diagnostics, explore structural tradeoffs, or completely rethink the architecture "
		.. "and data layout from scratch—do not wrap up early after a modest improvement."
	)
	return append_prompt_suffix(prompt, plan.worker_prompt_suffix)
end

local function stage_eval_dirs(base_dir: string, scratch_parent: string): (string, string)
	local entries, list_err = host.list(base_dir)
	if not entries then
		error(("stage_eval_dirs: cannot list %s: %s"):format(base_dir, tostring(list_err)), 0)
	end
	local sources = {}
	for _, entry in entries do
		local bare = (entry:gsub("/$", ""))
		if not ALWAYS_EXCLUDED[bare] then
			table.insert(sources, quoted(base_dir .. "/" .. bare))
		end
	end
	local copy_stmt = if #sources > 0
		then ("(cp -a --reflink=auto -- %s \"$vdir/\" 2>/dev/null || cp -a -- %s \"$vdir/\") && "):format(
			table.concat(sources, " "),
			table.concat(sources, " ")
		)
		else ""
	local cmd = (
		"set -e; mkdir -p -- %s; "
		.. "vdir=$(mktemp -d %s/verify-XXXXXX); "
		.. "etmp=$(mktemp -d %s/eval-tmp-XXXXXX); "
		.. "trap 'rm -rf -- \"$vdir\" \"$etmp\"' EXIT; "
		.. "%s"
		.. "find \"$vdir\" -mindepth 1 \\( %s \\) -prune -exec rm -rf {} +; "
		.. "chmod -R u+rwX -- \"$vdir\"; "
		.. "trap - EXIT; "
		.. "printf '%%s\\n%%s\\n' \"$vdir\" \"$etmp\""
	):format(
		quoted(scratch_parent),
		quoted(scratch_parent),
		quoted(scratch_parent),
		copy_stmt,
		EXCLUDE_FIND_EXPR
	)
	local res = host.sh(cmd, { timeout = 300, split = true })
	if sh_failed(res) then
		error("stage_eval_dirs failed: " .. sh_detail(res), 0)
	end
	local lines = {}
	local out: string = res.out or ""
	for ln in out:gmatch("[^\r\n]+") do
		table.insert(lines, ln)
	end
	assert(#lines >= 2 and lines[1] ~= "" and lines[2] ~= "", "stage_eval_dirs returned unexpected output")
	return lines[1], lines[2]
end

local function cleanup_eval_dirs(verify_dir: string?, eval_tmp: string?)
	local targets = {}
	if verify_dir then
		table.insert(targets, quoted(verify_dir))
	end
	if eval_tmp then
		table.insert(targets, quoted(eval_tmp))
	end
	if #targets == 0 then
		return
	end
	local joined = table.concat(targets, " ")
	local res = host.sh(("chmod -R u+rwX -- %s 2>/dev/null || true; rm -rf -- %s"):format(joined, joined), { timeout = 60 })
	if sh_failed(res) then
		error("cleanup_eval_dirs failed: " .. sh_detail(res), 0)
	end
end

local function build_eval_env(verify_dir: string, eval_tmp: string, eval_opts: EvalOptions?): { [string]: string }
	local env: { [string]: string } = {}
	if eval_opts ~= nil and eval_opts.env ~= nil then
		for k, v in eval_opts.env do
			env[k] = v
		end
	end
	env.CLIMB_VERIFY = "1"
	env.GIT_CEILING_DIRECTORIES = verify_dir
	env.TMPDIR = eval_tmp
	env.TMP = eval_tmp
	env.TEMP = eval_tmp
	return env
end

local function interpret_eval_result(
	res: any,
	duration_ms: number,
	timeout_secs: number,
	min_score: number?,
	max_score: number?
): EvalOutcome
	local out_txt = trim(res.out or "")
	local err_txt = trim(res.err or "")
	local combined = if out_txt ~= "" and err_txt ~= "" then err_txt .. "\n" .. out_txt
		elseif out_txt ~= "" then out_txt else err_txt
	local tail = tail_chars(combined, OUTPUT_TAIL_MAX)
	local err_msg: string? = if res.timed_out
		then ("evaluator timed out after %ds\n%s"):format(timeout_secs, tail)
		elseif res.code ~= 0 then ("evaluator exited %s\n%s"):format(tostring(res.code), tail)
		else nil
	if err_msg then
		return { ok = false, duration_ms = duration_ms, output_tail = tail, error = err_msg }
	end
	local score = climb.parse_score(res.out or "")
	if score == nil then
		return {
			ok = false,
			duration_ms = duration_ms,
			output_tail = tail,
			error = "evaluator exited 0 but printed no finite numeric score\n" .. tail,
		}
	end
	if not climb.score_in_bounds(score, min_score, max_score) then
		local lo = if min_score ~= nil then climb.format_score(min_score) else "-1e100"
		local hi = if max_score ~= nil then climb.format_score(max_score) else "1e100"
		return {
			ok = false,
			duration_ms = duration_ms,
			output_tail = tail,
			error = ("score %s outside valid bounds [%s, %s]\n%s"):format(climb.format_score(score), lo, hi, tail),
		}
	end
	return { ok = true, score = score, duration_ms = duration_ms, output_tail = tail }
end

function climb.evaluate_clean(
	base_dir: string,
	candidate_dir: string,
	keep: { string },
	eval_command: string,
	scratch_parent: string,
	timeout_secs: number,
	min_score: number?,
	max_score: number?,
	eval_opts: EvalOptions?
): EvalOutcome
	assert(#keep > 0, "keep must be non-empty")
	assert(timeout_secs >= 1, "timeout_secs must be >= 1")
	local verify_dir: string? = nil
	local eval_tmp: string? = nil
	local started = os.clock()
	local network = if eval_opts ~= nil and eval_opts.network ~= nil then eval_opts.network else true
	local ok_all, result_or_err = host.try(function(): EvalOutcome
		local staged, vdir, etmp = pcall(stage_eval_dirs, base_dir, scratch_parent)
		if not staged then
			return {
				ok = false,
				duration_ms = math.floor((os.clock() - started) * 1000),
				output_tail = "",
				error = tostring(vdir),
			}
		end
		verify_dir = vdir
		eval_tmp = etmp
		local on_overlay: OverlayHook? = if eval_opts ~= nil then eval_opts.on_overlay else nil
		local overlaid, overlay_err = pcall(climb.overlay_keep_files, candidate_dir, vdir, keep, "stage", on_overlay)
		if not overlaid then
			return {
				ok = false,
				duration_ms = math.floor((os.clock() - started) * 1000),
				output_tail = "",
				error = tostring(overlay_err),
			}
		end
		local res = host.sh(eval_command, {
			cwd = vdir,
			timeout = timeout_secs,
			split = true,
			network = network,
			env = build_eval_env(vdir, etmp, eval_opts),
		})
		return interpret_eval_result(res, math.floor((os.clock() - started) * 1000), timeout_secs, min_score, max_score)
	end)
	local cleaned, clean_err = pcall(cleanup_eval_dirs, verify_dir, eval_tmp)
	if not ok_all then
		local message = tostring(result_or_err)
		if not cleaned then
			message ..= "\ncleanup: " .. tostring(clean_err)
		end
		error(message, 0)
	end
	if not cleaned then
		error(clean_err, 0)
	end
	return result_or_err
end

local function validate_score_bounds(min_score: number?, max_score: number?)
	if min_score ~= nil then
		assert(is_finite(min_score) and math.abs(min_score) <= MAX_PLAUSIBLE_SCORE, "min_score must be finite")
	end
	if max_score ~= nil then
		assert(is_finite(max_score) and math.abs(max_score) <= MAX_PLAUSIBLE_SCORE, "max_score must be finite")
	end
	if min_score ~= nil and max_score ~= nil then
		assert(min_score <= max_score, "min_score must be <= max_score")
	end
end

local function validate_plan(plan: Plan)
	assert(#plan.keep > 0, "keep must list at least one submission file")
	local seen: { [string]: boolean } = {}
	for i, raw in plan.keep do
		local norm = climb.validate_keep_path(raw)
		assert(not seen[norm], "duplicate submission file in keep: " .. norm)
		seen[norm] = true
		plan.keep[i] = norm
	end
	assert(type(plan.eval_command) == "string" and trim(plan.eval_command) ~= "", "eval must not be empty")
	assert(plan.eval_network == nil or type(plan.eval_network) == "boolean", "eval_network must be a boolean")
	plan.eval_env = normalize_eval_env(plan.eval_env)
	plan.worker_prompt_suffix = normalize_prompt_suffix("worker_prompt_suffix", plan.worker_prompt_suffix)
	plan.referee_prompt_suffix = normalize_prompt_suffix("referee_prompt_suffix", plan.referee_prompt_suffix)
	validate_score_bounds(plan.min_score, plan.max_score)
	assert(climb.score_in_bounds(plan.baseline_score, plan.min_score, plan.max_score), "baseline_score outside valid bounds")
	assert(plan.eval_timeout_secs >= 1, "eval_timeout_secs must be >= 1")
	local prev = plan.baseline_score
	for _, target in plan.targets do
		assert(climb.score_in_bounds(target, plan.min_score, plan.max_score), "target outside valid bounds: " .. tostring(target))
		assert(climb.is_better(plan.direction, target, prev),
			("targets must strictly %s from %s, got %s"):format(plan.direction, tostring(prev), tostring(target)))
		prev = target
	end
end

local function load_plan(state_dir: string): Plan
	local path = state_dir .. "/plan.json"
	local raw, err = host.read(path)
	assert(raw, "read " .. path .. " (call climb.init first): " .. tostring(err))
	local decoded, decode_err = json.decode(raw)
	assert(type(decoded) == "table", ("corrupt JSON in %s: %s"):format(path, tostring(decode_err or type(decoded))))
	local plan: Plan = decoded
	plan.targets = plan.targets or {}
	validate_plan(plan)
	return plan
end

local function load_state(state_dir: string): RunState
	local path = state_dir .. "/state.json"
	local raw, err = host.read(path)
	assert(raw, "read " .. path .. ": " .. tostring(err))
	local decoded, decode_err = json.decode(raw)
	assert(type(decoded) == "table", ("corrupt JSON in %s: %s"):format(path, tostring(decode_err or type(decoded))))
	return decoded
end

local function dedup_scores(scores: { number }): { number }
	local out = {}
	for _, sc in scores do
		if #out == 0 or not scores_equal(out[#out], sc) then
			table.insert(out, sc)
		end
	end
	return out
end

local function text_from_reply(reply: any): string
	local parts = {}
	for _, step in reply.steps or {} do
		if step.type == "model_output" then
			for _, part in step.content or {} do
				if part.type == "text" and type(part.text) == "string" and part.text ~= "" then
					table.insert(parts, part.text)
				end
			end
		end
	end
	return table.concat(parts, "\n")
end

type StatelessReply =
	{ kind: "ok", text: string, usage: UsageCounts? }
	| { kind: "error", error: string }

local function decode_stateless_reply(ok: boolean, raw: string): StatelessReply
	if not ok then
		return { kind = "error", error = raw }
	end
	local payload = decode_table(raw)
	if not payload then
		return { kind = "error", error = "its result is not JSON" }
	end
	local usage: UsageCounts? = if type(payload.usage) == "table" then (payload.usage :: any) else nil
	return { kind = "ok", text = tostring(payload.text or ""), usage = usage }
end

function climb.is_code_write_lua(code: string): boolean
	return code:find("write%s*%(") ~= nil
		or code:find("edit%s*%(") ~= nil
		or code:find("patch%s*%(") ~= nil
		or code:find("open%s*%([^%)]*,%s*[\"'][^\"']*[wa]") ~= nil
		or code:find(">>?%s*[%w%./_%-\"']") ~= nil
		or code:find("%f[%w]tee%s") ~= nil
		or code:find("%f[%w]sed%s+%-i") ~= nil
		or code:find("%f[%w]perl%s+%-i") ~= nil
		or code:find("cat%s*<<") ~= nil
end

local function resolve_safe_stage(ipc_dir: string, raw_rel: string): string
	assert(type(raw_rel) == "string" and raw_rel ~= "" and raw_rel:sub(1, 1) ~= "/", "invalid staged_rel")
	local parts = {}
	for _, part in raw_rel:split("/") do
		assert(part ~= "" and part ~= "." and part ~= "..", "unsafe staged_rel: " .. raw_rel)
		table.insert(parts, part)
	end
	local path = ipc_dir .. "/" .. table.concat(parts, "/")
	local st = host.stat(path)
	assert(st and st.type == "dir", "staged directory missing")
	return path
end

local function island_best_dir(state_dir: string, island_id: number): string
	return ("%s/islands/island-%02d/best"):format(state_dir, island_id)
end

local function leg_host_dir(state_dir: string, leg_number: number): string
	return ("%s/legs/leg-%04d"):format(state_dir, leg_number)
end

local function promote_incumbent(
	state_dir: string,
	source_dir: string,
	keep: { string },
	apply: boolean,
	on_overlay: OverlayHook?
)
	local best_dir = state_dir .. "/best"
	mkdir_p(best_dir)
	climb.overlay_keep_files(source_dir, best_dir, keep, "checkpoint", on_overlay)
	if apply then
		climb.overlay_keep_files(source_dir, host.cwd, keep, "apply", on_overlay)
	end
end

local function reply_finish(ipc: string, stop: boolean)
	if stop then
		write_json_atomic(ipc .. "/finish-resp.json", { action = "stop" })
	else
		write_json_atomic(ipc .. "/finish-resp.json", { action = "continue", message = CONTINUATION_PROMPT })
	end
end

local function child_loop(parent_M: any, leg_prefix: string?): any
	local printer: ((...any) -> ())? = nil
	if leg_prefix then
		printer = function(...: any)
			local parts = table.pack(...)
			local strs = {}
			for i = 1, parts.n do
				table.insert(strs, tostring(parts[i]))
			end
			local line = sanitize_snippet(table.concat(strs, "\t"), 240)
			if line ~= "" then
				host.log(leg_prefix .. line)
			end
		end
	end
	if coroutine.running() == nil then
		if printer then
			local globals: any = _G
			globals.print = printer
		end
		return parent_M
	end
	local child_env: { [any]: any } = setmetatable({}, { __index = _G }) :: any
	if printer then
		child_env.print = printer
	end
	child_env._G = child_env
	local chunk: (() -> any)?, err: string? = host.load(host.default_loop, "=loop", child_env)
	if not chunk then
		error(tostring(err), 0)
	end
	local child_M = chunk()
	child_M.provider = parent_M.provider
	child_M.xhigh = parent_M.xhigh
	child_M.model = parent_M.model
	child_M.effort = parent_M.effort
	child_M.shell_network = parent_M.shell_network
	child_M.request_seconds = parent_M.request_seconds
	child_M.max_output_tokens = parent_M.max_output_tokens
	child_M.output_limit = parent_M.output_limit
	child_M.context_mode = parent_M.context_mode
	child_M.compact_at = parent_M.compact_at
	return child_M
end

local function run_stateless_call(M: any, prompt: string, model: string, effort: string?, rates: TokenRates?): string
	M = child_loop(M, nil)
	M.tools = {}
	local reply = M.request("Respond with ONLY valid JSON.", {
		{ type = "user_input", content = { { type = "text", text = prompt } } },
	}, model, effort)
	return json.encode({
		text = text_from_reply(reply),
		usage = reply_usage(reply.usage, rates),
	})
end

type WorkerTelemetry = {
	ipc_dir: string,
	leg_started: number,
	total_usage: UsageCounts,
	live_ctx: number,
	steps: { StepDigest },
	pending_note: string,
	turns: number,
}

local function flush_worker_telemetry(tel: WorkerTelemetry)
	write_json_atomic(tel.ipc_dir .. "/telemetry.json", {
		live_context_tokens = tel.live_ctx,
		usage = tel.total_usage,
		steps = tel.steps,
		elapsed_secs = os.clock() - tel.leg_started,
		turns = tel.turns,
	})
end

local function make_worker_eval_fn(ipc_dir: string, keep_list: { string }, eval_wait_secs: number): (string?) -> any
	local req_seq = 0
	return function(candidate_path: string?): any
		req_seq += 1
		local req_id = ("%d-%d"):format(now_ms(), req_seq)
		local staged_rel = "stage-" .. req_id
		local stage_dir = ipc_dir .. "/" .. staged_rel
		stage_candidate(candidate_path, host.cwd, stage_dir, keep_list)
		write_json_atomic(ipc_dir .. "/req-" .. req_id .. ".json", {
			req_id = req_id,
			staged_rel = staged_rel,
		})
		local resp = wait_json_file(ipc_dir .. "/resp-" .. req_id .. ".json", eval_wait_secs, 0.02)
		remove_tree(stage_dir)
		if not resp then
			error("climb_eval timed out waiting for host evaluator", 0)
		end
		if not resp.ok then
			error("climb_eval failed: " .. tostring(resp.error or resp.output_tail), 0)
		end
		return resp
	end
end

local function install_worker_hooks(M: any, tel: WorkerTelemetry, rates: TokenRates?)
	local orig_request = M.request
	M.request = function(system: string, req_steps: { any }, req_model: string?, req_effort: string?, cache_key: string?)
		local reply = orig_request(system, req_steps, req_model, req_effort, cache_key)
		local u = reply.usage or {}
		local ctx_tok = u.initial_input_tokens or u.total_input_tokens or 0
		if ctx_tok > 0 then
			tel.live_ctx = ctx_tok
		end
		add_usage(tel.total_usage, reply_usage(u, rates), rates)
		local txt = text_from_reply(reply)
		if txt ~= "" then
			tel.pending_note = sanitize_snippet(txt, 220)
		end
		flush_worker_telemetry(tel)
		return reply
	end

	for _, tool in M.tools do
		if tool.name == "lua" then
			tool.run({ code = "for k in pairs(_G) do _G[k] = nil end" })
		end
		local orig_tool_run = tool.run
		local tool_name = tool.name
		tool.run = function(args: { [string]: any })
			local summary_src = if tool_name == "lua" and type(args) == "table" and type(args.code) == "string"
				then args.code
				else json.encode(args)
			local started = os.clock()
			local digest: StepDigest = {
				note = tel.pending_note,
				tool = tool_name,
				command_summary = sanitize_snippet(summary_src, COMMAND_SUMMARY_MAX),
				output_summary = "",
				is_code_write = if tool_name == "lua" then climb.is_code_write_lua(summary_src) else false,
				at_secs = started - tel.leg_started,
				duration_secs = nil,
			}
			tel.pending_note = ""
			table.insert(tel.steps, digest)
			flush_worker_telemetry(tel)
			local out, is_err, extra = orig_tool_run(args)
			digest.duration_secs = os.clock() - started
			digest.output_summary = sanitize_snippet(tostring(out or ""), OUTPUT_SUMMARY_MAX)
			flush_worker_telemetry(tel)
			return out, is_err, extra
		end
	end
end

local function filter_worker_functions(M: any, ipc_dir: string, keep: { string }, eval_wait_secs: number)
	local filtered = {}
	for _, fn in M.functions do
		if fn.name ~= "climb" and fn.name ~= "agents" and fn.name ~= "agent" and not fn.lead then
			table.insert(filtered, fn)
		end
	end
	table.insert(filtered, {
		name = "climb_eval",
		usage = "climb_eval(path?) -> {ok, score, improved, duration_ms, output}: validates submission files in a clean host checkout and checkpoints any new session best.",
		run = make_worker_eval_fn(ipc_dir, keep, eval_wait_secs),
	})
	M.functions = filtered
end

local function run_worker_turns(M: any, worker_system: string, talk: any, tel: WorkerTelemetry, ipc_dir: string)
	while true do
		tel.turns += 1
		M.turn(worker_system, talk)
		flush_worker_telemetry(tel)
		local finish_resp = ipc_dir .. "/finish-resp.json"
		rm_f(finish_resp)
		write_json_atomic(ipc_dir .. "/finish-req.json", {
			turns = tel.turns,
			live_context_tokens = tel.live_ctx,
			elapsed_secs = os.clock() - tel.leg_started,
		})
		local decided = wait_json_file(finish_resp, 180, 0.05, true)
		if not decided or decided.action ~= "continue" then
			break
		end
		talk:say(decided.message or CONTINUATION_PROMPT)
	end
end

local function run_worker_process(
	M: any,
	leg_number: number,
	plan: Plan,
	starting_score: number,
	target_hint: number?,
	model: string,
	effort: string?,
	leg_max_seconds: number,
	context_window: number,
	eval_wait_secs: number,
	rates: TokenRates?
): string
	local leg_prefix = ("[leg %02d] "):format(leg_number)
	M = child_loop(M, leg_prefix)
	M.model = model
	M.effort = effort or M.effort
	M.compact_at = math.max(M.compact_at or 150000, math.floor(context_window * 0.85))
	M.call_seconds = math.max(600, eval_wait_secs + 30)
	M.wait = nil
	M.before_finish = nil
	M.agent_before_finish = nil

	local ipc_dir = (host.env("TMPDIR") :: string? or "/tmp") .. "/climb-ipc"
	mkdir_p(ipc_dir)
	filter_worker_functions(M, ipc_dir, plan.keep, eval_wait_secs)

	local worker_system = M.system_prompt()
	assert(host.write(host.cwd .. "/.climb-ipc-ptr", ipc_dir))

	local tel: WorkerTelemetry = {
		ipc_dir = ipc_dir,
		leg_started = os.clock(),
		total_usage = zero_usage(),
		live_ctx = 0,
		steps = {},
		pending_note = "",
		turns = 0,
	}
	install_worker_hooks(M, tel, rates)

	local talk = M.Conversation.new(model)
	talk:say(climb.build_worker_prompt(plan, starting_score, target_hint))

	local ok, run_err = host.timed(leg_max_seconds, run_worker_turns, M, worker_system, talk, tel, ipc_dir)
	return json.encode({
		ok = ok,
		error = if ok then nil else tostring(run_err),
		turns = tel.turns,
		usage = tel.total_usage,
		steps = tel.steps,
		live_context_tokens = tel.live_ctx,
		ipc_dir = ipc_dir,
	})
end

type VerifiedSeed = { dir: string, score: number, hash: string }

type RunContext = {
	M: any,
	state_dir: string,
	base_dir: string,
	best_dir: string,
	plan: Plan,
	state: RunState,
	workers: number,
	swarm_mode: SwarmMode,
	apply: boolean,
	referee_enabled: boolean,
	plateau_threshold: number,
	referee_wall_secs: number,
	min_calls_referee: number,
	context_window_override: number?,
	worker_effort: string?,
	referee_effort: string,
	referee_model_override: string?,
	run_eval_opts: EvalOptions,
	on_overlay: OverlayHook?,
	max_concurrent_evals: number?,
	eval_wait_secs: number,
	models: { string },
	rates: TokenRates?,
	leg_max_requests: number,
	leg_max_output: number?,
	leg_max_seconds: number,
	leg_budget_usd: number?,
	max_requests_opt: number?,
	max_output_opt: number?,
	max_seconds_opt: number?,
	budget_usd_opt: number?,
	max_legs: number?,
	verified_seeds: { VerifiedSeed },
	run_started: number,
	next_leg_number: number,
	legs_launched: number,
	slots: { SlotState },
	children: { [number]: ChildEntry },
	active_spawns: number,
	eval_queue: { PendingEval },
	active_evals: number,
}

local function resolve_eval_opts(
	M: any,
	plan_net: boolean?,
	opt_net: boolean?,
	plan_env: { [string]: string }?,
	opt_env: { [string]: string }?,
	on_overlay: OverlayHook?
): EvalOptions
	local network = if opt_net ~= nil then opt_net elseif plan_net ~= nil then plan_net else (M.shell_network ~= false)
	return {
		network = network,
		env = merge_eval_env(plan_env, opt_env),
		on_overlay = on_overlay,
	}
end

local function parse_init_keep(raw_keep: any): { string }
	local keep: { string } = {}
	if type(raw_keep) == "string" then
		table.insert(keep, climb.validate_keep_path(raw_keep))
	elseif type(raw_keep) == "table" then
		for _, item in raw_keep do
			table.insert(keep, climb.validate_keep_path(item))
		end
	else
		error("climb.init: keep must be a file path or list of file paths", 0)
	end
	assert(#keep > 0, "climb.init: keep must list at least one file")
	return keep
end

local function build_init_plan(opts: { [string]: any }, keep: { string }, direction: Direction, eval_timeout: number,
	min_score: number?, max_score: number?, eval_network: boolean?, eval_env: { [string]: string }?,
	baseline_score: number): Plan
	local goal = if type(opts.goal) == "string" and trim(opts.goal) ~= ""
		then trim(opts.goal)
		else ("%s %s"):format(direction, table.concat(keep, ", "))
	local targets: { number } = {}
	if type(opts.targets) == "table" then
		for _, v in opts.targets do
			table.insert(targets, v)
		end
	end
	local plan: Plan = {
		goal = goal,
		keep = keep,
		eval_command = trim(opts.eval),
		direction = direction,
		unit = if type(opts.unit) == "string" then trim(opts.unit) else "",
		baseline_score = baseline_score,
		hint_first_leg = opts.hint_first_leg == true,
		targets = targets,
		min_score = min_score,
		max_score = max_score,
		eval_timeout_secs = eval_timeout,
		eval_network = eval_network,
		eval_env = eval_env,
		worker_prompt_suffix = normalize_prompt_suffix("worker_prompt_suffix", opts.worker_prompt_suffix),
		referee_prompt_suffix = normalize_prompt_suffix("referee_prompt_suffix", opts.referee_prompt_suffix),
		leg_max_requests = opts.leg_max_requests,
		max_requests = opts.max_requests,
		leg_max_output_tokens = opts.leg_max_output_tokens,
		max_output_tokens = opts.max_output_tokens,
		leg_max_seconds = opts.leg_max_seconds,
		max_seconds = opts.max_seconds,
		leg_budget_usd = opts.leg_budget_usd,
		budget_usd = opts.budget_usd,
		rates = opts.rates,
	}
	validate_plan(plan)
	return plan
end

local BIND_OPTIONS = {
	on_overlay = "function",
}
local INIT_OPTIONS = {
	keep = "any", eval = "any", direction = "any", goal = "string", unit = "string", hint_first_leg = "boolean",
	targets = "table", min_score = "number", max_score = "number", eval_timeout_secs = "number", eval_network = "boolean",
	eval_env = "any", worker_prompt_suffix = "string", referee_prompt_suffix = "string", state_dir = "any", rates = "table",
	max_requests = "number", max_output_tokens = "number", max_seconds = "number", budget_usd = "number",
	leg_max_requests = "number", leg_max_output_tokens = "number", leg_max_seconds = "number", leg_budget_usd = "number",
}
local RUN_OPTIONS = {
	workers = "number", swarm_mode = "string", models = "any", effort = "string", referee_model = "string",
	referee_effort = "string", referee = "boolean", plateau_threshold = "number", referee_wall_secs = "number",
	min_calls_before_referee = "number", context_window = "number", seed_dirs = "table", eval_network = "boolean",
	eval_env = "any", worker_prompt_suffix = "string", referee_prompt_suffix = "string", max_concurrent_evals = "number",
	apply = "boolean", state_dir = "any", rates = "table",
	max_legs = "number", max_requests = "number", max_output_tokens = "number", max_seconds = "number",
	budget_usd = "number", leg_max_requests = "number", leg_max_output_tokens = "number", leg_max_seconds = "number",
	leg_budget_usd = "number",
}

local function climb_init(M: any, opts: { [string]: any }, on_overlay: OverlayHook?)
	assert(type(opts) == "table", "climb.init expects an options table")
	check_options("climb.init", opts, INIT_OPTIONS)
	local state_dir = normalize_state_dir(opts.state_dir)
	local keep = parse_init_keep(opts.keep)
	assert(type(opts.eval) == "string" and trim(opts.eval) ~= "", "climb.init: eval command is required")
	assert(type(opts.direction) == "string", "climb.init: direction ('minimize' or 'maximize') is required")
	local direction = climb.parse_direction(opts.direction)
	local eval_timeout: number = if type(opts.eval_timeout_secs) == "number" then opts.eval_timeout_secs else DEFAULT_EVAL_TIMEOUT_SECS
	assert(eval_timeout >= 1, "eval_timeout_secs must be >= 1")
	local min_score: number? = opts.min_score
	local max_score: number? = opts.max_score
	validate_score_bounds(min_score, max_score)
	local eval_network: boolean? = opts.eval_network
	local eval_env = normalize_eval_env(opts.eval_env)
	local init_eval_opts = resolve_eval_opts(M, eval_network, nil, eval_env, nil, on_overlay)

	local base_dir = state_dir .. "/base"
	copy_clean_tree(host.cwd, base_dir, state_dir)

	local baseline = climb.evaluate_clean(
		base_dir, base_dir, keep, trim(opts.eval), host.copies, eval_timeout, min_score, max_score, init_eval_opts)
	if not baseline.ok or baseline.score == nil then
		remove_tree(base_dir)
		error("climb.init baseline eval failed: " .. tostring(baseline.error), 0)
	end

	local plan = build_init_plan(
		opts, keep, direction, eval_timeout, min_score, max_score, eval_network, eval_env, baseline.score)
	for _, sub in { "islands", "legs", "history.jsonl", "eval_events.jsonl", "best" } do
		remove_tree(state_dir .. "/" .. sub)
	end
	local best_dir = state_dir .. "/best"
	mkdir_p(best_dir)
	climb.overlay_keep_files(base_dir, best_dir, keep, "checkpoint", on_overlay)
	write_json_atomic(state_dir .. "/plan.json", plan)

	local state: RunState = {
		incumbent_score = baseline.score,
		incumbent_leg = nil,
		pool_consecutive_stalls = 0,
		total_usage = zero_usage(),
		islands = {},
		completed_legs = {},
	}
	write_json_atomic(state_dir .. "/state.json", state)
	host.log(("climb: initialized %s · baseline = %s%s (%dms)")
		:format(state_dir, climb.format_score(baseline.score), unit_pad(plan.unit), baseline.duration_ms))
	return { plan = plan, state = state, baseline_ms = baseline.duration_ms }
end

local function climb_eval(M: any, target: string?, state_dir_opt: string?, on_overlay: OverlayHook?)
	local state_dir = normalize_state_dir(state_dir_opt)
	local plan = load_plan(state_dir)
	local which = if target == nil or target == "" then "best" else target
	local cleanup_dir: string? = nil
	local eval_opts = resolve_eval_opts(M, plan.eval_network, nil, plan.eval_env, nil, on_overlay)
	local ok_ev, outcome_or_err = host.try(function(): EvalOutcome
		local cand_dir: string
		if which == "best" then
			cand_dir = state_dir .. "/best"
		elseif which == "workspace" then
			cand_dir = host.cwd
		else
			local resolved = if which:sub(1, 1) == "/" then which else host.cwd .. "/" .. which
			local st = host.stat(resolved)
			assert(st, "candidate path not found: " .. which)
			if st.type == "dir" then
				cand_dir = resolved
			else
				local mk = host.sh(("mkdir -p -- %s && mktemp -d %s/climb-eval-stage-XXXXXX"):format(
					quoted(host.copies), quoted(host.copies)), { timeout = 30, split = true })
				assert(mk.code == 0, "mktemp failed for eval stage: " .. trim(mk.err or mk.out))
				local stage = trim(mk.out or "")
				assert(stage ~= "", "mktemp returned empty stage path")
				cleanup_dir = stage
				stage_candidate(which, host.cwd, stage, plan.keep, on_overlay)
				cand_dir = stage
			end
		end
		return climb.evaluate_clean(
			state_dir .. "/base", cand_dir, plan.keep, plan.eval_command, host.copies, plan.eval_timeout_secs,
			plan.min_score, plan.max_score, eval_opts)
	end)
	if cleanup_dir then
		remove_tree(cleanup_dir)
	end
	if not ok_ev then
		error(outcome_or_err, 0)
	end
	local outcome = outcome_or_err
	return {
		target = which,
		ok = outcome.ok,
		score = outcome.score,
		duration_ms = outcome.duration_ms,
		output_tail = outcome.output_tail,
		error = outcome.error,
	}
end

local function climb_status(state_dir_opt: string?)
	local state_dir = normalize_state_dir(state_dir_opt)
	local plan = load_plan(state_dir)
	local state = load_state(state_dir)
	return {
		state_dir = state_dir,
		goal = plan.goal,
		keep = plan.keep,
		direction = plan.direction,
		unit = plan.unit,
		baseline_score = plan.baseline_score,
		incumbent_score = state.incumbent_score,
		incumbent_leg = state.incumbent_leg,
		pool_consecutive_stalls = state.pool_consecutive_stalls,
		total_usage = state.total_usage,
		islands = state.islands,
		completed_legs = #state.completed_legs,
	}
end

local function parse_run_models(M: any, raw_models: any): { string }
	local models: { string } = {}
	if raw_models == nil then
		table.insert(models, M.agent_model or M.model)
	elseif type(raw_models) == "string" then
		assert(raw_models ~= "", "climb.run: models must be model IDs")
		table.insert(models, raw_models)
	elseif type(raw_models) == "table" then
		local count = 0
		for k, m in raw_models do
			assert(type(k) == "number" and k >= 1 and k % 1 == 0 and k <= #raw_models,
				"climb.run: models must be a list of model IDs")
			assert(type(m) == "string" and m ~= "", "climb.run: models must be model IDs")
			count += 1
		end
		assert(count > 0 and count == #raw_models, "climb.run: models must be a non-empty list of model IDs")
		for i = 1, count do
			table.insert(models, raw_models[i])
		end
	else
		error("climb.run: models must be a model ID or list of model IDs", 0)
	end
	assert(#models > 0, "climb.run requires at least one model")
	return models
end

local function verify_seed_dirs(
	state_dir: string,
	base_dir: string,
	plan: Plan,
	state: RunState,
	run_eval_opts: EvalOptions,
	apply: boolean,
	seed_dirs: any
): { VerifiedSeed }
	local verified: { VerifiedSeed } = {}
	if type(seed_dirs) ~= "table" then
		return verified
	end
	for idx, seed_dir in seed_dirs do
		local ev = climb.evaluate_clean(
			base_dir, seed_dir, plan.keep, plan.eval_command, host.copies, plan.eval_timeout_secs,
			plan.min_score, plan.max_score, run_eval_opts)
		assert(ev.ok and ev.score ~= nil, ("seed #%d (%s) failed eval: %s"):format(idx, tostring(seed_dir), tostring(ev.error)))
		local h = climb.hash_keep_files(seed_dir, plan.keep)
		host.log(("climb: verified seed #%d (%s) -> %s%s")
			:format(idx, seed_dir, climb.format_score(ev.score), unit_pad(plan.unit)))
		if climb.is_better(plan.direction, ev.score, state.incumbent_score) then
			promote_incumbent(state_dir, seed_dir, plan.keep, apply, run_eval_opts.on_overlay)
			state.incumbent_score = ev.score
		end
		table.insert(verified, { dir = seed_dir, score = ev.score, hash = h })
	end
	return verified
end

local function ensure_run_islands(
	state_dir: string,
	best_dir: string,
	plan: Plan,
	state: RunState,
	workers: number,
	verified_seeds: { VerifiedSeed },
	on_overlay: OverlayHook?
)
	while #state.islands < workers do
		local island_id = #state.islands + 1
		local ibest = island_best_dir(state_dir, island_id)
		mkdir_p(ibest)
		local init_score, init_hash
		if #verified_seeds == 0 then
			climb.overlay_keep_files(best_dir, ibest, plan.keep, "checkpoint", on_overlay)
			init_score = state.incumbent_score
			init_hash = climb.hash_keep_files(ibest, plan.keep)
		else
			local seed = verified_seeds[((island_id - 1) % #verified_seeds) + 1]
			climb.overlay_keep_files(seed.dir, ibest, plan.keep, "checkpoint", on_overlay)
			init_score = seed.score
			init_hash = seed.hash
		end
		table.insert(state.islands, {
			island = island_id,
			best_score = init_score,
			best_hash = init_hash,
			legs_completed = 0,
			consecutive_stalls = 0,
			usage = zero_usage(),
			score_history = { init_score },
		})
	end
	write_json_atomic(state_dir .. "/state.json", state)
end

local function initial_run_slots(state: RunState, workers: number): (number, { SlotState })
	local next_leg_number = #state.completed_legs + 1
	for _, rec in state.completed_legs do
		next_leg_number = math.max(next_leg_number, rec.leg + 1)
	end
	local slots: { SlotState } = {}
	for i = 1, workers do
		slots[i] = { phase = "idle" :: "idle" }
	end
	return next_leg_number, slots
end

local function apply_run_prompt_suffixes(plan: Plan, opts: { [string]: any }): Plan
	if opts.worker_prompt_suffix == nil and opts.referee_prompt_suffix == nil then
		return plan
	end
	local merged: Plan = table.clone(plan)
	if opts.worker_prompt_suffix ~= nil then
		merged.worker_prompt_suffix = normalize_prompt_suffix("worker_prompt_suffix", opts.worker_prompt_suffix)
	end
	if opts.referee_prompt_suffix ~= nil then
		merged.referee_prompt_suffix = normalize_prompt_suffix("referee_prompt_suffix", opts.referee_prompt_suffix)
	end
	return merged
end

local function new_run_context(M: any, opts: { [string]: any }, on_overlay: OverlayHook?): RunContext
	local state_dir = normalize_state_dir(opts.state_dir)
	local plan, state = apply_run_prompt_suffixes(load_plan(state_dir), opts), load_state(state_dir)
	local base_dir, best_dir = state_dir .. "/base", state_dir .. "/best"
	local workers: number = if type(opts.workers) == "number" then math.floor(opts.workers) else 1
	assert(workers >= 1 and workers <= 16, "workers must be between 1 and 16")
	local swarm_mode: SwarmMode = if type(opts.swarm_mode) == "string" then climb.parse_swarm_mode(opts.swarm_mode) else "greedy"
	local apply = opts.apply ~= false
	local run_eval_opts = resolve_eval_opts(M, plan.eval_network, opts.eval_network, plan.eval_env, normalize_eval_env(opts.eval_env), on_overlay)
	local max_concurrent_evals: number? = nil
	if opts.max_concurrent_evals ~= nil then
		assert(opts.max_concurrent_evals >= 1, "max_concurrent_evals must be >= 1")
		max_concurrent_evals = math.floor(opts.max_concurrent_evals)
	end
	local eval_slots = if max_concurrent_evals ~= nil then math.min(workers, max_concurrent_evals) else workers
	local max_requests_opt = opts.max_requests or plan.max_requests
	local max_output_opt = opts.max_output_tokens or plan.max_output_tokens
	local max_seconds_opt = opts.max_seconds or plan.max_seconds
	local budget_usd_opt = opts.budget_usd or plan.budget_usd
	local has_total_cap = max_requests_opt ~= nil or max_output_opt ~= nil or max_seconds_opt ~= nil or budget_usd_opt ~= nil
	local verified_seeds = verify_seed_dirs(state_dir, base_dir, plan, state, run_eval_opts, apply, opts.seed_dirs)
	ensure_run_islands(state_dir, best_dir, plan, state, workers, verified_seeds, on_overlay)
	local next_leg_number, slots = initial_run_slots(state, workers)
	return {
		M = M, state_dir = state_dir, base_dir = base_dir, best_dir = best_dir, plan = plan, state = state,
		workers = workers, swarm_mode = swarm_mode, apply = apply, referee_enabled = opts.referee ~= false,
		plateau_threshold = if type(opts.plateau_threshold) == "number" then opts.plateau_threshold else DEFAULT_PLATEAU_THRESHOLD,
		referee_wall_secs = if type(opts.referee_wall_secs) == "number" then opts.referee_wall_secs else DEFAULT_REFEREE_WALL_SECS,
		min_calls_referee = if type(opts.min_calls_before_referee) == "number" then opts.min_calls_before_referee else DEFAULT_MIN_CALLS_BEFORE_REFEREE,
		context_window_override = if type(opts.context_window) == "number" then math.max(20000, opts.context_window) else nil,
		worker_effort = if type(opts.effort) == "string" then opts.effort else M.effort,
		referee_effort = if type(opts.referee_effort) == "string" then opts.referee_effort else "medium",
		referee_model_override = if type(opts.referee_model) == "string" and opts.referee_model ~= "" then opts.referee_model else nil,
		run_eval_opts = run_eval_opts, on_overlay = on_overlay, max_concurrent_evals = max_concurrent_evals,
		eval_wait_secs = math.ceil(workers / eval_slots) * plan.eval_timeout_secs + 120,
		models = parse_run_models(M, opts.models), rates = opts.rates or plan.rates,
		leg_max_requests = opts.leg_max_requests or plan.leg_max_requests or DEFAULT_LEG_MAX_REQUESTS,
		leg_max_output = opts.leg_max_output_tokens or plan.leg_max_output_tokens,
		leg_max_seconds = opts.leg_max_seconds or plan.leg_max_seconds or DEFAULT_LEG_MAX_SECONDS,
		leg_budget_usd = opts.leg_budget_usd or plan.leg_budget_usd,
		max_requests_opt = max_requests_opt, max_output_opt = max_output_opt,
		max_seconds_opt = max_seconds_opt, budget_usd_opt = budget_usd_opt,
		max_legs = if type(opts.max_legs) == "number" then opts.max_legs elseif not has_total_cap then 5 * workers else nil,
		verified_seeds = verified_seeds, run_started = os.clock(),
		next_leg_number = next_leg_number, legs_launched = 0, slots = slots,
		children = {}, active_spawns = 0, eval_queue = {}, active_evals = 0,
	}
end

local function can_spawn_eval(ctx: RunContext): boolean
	if ctx.active_spawns >= MAX_ACTIVE_SPAWNS then
		return false
	end
	return ctx.max_concurrent_evals == nil or ctx.active_evals < ctx.max_concurrent_evals
end

local function dispatch_queued_evals(ctx: RunContext)
	while #ctx.eval_queue > 0 and can_spawn_eval(ctx) do
		local item = table.remove(ctx.eval_queue, 1) :: PendingEval
		local stage_copy = item.stage_dir
		local plan = ctx.plan
		local base_dir = ctx.base_dir
		local eval_opts = ctx.run_eval_opts
		local eval_child = host.spawn(function()
			return json.encode(climb.evaluate_clean(
				base_dir, stage_copy, plan.keep, plan.eval_command, host.copies, plan.eval_timeout_secs,
				plan.min_score, plan.max_score, eval_opts))
		end)
		ctx.active_spawns += 1
		ctx.active_evals += 1
		item.leg.eval_children[eval_child] = true
		ctx.children[eval_child] = { kind = "eval", leg = item.leg, req_id = item.req_id, stage_dir = stage_copy }
	end
end

local function live_caps(ctx: RunContext): (number?, number?, number?, number?)
	local dp = load_plan(ctx.state_dir)
	return dp.max_requests or ctx.max_requests_opt,
		dp.max_output_tokens or ctx.max_output_opt,
		dp.max_seconds or ctx.max_seconds_opt,
		dp.budget_usd or ctx.budget_usd_opt
end

local function pool_live_usage(ctx: RunContext): UsageCounts
	local total = copy_usage(ctx.state.total_usage)
	for _, slot in ctx.slots do
		if slot.phase == "running" then
			add_usage(total, leg_usage(slot.leg, ctx.rates), ctx.rates)
		end
	end
	return total
end

local function slot_budget_exceeded(ctx: RunContext, slot_idx: number): boolean
	local cap_req, cap_out, cap_sec, cap_usd = live_caps(ctx)
	local elapsed = os.clock() - ctx.run_started
	if ctx.swarm_mode ~= "isolated" then
		return usage_over_cap(pool_live_usage(ctx), elapsed, cap_req, cap_out, cap_sec, cap_usd, ctx.rates)
	end
	local u = copy_usage(ctx.state.islands[slot_idx].usage)
	local slot = ctx.slots[slot_idx]
	if slot.phase == "running" then
		add_usage(u, leg_usage(slot.leg, ctx.rates), ctx.rates)
	end
	return usage_over_cap(
		u,
		elapsed,
		if cap_req ~= nil then math.max(1, math.floor(cap_req / ctx.workers)) else nil,
		if cap_out ~= nil then math.max(1, math.floor(cap_out / ctx.workers)) else nil,
		cap_sec,
		if cap_usd ~= nil then cap_usd / ctx.workers else nil,
		ctx.rates
	)
end

local function slot_budget_decision(ctx: RunContext, slot_idx: number): BudgetDecision
	local cap_req, cap_out, cap_sec, cap_usd = live_caps(ctx)
	local elapsed = os.clock() - ctx.run_started
	if cap_sec ~= nil and elapsed >= cap_sec then
		return "exhausted"
	end
	if ctx.swarm_mode == "isolated" then
		return if slot_budget_exceeded(ctx, slot_idx) then "exhausted" else "grant"
	end
	local sib_req: { number } = {}
	local sib_out: { number } = {}
	local sib_usd: { number } = {}
	for i, slot in ctx.slots do
		if i ~= slot_idx then
			if slot.phase == "running" then
				local u = leg_usage(slot.leg, ctx.rates)
				table.insert(sib_req, u.requests)
				table.insert(sib_out, u.output)
				table.insert(sib_usd, u.usd)
			elseif slot.phase == "hinting" then
				table.insert(sib_req, 0)
				table.insert(sib_out, 0)
				table.insert(sib_usd, 0)
			end
		end
	end
	local decision: BudgetDecision = "grant"
	local function combine(next_dec: BudgetDecision)
		if next_dec == "exhausted" then
			decision = "exhausted"
		elseif next_dec == "wait" and decision ~= "exhausted" then
			decision = "wait"
		end
	end
	local done_count = #ctx.state.completed_legs
	if cap_req ~= nil then
		combine(climb.greedy_budget_decision(
			cap_req, ctx.leg_max_requests, ctx.state.total_usage.requests, done_count, sib_req, ctx.workers, REQ_MIN_FLOOR, REQ_MIN_CAP))
	end
	if cap_out ~= nil then
		combine(climb.greedy_budget_decision(
			cap_out, ctx.leg_max_output, ctx.state.total_usage.output, done_count, sib_out, ctx.workers, OUT_MIN_FLOOR, OUT_MIN_CAP))
	end
	if cap_usd ~= nil and ctx.rates ~= nil then
		combine(climb.greedy_budget_decision(
			cap_usd, ctx.leg_budget_usd, ctx.state.total_usage.usd, done_count, sib_usd, ctx.workers, USD_MIN_FLOOR, USD_MIN_CAP))
	end
	return decision
end

local function leg_budget_exceeded(ctx: RunContext, leg: ActiveLeg): boolean
	return usage_over_cap(
		leg_usage(leg, ctx.rates),
		os.clock() - leg.started_at,
		ctx.leg_max_requests,
		ctx.leg_max_output,
		ctx.leg_max_seconds,
		ctx.leg_budget_usd,
		ctx.rates
	) or slot_budget_exceeded(ctx, leg.slot_idx)
end

local function log_leg_start(
	ctx: RunContext,
	assignment: Assignment,
	island_id: number,
	hint_tier: HintTier?,
	target_hint: number?
)
	local unit = unit_pad(ctx.plan.unit)
	local hint_label = if target_hint ~= nil
		then (if hint_tier then ("target[%s] "):format(hint_tier) else "target ")
			.. climb.comparator_phrase(ctx.plan.direction) .. " " .. climb.format_score(target_hint) .. unit
		else "unhinted"
	local ref_note = if ctx.referee_enabled
		then (if assignment.consecutive_stalls > 0
			then (" · ref_bar=%d (+%d stall headroom)"):format(ctx.plateau_threshold, assignment.consecutive_stalls)
			else (" · ref_bar=%d"):format(ctx.plateau_threshold))
		else ""
	host.log(("climb: leg %02d (island %02d) start · seed = %s%s · %s%s")
		:format(assignment.leg_number, island_id, climb.format_score(assignment.starting_score), unit, hint_label, ref_note))
end

local function launch_worker_for_assignment(
	ctx: RunContext,
	slot_idx: number,
	assignment: Assignment,
	hint_tier: HintTier?,
	target_hint: number?,
	hint_usage: UsageCounts,
	failures: number
)
	local leg_number = assignment.leg_number
	local island_id = ctx.state.islands[slot_idx].island
	local leg_dir = ("%s/climb-leg-%04d"):format(host.copies, leg_number)
	local work_dir = leg_dir .. "/work"
	local host_leg = leg_host_dir(ctx.state_dir, leg_number)
	remove_tree(leg_dir)
	remove_tree(host_leg)
	mkdir_p(host_leg)
	copy_clean_tree(ctx.base_dir, work_dir, nil)
	climb.overlay_keep_files(assignment.seed_dir, work_dir, ctx.plan.keep, "seed", ctx.on_overlay)
	local seed_hash = climb.hash_keep_files(work_dir, ctx.plan.keep)
	log_leg_start(ctx, assignment, island_id, hint_tier, target_hint)

	local leg_ctx_window = ctx.context_window_override or climb.default_context_window(assignment.model)
	local child_id = host.spawn({ cwd = work_dir }, run_worker_process,
		ctx.M, leg_number, ctx.plan, assignment.starting_score, target_hint, assignment.model,
		ctx.worker_effort, ctx.leg_max_seconds, leg_ctx_window, ctx.eval_wait_secs, ctx.rates)
	ctx.active_spawns += 1
	local now = os.clock()
	local leg: ActiveLeg = {
		leg_number = leg_number,
		slot_idx = slot_idx,
		island_id = island_id,
		model = assignment.model,
		hint_tier = hint_tier,
		target_hint = target_hint,
		starting_score = assignment.starting_score,
		seed_hash = seed_hash,
		consecutive_stalls = assignment.consecutive_stalls,
		plateau_threshold = ctx.plateau_threshold,
		context_window = leg_ctx_window,
		leg_dir = leg_dir,
		work_dir = work_dir,
		host_leg_dir = host_leg,
		ipc = { phase = "connecting" },
		worker_child = child_id,
		started_at = now,
		turns = 0,
		hint_usage = hint_usage,
		worker_usage = zero_usage(),
		referee_usage = zero_usage(),
		steps = {},
		live_ctx = 0,
		peak_ctx = 0,
		last_check_ctx = 0,
		last_check_steps = 0,
		last_check_time = now,
		eval_events = {},
		referee_checks = {},
		leg_best_score = nil,
		referee = { phase = "idle" },
		eval_children = {},
		claimed_reqs = {},
		last_finish_steps = nil,
		lifecycle = { phase = "running" },
	}
	ctx.slots[slot_idx] = { phase = "running", leg = leg, failures = failures }
	ctx.children[child_id] = { kind = "worker", slot_idx = slot_idx, leg = leg }
end

local function build_assignment(ctx: RunContext, slot_idx: number): Assignment
	local leg_number = ctx.next_leg_number
	ctx.next_leg_number += 1
	ctx.legs_launched += 1
	local model = ctx.models[((leg_number - 1) % #ctx.models) + 1]
	local isl = ctx.state.islands[slot_idx]
	if ctx.swarm_mode == "greedy" then
		local target_leg_idx = if isl.legs_completed == 0 and #ctx.state.completed_legs == 0
			and ctx.state.incumbent_leg == nil and #ctx.verified_seeds == 0 then 0 else math.max(1, #ctx.state.completed_legs)
		local hist = {}
		for _, rec in ctx.state.completed_legs do
			table.insert(hist, rec.incumbent_after)
		end
		table.insert(hist, ctx.state.incumbent_score)
		return {
			leg_number = leg_number,
			model = model,
			target_leg_idx = target_leg_idx,
			slot_wave = isl.legs_completed + 1,
			starting_score = ctx.state.incumbent_score,
			seed_dir = ctx.best_dir,
			score_history = dedup_scores(hist),
			consecutive_stalls = math.floor(ctx.state.pool_consecutive_stalls / math.max(1, ctx.workers)),
		}
	end
	return {
		leg_number = leg_number,
		model = model,
		target_leg_idx = isl.legs_completed,
		slot_wave = isl.legs_completed + 1,
		starting_score = isl.best_score,
		seed_dir = island_best_dir(ctx.state_dir, isl.island),
		score_history = dedup_scores(isl.score_history),
		consecutive_stalls = isl.consecutive_stalls,
	}
end

local function try_start_slot(ctx: RunContext, slot_idx: number)
	local slot = ctx.slots[slot_idx]
	local failures = 0
	if slot.phase == "backoff" then
		if os.clock() < slot.retry_after then
			return
		end
		failures = slot.failures
	elseif slot.phase ~= "idle" then
		return
	end
	if ctx.max_legs ~= nil and ctx.legs_launched >= ctx.max_legs then
		ctx.slots[slot_idx] = { phase = "done" :: "done" }
		return
	end
	local budget_dec = slot_budget_decision(ctx, slot_idx)
	if budget_dec == "exhausted" then
		ctx.slots[slot_idx] = { phase = "done" :: "done" }
		return
	elseif budget_dec == "wait" then
		return
	end
	if ctx.active_spawns >= MAX_ACTIVE_SPAWNS then
		return
	end
	local assignment = build_assignment(ctx, slot_idx)
	local choice = climb.select_target(ctx.plan, assignment.target_leg_idx, assignment.starting_score)
	if choice.kind == "unhinted" then
		launch_worker_for_assignment(ctx, slot_idx, assignment, nil, nil, zero_usage(), failures)
	elseif choice.kind == "milestone" then
		launch_worker_for_assignment(ctx, slot_idx, assignment, nil, choice.value, zero_usage(), failures)
	else
		local tier = climb.select_hint_tier(
			slot_idx, assignment.slot_wave, assignment.consecutive_stalls, ctx.swarm_mode == "greedy" and ctx.workers > 1)
		local prompt = climb.build_stretch_hint_prompt(ctx.plan, assignment.score_history, assignment.starting_score, tier)
		local child_id = host.spawn(
			run_stateless_call, ctx.M, prompt, ctx.referee_model_override or assignment.model, ctx.referee_effort, ctx.rates)
		ctx.active_spawns += 1
		ctx.slots[slot_idx] = { phase = "hinting", failures = failures }
		ctx.children[child_id] = { kind = "hint", slot_idx = slot_idx, assignment = assignment, tier = tier }
	end
end

local function spawn_referee(ctx: RunContext, leg: ActiveLeg, for_finish: boolean): boolean
	if leg.referee.phase ~= "idle" or ctx.active_spawns >= MAX_ACTIVE_SPAWNS then
		return false
	end
	local prompt = climb.build_referee_prompt(ctx.plan, leg.starting_score, leg.eval_events, leg.steps, os.clock() - leg.started_at)
	local child_id = host.spawn(
		run_stateless_call, ctx.M, prompt, ctx.referee_model_override or leg.model, ctx.referee_effort, ctx.rates)
	ctx.active_spawns += 1
	leg.referee = { phase = "checking", child_id = child_id, for_finish = for_finish }
	leg.last_check_time = os.clock()
	if leg.live_ctx > 0 then
		leg.last_check_ctx = leg.live_ctx
	end
	leg.last_check_steps = #leg.steps
	ctx.children[child_id] = {
		kind = "referee",
		leg = leg,
		live_ctx = leg.live_ctx,
		tool_calls = #leg.steps,
	}
	return true
end

local function poll_eval_requests(ctx: RunContext, leg: ActiveLeg, ipc: string, entries: { string }): (boolean, boolean, boolean)
	local has_finish = false
	local claimed_any = false
	local has_tmp = false
	for _, name in entries do
		if name:find("%.tmp%.") then
			has_tmp = true
			continue
		end
		if name == "finish-req.json" then
			has_finish = true
			continue
		end
		local req_id: string? = name:match("^req%-(.+)%.json$")
		if not req_id or leg.claimed_reqs[req_id] then
			continue
		end
		local raw_req, read_err = host.read(ipc .. "/" .. name)
		if not raw_req and is_not_found(read_err) then
			continue
		end
		leg.claimed_reqs[req_id] = true
		claimed_any = true
		local req = if raw_req then decode_table(raw_req) else nil
		if not req then
			write_json_atomic(ipc .. "/resp-" .. req_id .. ".json", {
				ok = false,
				error = if raw_req then "the evaluation request is not JSON" else tostring(read_err),
			})
			continue
		end
		local ok_stage, cand_dir = pcall(function(): string
			return if req.staged_rel ~= nil then resolve_safe_stage(ipc, req.staged_rel :: any) else leg.work_dir
		end)
		if not ok_stage then
			write_json_atomic(ipc .. "/resp-" .. req_id .. ".json", { ok = false, error = tostring(cand_dir) })
			continue
		end
		local stage_copy = leg.host_leg_dir .. "/eval-stage-" .. req_id
		if host.stat(stage_copy) ~= nil then
			remove_tree(stage_copy)
		end
		mkdir_p(stage_copy)
		local ok_cp, cp_err = pcall(climb.overlay_keep_files, cand_dir :: string, stage_copy, ctx.plan.keep, "stage", ctx.on_overlay)
		if not ok_cp then
			remove_tree(stage_copy)
			write_json_atomic(ipc .. "/resp-" .. req_id .. ".json", { ok = false, error = tostring(cp_err) })
			continue
		end
		table.insert(ctx.eval_queue, { leg = leg, req_id = req_id, stage_dir = stage_copy })
		dispatch_queued_evals(ctx)
	end
	return has_finish, claimed_any, has_tmp
end

local function poll_finish_request(ctx: RunContext, leg: ActiveLeg, ipc: string, has_finish: boolean)
	local finish_req = ipc .. "/finish-req.json"
	if not has_finish or (leg.referee.phase == "checking" and leg.referee.for_finish) then
		return
	end
	local empty_turn = leg.last_finish_steps ~= nil and #leg.steps == leg.last_finish_steps
	if leg.lifecycle.phase ~= "running" or leg_budget_exceeded(ctx, leg) or not ctx.referee_enabled or empty_turn then
		rm_f(finish_req)
		leg.last_finish_steps = #leg.steps
		reply_finish(ipc, true)
		return
	end
	local min_ctx = climb.min_context_tokens_before_referee(leg.context_window, leg.consecutive_stalls)
	if #leg.steps < ctx.min_calls_referee or leg.peak_ctx < min_ctx or #leg.steps <= leg.last_check_steps then
		rm_f(finish_req)
		leg.last_finish_steps = #leg.steps
		reply_finish(ipc, false)
		return
	end
	if leg.referee.phase == "checking" then
		rm_f(finish_req)
		leg.last_finish_steps = #leg.steps
		leg.referee = { phase = "checking", child_id = leg.referee.child_id, for_finish = true }
	elseif spawn_referee(ctx, leg, true) then
		rm_f(finish_req)
		leg.last_finish_steps = #leg.steps
	end
end

local function poll_leg_telemetry(
	leg: ActiveLeg,
	ipc_state: { phase: "connected", dir: string, last_rev: string?, last_tel_rev: string?, last_poll: number, has_tmp: boolean }
): boolean
	local tel_path = ipc_state.dir .. "/telemetry.json"
	local tel_stat = host.stat(tel_path)
	local tel_rev = if tel_stat then tel_stat.revision else nil
	if not tel_rev or tel_rev == ipc_state.last_tel_rev then
		return false
	end
	ipc_state.last_tel_rev = tel_rev
	local tel_raw, tel_err = host.read(tel_path)
	local tel = if tel_raw then decode_table(tel_raw) else nil
	if not tel then
		if not is_not_found(tel_err) then
			host.log(("climb: warning: leg %02d telemetry is unreadable, so its usage is out of date: %s"):format(
				leg.leg_number, tel_err or "not JSON"))
		end
		return false
	end
	if type(tel.live_context_tokens) == "number" then
		leg.live_ctx = tel.live_context_tokens
		leg.peak_ctx = math.max(leg.peak_ctx, leg.live_ctx)
	end
	if type(tel.usage) == "table" then
		leg.worker_usage = tel.usage
	end
	if type(tel.steps) == "table" then
		leg.steps = tel.steps
	end
	if type(tel.turns) == "number" then
		leg.turns = tel.turns
	end
	return true
end

local function maybe_trigger_referee(ctx: RunContext, leg: ActiveLeg)
	if not ctx.referee_enabled or leg.lifecycle.phase ~= "running" or leg.referee.phase ~= "idle" then
		return
	end
	if #leg.steps < ctx.min_calls_referee then
		return
	end
	local interval = math.max(1, math.floor(leg.context_window / CONTEXT_CHECK_DIVISOR))
	if leg.live_ctx > 0 and leg.live_ctx + math.floor(interval / 2) < leg.last_check_ctx then
		leg.last_check_ctx = leg.live_ctx
	end
	local min_ctx = climb.min_context_tokens_before_referee(leg.context_window, leg.consecutive_stalls)
	if leg.peak_ctx < min_ctx then
		return
	end
	local wall_due = ctx.referee_wall_secs > 0 and (os.clock() - leg.last_check_time) >= ctx.referee_wall_secs
	local token_due = leg.live_ctx > 0 and #leg.steps > leg.last_check_steps
		and (leg.live_ctx - leg.last_check_ctx) >= interval
	if token_due or wall_due then
		spawn_referee(ctx, leg, false)
	end
end

local function maybe_poll_leg_ipc(ctx: RunContext, leg: ActiveLeg): boolean
	local activity = false
	if leg.ipc.phase == "connecting" then
		local ptr = leg.work_dir .. "/.climb-ipc-ptr"
		local raw, ptr_err = host.read(ptr)
		if not raw and not is_not_found(ptr_err) then
			error(("climb: leg %02d: %s"):format(leg.leg_number, tostring(ptr_err)), 0)
		end
		if not raw or trim(raw) == "" then
			if leg.lifecycle.phase == "running" and leg_budget_exceeded(ctx, leg) then
				local reason: StopReason = if (os.clock() - leg.started_at) >= ctx.leg_max_seconds then "timed_out" else "budget_reached"
				leg.lifecycle = { phase = "stopping", reason = reason }
				host.stop(leg.worker_child)
				return true
			end
			return false
		end
		leg.ipc = { phase = "connected", dir = trim(raw), last_rev = nil, last_tel_rev = nil, last_poll = 0, has_tmp = false }
		rm_f(ptr)
		activity = true
	end
	local ipc_state = leg.ipc
	if ipc_state.phase ~= "connected" then
		return activity
	end
	local ipc = ipc_state.dir
	local now = os.clock()
	local dir_stat = host.stat(ipc)
	local dir_rev = if dir_stat then dir_stat.revision else nil
	local ipc_changed = dir_rev == nil
		or dir_rev ~= ipc_state.last_rev
		or ipc_state.has_tmp
		or (now - ipc_state.last_poll) >= IPC_FALLBACK_POLL_SECS

	if ipc_changed then
		ipc_state.last_rev = dir_rev
		ipc_state.last_poll = now
		if poll_leg_telemetry(leg, ipc_state) then
			activity = true
		end
	end
	if leg.lifecycle.phase == "running" and leg_budget_exceeded(ctx, leg) then
		local reason: StopReason = if (now - leg.started_at) >= ctx.leg_max_seconds then "timed_out" else "budget_reached"
		leg.lifecycle = { phase = "stopping", reason = reason }
		host.stop(leg.worker_child)
		return true
	end
	if ipc_changed then
		local entries, list_err = host.list(ipc)
		if not entries and not is_not_found(list_err) then
			error(("climb: leg %02d: %s"):format(leg.leg_number, tostring(list_err)), 0)
		end
		local has_finish, claimed_any, has_tmp = poll_eval_requests(ctx, leg, ipc, entries or {})
		ipc_state.has_tmp = has_tmp
		poll_finish_request(ctx, leg, ipc, has_finish)
		if has_finish or claimed_any then
			activity = true
		end
	end
	maybe_trigger_referee(ctx, leg)
	return activity
end

local function handle_hint_done(ctx: RunContext, entry: HintChild, ok: boolean, text: string)
	local slot = ctx.slots[entry.slot_idx]
	local failures = if slot.phase == "hinting" then slot.failures else 0
	local fallback = climb.clamp_target(
		climb.fallback_stretch_target(ctx.plan.direction, entry.assignment.starting_score, entry.tier),
		ctx.plan.min_score, ctx.plan.max_score)
	local target: number? = if climb.is_better(ctx.plan.direction, fallback, entry.assignment.starting_score) then fallback else nil
	local hint_usage = zero_usage()
	local reply = decode_stateless_reply(ok, text)
	local problem: string? = nil
	if reply.kind == "ok" then
		hint_usage = reply.usage or hint_usage
		local raw = climb.extract_json_object(reply.text)
		if type(raw) == "table" and is_finite(raw.target) then
			local clamped = climb.clamp_target(raw.target, ctx.plan.min_score, ctx.plan.max_score)
			if climb.is_better(ctx.plan.direction, clamped, entry.assignment.starting_score) then
				target = clamped
			end
		else
			problem = "its reply has no numeric target"
		end
	else
		problem = reply.error
	end
	if problem then
		host.log(("climb: warning: slot %02d uses the fallback target, since the target call failed: %s"):format(
			entry.slot_idx, sanitize_snippet(problem, 220)))
	end
	if slot_budget_exceeded(ctx, entry.slot_idx) then
		add_usage(ctx.state.total_usage, hint_usage, ctx.rates)
		write_json_atomic(ctx.state_dir .. "/state.json", ctx.state)
		ctx.slots[entry.slot_idx] = { phase = "done" :: "done" }
	else
		launch_worker_for_assignment(ctx, entry.slot_idx, entry.assignment, entry.tier, target, hint_usage, failures)
	end
end

local function handle_eval_done(ctx: RunContext, child_id: number, entry: EvalChild, ok: boolean, text: string, allow_dispatch: boolean)
	local leg = entry.leg
	leg.eval_children[child_id] = nil
	ctx.active_evals = math.max(0, ctx.active_evals - 1)
	local parsed = if ok then decode_table(text) else nil
	local outcome: EvalOutcome = if parsed
		then (parsed :: any)
		else {
			ok = false,
			duration_ms = 0,
			output_tail = "",
			error = if ok then "invalid eval child payload" else text,
		}

	local improved_leg = false
	if outcome.ok and outcome.score ~= nil then
		local score = outcome.score
		if leg.leg_best_score == nil or climb.is_better(ctx.plan.direction, score, leg.leg_best_score) then
			local cp_dir = leg.host_leg_dir .. "/best_candidate"
			mkdir_p(cp_dir)
			climb.overlay_keep_files(entry.stage_dir, cp_dir, ctx.plan.keep, "checkpoint", ctx.on_overlay)
			leg.leg_best_score = score
			write_json_atomic(leg.host_leg_dir .. "/best_score.json", { score = score })
			improved_leg = true
		end
		local ev: EvalEvent = {
			score = score,
			improved = improved_leg,
			elapsed_secs = os.clock() - leg.started_at,
		}
		table.insert(leg.eval_events, ev)
		append_jsonl(leg.host_leg_dir .. "/eval_events.jsonl", ev)
		append_jsonl(ctx.state_dir .. "/eval_events.jsonl", {
			unix_ms = now_ms(),
			leg = leg.leg_number,
			island = leg.island_id,
			score = score,
			improved_leg = improved_leg,
			eval_duration_ms = outcome.duration_ms,
			leg_elapsed_secs = ev.elapsed_secs,
			pool_live_usage = pool_live_usage(ctx),
		})
		if ctx.swarm_mode == "greedy" and climb.is_better(ctx.plan.direction, score, ctx.state.incumbent_score) then
			promote_incumbent(ctx.state_dir, entry.stage_dir, ctx.plan.keep, ctx.apply, ctx.on_overlay)
			ctx.state.incumbent_score = score
			ctx.state.incumbent_leg = leg.leg_number
			ctx.state.pool_consecutive_stalls = 0
			ctx.state.islands[leg.slot_idx].best_score = score
			ctx.state.islands[leg.slot_idx].best_hash = climb.hash_keep_files(entry.stage_dir, ctx.plan.keep)
			write_json_atomic(ctx.state_dir .. "/state.json", ctx.state)
			host.log(("climb: live promotion from leg %02d (island %02d) -> NEW GLOBAL BEST %s%s")
				:format(leg.leg_number, leg.island_id, climb.format_score(score), unit_pad(ctx.plan.unit)))
		end
	end

	if leg.ipc.phase == "connected" and host.stat(leg.ipc.dir) then
		write_json_atomic(leg.ipc.dir .. "/resp-" .. entry.req_id .. ".json", {
			ok = outcome.ok,
			score = outcome.score,
			improved = improved_leg,
			duration_ms = outcome.duration_ms,
			output = outcome.output_tail,
			error = outcome.error,
		})
	end
	remove_tree(entry.stage_dir)
	if allow_dispatch then
		dispatch_queued_evals(ctx)
	end
end

local function handle_referee_done(ctx: RunContext, entry: RefereeChild, ok: boolean, text: string)
	local leg = entry.leg
	local is_finish = leg.referee.phase == "checking" and leg.referee.for_finish
	leg.referee = { phase = "idle" }
	local rec: RefereeRecord = {
		live_context_tokens = entry.live_ctx,
		tool_calls = entry.tool_calls,
		plateau_score = 50,
		threshold = leg.plateau_threshold,
		decision = "CONTINUE",
		reason = "referee unavailable; defaulting to CONTINUE",
		usage = zero_usage(),
	}
	local should_reset = false
	local reply = decode_stateless_reply(ok, text)
	if reply.kind == "ok" then
		if reply.usage then
			rec.usage = reply.usage
			add_usage(leg.referee_usage, reply.usage, ctx.rates)
		end
		local raw = climb.extract_json_object(reply.text)
		if type(raw) == "table" then
			local ps = if is_finite(raw.plateau_score) then math.floor(math.clamp(raw.plateau_score, 0, 100) + 0.5) else 50
			local is_reset = type(raw.decision) == "string" and trim(raw.decision):upper() == "RESET"
			rec.plateau_score = ps
			rec.decision = if is_reset then "RESET" else "CONTINUE"
			rec.reason = sanitize_snippet(tostring(raw.reason or ""), 220)
			should_reset = is_reset and ps >= leg.plateau_threshold
		else
			rec.reason = "referee response had no JSON payload; defaulting to CONTINUE"
		end
	else
		rec.reason = sanitize_snippet("referee error: " .. reply.error, 220)
	end

	table.insert(leg.referee_checks, rec)
	append_jsonl(leg.host_leg_dir .. "/referee_events.jsonl", rec)
	host.log(("climb: leg %02d (island %02d) referee @%dK tok (%d steps) -> %s (%d/%d%s) · %s")
		:format(leg.leg_number, leg.island_id, math.floor(rec.live_context_tokens / 1000),
			rec.tool_calls, rec.decision, rec.plateau_score, rec.threshold,
			if should_reset then " [RESET]" else "", rec.reason))

	if is_finish then
		if leg.ipc.phase == "connected" and host.stat(leg.ipc.dir) then
			local stop = should_reset or leg_budget_exceeded(ctx, leg)
			if stop then
				local reason: StopReason = if should_reset then "plateau_reset" else "budget_reached"
				leg.lifecycle = { phase = "stopping", reason = reason }
			end
			reply_finish(leg.ipc.dir, stop)
		end
	elseif should_reset and leg.lifecycle.phase == "running" then
		leg.lifecycle = { phase = "stopping" :: "stopping", reason = "plateau_reset" :: StopReason }
		host.stop(leg.worker_child)
	end
end

local function stop_leg_children(ctx: RunContext, leg: ActiveLeg)
	if leg.referee.phase == "checking" then
		local rid = leg.referee.child_id
		leg.referee = { phase = "idle" }
		host.stop(rid)
		local _, r_ok, r_txt = host.wait(5, { [rid] = true })
		if ctx.children[rid] then
			ctx.children[rid] = nil
			ctx.active_spawns -= 1
			local reply = decode_stateless_reply(r_ok, r_txt)
			if reply.kind == "ok" and reply.usage then
				add_usage(leg.referee_usage, reply.usage, ctx.rates)
			end
		end
	end

	local remaining_queue: { PendingEval } = {}
	for _, item in ctx.eval_queue do
		if item.leg == leg then
			remove_tree(item.stage_dir)
		else
			table.insert(remaining_queue, item)
		end
	end
	ctx.eval_queue = remaining_queue

	while next(leg.eval_children) ~= nil do
		local eid, eok, etxt = host.wait(ctx.plan.eval_timeout_secs + 10, leg.eval_children)
		if not eid then
			host.log(("climb: warning: leg %02d ends while an evaluation still runs past its time limit"):format(leg.leg_number))
			break
		end
		local eentry = ctx.children[eid]
		ctx.children[eid] = nil
		ctx.active_spawns -= 1
		if eentry and eentry.kind == "eval" then
			handle_eval_done(ctx, eid, eentry, eok, etxt, false)
		end
	end
end

local function parse_worker_exit(leg: ActiveLeg, worker_ok: boolean, worker_text: string): string?
	if worker_ok then
		local payload = decode_table(worker_text)
		if not payload then
			return "the worker's result is not JSON"
		end
		if type(payload.usage) == "table" then
			leg.worker_usage = payload.usage
		end
		if type(payload.turns) == "number" then
			leg.turns = payload.turns
		end
		if payload.ok == false then
			if payload.error == "timeout" then
				if leg.lifecycle.phase == "running" then
					leg.lifecycle = { phase = "stopping" :: "stopping", reason = "timed_out" :: StopReason }
				end
				return nil
			end
			return tostring(payload.error)
		end
		return nil
	end
	if leg.lifecycle.phase == "running" then
		return worker_text
	end
	return nil
end

local function wait_eval_slot(ctx: RunContext)
	local cap = ctx.max_concurrent_evals
	if cap == nil then
		return
	end
	while ctx.active_evals >= cap do
		local eval_set: { [number]: boolean } = {}
		for cid, centry in ctx.children do
			if centry.kind == "eval" then
				eval_set[cid] = true
			end
		end
		if next(eval_set) == nil then
			break
		end
		local eid, eok, etxt = host.wait(ctx.plan.eval_timeout_secs + 10, eval_set)
		if not eid then
			host.log("climb: warning: an evaluation still runs past its time limit, so max_concurrent_evals is exceeded")
			break
		end
		local eentry = ctx.children[eid]
		ctx.children[eid] = nil
		ctx.active_spawns -= 1
		if eentry and eentry.kind == "eval" then
			handle_eval_done(ctx, eid, eentry, eok, etxt, false)
		end
	end
end

local function log_failed_eval(leg: ActiveLeg, what: string, outcome: EvalOutcome)
	host.log(("climb: warning: leg %02d final evaluation of its %s failed: %s"):format(
		leg.leg_number, what, sanitize_snippet(tostring(outcome.error), 220)))
end

local function evaluate_leg_candidates(ctx: RunContext, leg: ActiveLeg, cp_dir: string): (number?, string?, string?)
	local best_score: number? = nil
	local best_source: string? = nil
	local best_hash: string? = nil
	local has_cp = host.stat(cp_dir) ~= nil
	local ok_wh, work_hash = pcall(climb.hash_keep_files, leg.work_dir, ctx.plan.keep)
	if not ok_wh then
		host.log(("climb: warning: leg %02d work_dir keep files unreadable (%s); skipping final work_dir eval"):format(
			leg.leg_number, tostring(work_hash)))
	end
	local need_work_eval = ok_wh and work_hash ~= leg.seed_hash
	if has_cp or need_work_eval then
		wait_eval_slot(ctx)
	end
	if has_cp then
		local ev = climb.evaluate_clean(
			ctx.base_dir, cp_dir, ctx.plan.keep, ctx.plan.eval_command, host.copies, ctx.plan.eval_timeout_secs,
			ctx.plan.min_score, ctx.plan.max_score, ctx.run_eval_opts)
		if ev.ok and ev.score ~= nil then
			best_score = ev.score
			best_source = cp_dir
			best_hash = climb.hash_keep_files(cp_dir, ctx.plan.keep)
		else
			log_failed_eval(leg, "best candidate", ev)
		end
	end
	if need_work_eval and work_hash ~= best_hash then
		local ev = climb.evaluate_clean(
			ctx.base_dir, leg.work_dir, ctx.plan.keep, ctx.plan.eval_command, host.copies, ctx.plan.eval_timeout_secs,
			ctx.plan.min_score, ctx.plan.max_score, ctx.run_eval_opts)
		if not ev.ok or ev.score == nil then
			log_failed_eval(leg, "work directory", ev)
		elseif best_score == nil or climb.is_better(ctx.plan.direction, ev.score, best_score) then
			best_score = ev.score
			best_source = leg.work_dir
			best_hash = work_hash
		end
	end
	dispatch_queued_evals(ctx)
	return best_score, best_source, best_hash
end

local function apply_leg_promotions(
	ctx: RunContext,
	isl: IslandState,
	leg: ActiveLeg,
	best_score: number?,
	best_source: string?,
	best_hash: string?
): (boolean, boolean)
	if best_score == nil or best_source == nil or best_hash == nil then
		return false, false
	end
	local improved_island = false
	local improved_incumbent = false
	local beat_seed = climb.is_better(ctx.plan.direction, best_score, leg.starting_score)
	local already_isl = scores_equal(best_score, isl.best_score) and best_hash == isl.best_hash and beat_seed
	if ((ctx.swarm_mode == "isolated" or beat_seed) and climb.is_better(ctx.plan.direction, best_score, isl.best_score)) or already_isl then
		climb.overlay_keep_files(best_source, island_best_dir(ctx.state_dir, isl.island), ctx.plan.keep, "checkpoint", ctx.on_overlay)
		isl.best_score = best_score
		isl.best_hash = best_hash
		improved_island = true
	end
	if climb.is_better(ctx.plan.direction, best_score, ctx.state.incumbent_score) then
		promote_incumbent(ctx.state_dir, best_source, ctx.plan.keep, ctx.apply, ctx.on_overlay)
		ctx.state.incumbent_score = best_score
		ctx.state.incumbent_leg = leg.leg_number
		improved_incumbent = true
	elseif ctx.state.incumbent_leg == leg.leg_number and scores_equal(best_score, ctx.state.incumbent_score) then
		improved_incumbent = true
	end
	return improved_island, improved_incumbent
end

local function record_leg_outcome(
	ctx: RunContext,
	slot_idx: number,
	leg: ActiveLeg,
	total_leg_usage: UsageCounts,
	best_score: number?,
	best_source: string?,
	best_hash: string?,
	worker_error: string?
)
	add_usage(ctx.state.total_usage, total_leg_usage, ctx.rates)
	local isl = ctx.state.islands[slot_idx]
	add_usage(isl.usage, total_leg_usage, ctx.rates)
	isl.legs_completed += 1

	local improved_island, improved_incumbent = apply_leg_promotions(ctx, isl, leg, best_score, best_source, best_hash)
	table.insert(isl.score_history, isl.best_score)
	isl.consecutive_stalls = if improved_island then 0 else isl.consecutive_stalls + 1
	ctx.state.pool_consecutive_stalls = if improved_incumbent then 0 else ctx.state.pool_consecutive_stalls + 1

	local stop_reason: StopReason = if leg.lifecycle.phase == "stopping"
		then leg.lifecycle.reason
		elseif worker_error then "failed"
		else "completed"
	local record: LegRecord = {
		leg = leg.leg_number,
		island = isl.island,
		swarm_mode = ctx.swarm_mode,
		model = leg.model,
		hint_tier = leg.hint_tier,
		target_hint = leg.target_hint,
		starting_score = leg.starting_score,
		plateau_threshold = leg.plateau_threshold,
		consecutive_stalls_at_start = leg.consecutive_stalls,
		leg_best_score = best_score,
		island_best_after = isl.best_score,
		incumbent_after = ctx.state.incumbent_score,
		improved_island = improved_island,
		improved_incumbent = improved_incumbent,
		turns = leg.turns,
		usage = total_leg_usage,
		stop_reason = stop_reason,
		referee_checks = leg.referee_checks,
	}
	table.insert(ctx.state.completed_legs, record)
	append_jsonl(ctx.state_dir .. "/history.jsonl", record)
	write_json_atomic(ctx.state_dir .. "/state.json", ctx.state)

	local unit = unit_pad(ctx.plan.unit)
	local best_str = if best_score ~= nil then climb.format_score(best_score) .. unit else "none"
	host.log(("climb: leg %02d (island %02d) done [%s] · leg_best = %s · incumbent = %s%s · %d req, %d out tok")
		:format(leg.leg_number, isl.island, stop_reason, best_str,
			climb.format_score(ctx.state.incumbent_score), unit, total_leg_usage.requests, total_leg_usage.output))
end

local function finalize_leg(ctx: RunContext, slot_idx: number, leg: ActiveLeg, worker_ok: boolean, worker_text: string)
	local prev_slot = ctx.slots[slot_idx]
	local failures = if prev_slot.phase == "running" then prev_slot.failures else 0
	ctx.slots[slot_idx] = { phase = "idle" :: "idle" }

	stop_leg_children(ctx, leg)
	local worker_error = parse_worker_exit(leg, worker_ok, worker_text)
	local cp_dir = leg.host_leg_dir .. "/best_candidate"
	local best_score, best_source, best_hash = evaluate_leg_candidates(ctx, leg, cp_dir)

	local total_leg_usage = leg_usage(leg, ctx.rates)
	if worker_error ~= nil and total_leg_usage.requests == 0 and best_score == nil then
		cleanup_leg_dirs(leg)
		remove_tree(leg.host_leg_dir)
		ctx.legs_launched = math.max(0, ctx.legs_launched - 1)
		local next_failures = failures + 1
		if next_failures > MAX_SLOT_RETRIES then
			error(("climb: slot %02d failed repeatedly: %s"):format(slot_idx, worker_error), 0)
		end
		local delay = math.min(10, 0.5 * (2 ^ (next_failures - 1)))
		ctx.slots[slot_idx] = { phase = "backoff", failures = next_failures, retry_after = os.clock() + delay }
		host.log(("climb: warning: slot %02d leg %02d failed before progress (%s); retrying in %.1fs [%d/%d]")
			:format(slot_idx, leg.leg_number, sanitize_snippet(worker_error, 160), delay, next_failures, MAX_SLOT_RETRIES))
		return
	end

	if worker_error ~= nil and leg.lifecycle.phase ~= "stopping" then
		host.log(("climb: warning: leg %02d worker failed: %s"):format(leg.leg_number, sanitize_snippet(worker_error, 220)))
	end
	record_leg_outcome(ctx, slot_idx, leg, total_leg_usage, best_score, best_source, best_hash, worker_error)
	cleanup_leg_dirs(leg)
	remove_tree(cp_dir)
end

local function cleanup_all(ctx: RunContext)
	local ids: { number } = {}
	for id in ctx.children do
		table.insert(ids, id)
	end
	table.sort(ids)
	for _, id in ids do
		host.stop(id)
	end
	while next(ctx.children) ~= nil do
		local id, left = host.wait(5, ctx.children)
		if not id then
			host.log(("climb: warning: %s child process(es) did not stop within 5 s"):format(tostring(left)))
			break
		end
		ctx.children[id] = nil
		ctx.active_spawns = math.max(0, ctx.active_spawns - 1)
	end
	for _, item in ctx.eval_queue do
		remove_tree(item.stage_dir)
	end
	ctx.eval_queue = {}
	ctx.active_evals = 0
	for i, slot in ctx.slots do
		if slot.phase == "running" then
			cleanup_leg_dirs(slot.leg)
			ctx.slots[i] = { phase = "done" :: "done" }
		end
	end
end

local function run_event_loop_wait_secs(ctx: RunContext, poll_secs: number): number
	local wait_secs = poll_secs
	local now = os.clock()
	local total_max = ctx.max_seconds_opt or ctx.plan.max_seconds
	if total_max ~= nil then
		wait_secs = math.min(wait_secs, math.max(POLL_MIN_SECS, (ctx.run_started + total_max) - now))
	end
	for _, slot in ctx.slots do
		if slot.phase == "backoff" then
			wait_secs = math.min(wait_secs, math.max(POLL_MIN_SECS, slot.retry_after - now))
		elseif slot.phase == "running" and slot.leg.lifecycle.phase == "running" then
			wait_secs = math.min(wait_secs, math.max(POLL_MIN_SECS, (slot.leg.started_at + ctx.leg_max_seconds) - now))
		end
	end
	return wait_secs
end

local function run_event_loop(ctx: RunContext)
	local poll_secs = POLL_MIN_SECS
	while true do
		local activity = false
		for i = 1, ctx.workers do
			local before = ctx.slots[i].phase
			try_start_slot(ctx, i)
			if ctx.slots[i].phase ~= before then
				activity = true
			end
		end
		local any_active = false
		for _, slot in ctx.slots do
			if slot.phase ~= "done" then
				any_active = true
			end
			if slot.phase == "running" then
				if maybe_poll_leg_ipc(ctx, slot.leg) then
					activity = true
				end
			end
		end
		if not any_active and next(ctx.children) == nil then
			break
		end
		local wait_secs = if activity then POLL_MIN_SECS else run_event_loop_wait_secs(ctx, poll_secs)
		if next(ctx.children) ~= nil then
			local id, child_ok, child_text = host.wait(wait_secs, ctx.children)
			if id then
				activity = true
				local entry = ctx.children[id]
				ctx.children[id] = nil
				ctx.active_spawns = math.max(0, ctx.active_spawns - 1)
				if entry then
					if entry.kind == "hint" then
						handle_hint_done(ctx, entry, child_ok, child_text)
					elseif entry.kind == "eval" then
						handle_eval_done(ctx, id, entry, child_ok, child_text, true)
					elseif entry.kind == "referee" then
						handle_referee_done(ctx, entry, child_ok, child_text)
					elseif entry.kind == "worker" then
						finalize_leg(ctx, entry.slot_idx, entry.leg, child_ok, child_text)
					end
					dispatch_queued_evals(ctx)
				end
			end
		else
			host.sleep(wait_secs)
		end
		poll_secs = if activity then POLL_MIN_SECS else math.min(POLL_MAX_SECS, poll_secs * POLL_BACKOFF_FACTOR)
	end
end

local function climb_run(M: any, opts_raw: { [string]: any }?, on_overlay: OverlayHook?)
	check_options("climb.run", opts_raw, RUN_OPTIONS)
	local ctx = new_run_context(M, opts_raw or {}, on_overlay)
	local ok_loop, loop_err = host.try(run_event_loop, ctx)
	cleanup_all(ctx)
	write_json_atomic(ctx.state_dir .. "/state.json", ctx.state)
	if not ok_loop then
		error(loop_err, 0)
	end
	if ctx.apply then
		climb.overlay_keep_files(ctx.best_dir, host.cwd, ctx.plan.keep, "apply", ctx.on_overlay)
	end
	host.log(("climb: finished (workers=%d, mode=%s) · baseline = %s%s -> best = %s%s · %d leg(s), %d req, %d out tok")
		:format(ctx.workers, ctx.swarm_mode, climb.format_score(ctx.plan.baseline_score), unit_pad(ctx.plan.unit),
			climb.format_score(ctx.state.incumbent_score), unit_pad(ctx.plan.unit),
			#ctx.state.completed_legs, ctx.state.total_usage.requests, ctx.state.total_usage.output))
	return {
		baseline_score = ctx.plan.baseline_score,
		incumbent_score = ctx.state.incumbent_score,
		incumbent_leg = ctx.state.incumbent_leg,
		completed_legs = #ctx.state.completed_legs,
		total_usage = ctx.state.total_usage,
		islands = ctx.state.islands,
		applied = ctx.apply,
		state_dir = ctx.state_dir,
	}
end

function climb.bind(M: any, bind_opts: BindOptions?)
	check_options("climb.bind", bind_opts, BIND_OPTIONS)
	local on_overlay: OverlayHook? = if bind_opts ~= nil then bind_opts.on_overlay else nil
	return table.freeze({
		init = function(opts: { [string]: any })
			return climb_init(M, opts, on_overlay)
		end,
		eval = function(target: string?, state_dir_opt: string?)
			return climb_eval(M, target, state_dir_opt, on_overlay)
		end,
		status = climb_status,
		run = function(opts_raw: { [string]: any }?)
			return climb_run(M, opts_raw, on_overlay)
		end,
	})
end

return climb
