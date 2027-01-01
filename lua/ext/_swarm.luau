--!strict

local load_options: () -> any = assert(host.load(host.extensions._options, "=hx/ext/_options"))
local check_options: typeof(require("./_options")) = load_options()

export type WritePolicy = "none" | "project" | "copy" | { string }
export type RoleState = "dormant" | "idle" | "running" | "exhausted" | "failed"
export type SwarmStopReason = "quiescent" | "pool_budget_reached" | "timed_out" | "interrupted" | "deadlocked" | "failed"

export type PolicySpec = {
	send: { string }?,
	write: WritePolicy?,
	shell_network: boolean?,
	board: boolean?,
	functions: { string }?,
}

export type RoleAllowance = {
	requests: number?,
	output_tokens: number?,
	seconds: number?,
	turns: number?,
}

export type FinishCheck = (any, string) -> string?

export type RoleSpec = {
	id: string,
	prompt: string,
	policy: string,
	model: string?,
	effort: string?,
	allowance: RoleAllowance?,
	fresh: boolean?,
	before_finish: FinishCheck?,
}

export type PoolBudget = {
	requests: number?,
	output_tokens: number?,
	seconds: number?,
}

export type SwarmSpec = {
	name: string,
	start: { string },
	policies: { [string]: PolicySpec },
	roles: { RoleSpec },
	pool: PoolBudget?,
	concurrency_max: number?,
	settle_secs: number?,
	state_dir: string?,
	output_from: { string }?,
	board_options: { [string]: any }?,
	allow_shared_writes: boolean?,
	allow_unsandboxed: boolean?,
}

export type SingleOpts = {
	name: string,
	id: string?,
	prompt: string,
	write: WritePolicy?,
	shell_network: boolean?,
	board: boolean?,
	board_options: { [string]: any }?,
	functions: { string }?,
	before_finish: FinishCheck?,
	model: string?,
	effort: string?,
	allowance: RoleAllowance?,
	fresh: boolean?,
	pool: PoolBudget?,
	state_dir: string?,
	allow_unsandboxed: boolean?,
}

export type UsageCounts = {
	requests: number,
	input: number,
	cached: number,
	output: number,
}

export type RunResult = {
	run_id: string,
	run_dir: string,
	stop_reason: SwarmStopReason,
	elapsed_secs: number,
	usage: UsageCounts,
	roles: { [string]: { state: RoleState, turns: number, usage: UsageCounts, last_words: string, error: string? } },
	output: string,
	patches: { string },
}

type WriteMode = "none" | "project" | "copy" | "scoped"
type MailKind = "task" | "message" | "receipt" | "steer"
type BudgetLimitKind = "requests" | "output_tokens" | "unknown_usage"
type TurnOutcome = "completed" | "budget_exhausted" | "failed"
type WrapNoticeState = "watching" | "pending" | "sent"
type CliMode = "run" | "validate" | "status" | "resume"

type MailItem = {
	id: number?,
	kind: MailKind,
	from: string,
	to: string,
	text: string,
	expect_reply: boolean,
	in_reply_to: number?,
	wake: boolean,
}

type OpenRequest = { id: number, from: string, to: string }

type OutboxEnvelope = {
	to: string,
	text: string,
	expect_reply: boolean,
	in_reply_to: number?,
	wake: boolean,
}

type RoleRuntime = {
	id: string,
	state: RoleState,
	turns: number,
	usage: UsageCounts,
	allowance: RoleAllowance,
	may_reply: { [string]: string },
	inbox: { MailItem },
	last_words: string,
	last_error: string?,
	patches: { string },
	conversation_file: string,
	steps: { any },
	prompt_cache_key: string?,
}

type SwarmState = {
	run_id: string,
	name: string,
	task: string,
	next_msg_id: number,
	started_at: number,
	finished_at: number?,
	stop_reason: SwarmStopReason?,
	pool: PoolBudget,
	pool_usage: UsageCounts,
	open_requests: { [string]: OpenRequest },
	roles: { [string]: RoleRuntime },
	role_order: { string },
	patches: { string },
}

type ActiveChild = {
	child_id: number,
	role_id: string,
	started_at: number,
	turn_num: number,
	copy_dir: string?,
	note_reply_ids: { string },
}

type WorkerSnapshot = {
	me: string,
	team: { string },
	may_send: { string },
	may_reply: { [string]: string },
	waiting_on: { string },
	peer_states: { [string]: RoleState },
	write_mode: WriteMode,
	write_paths: { string }?,
	shell_network: boolean?,
	board: boolean,
	allowed_functions: { string }?,
	multi_role: boolean,
}

type WorkerTurnJob = {
	snap: WorkerSnapshot,
	system: string,
	saved_steps: { any },
	prompt_cache_key: string?,
	wake_prompt: string,
	model: string,
	effort: string?,
	req_cap: number?,
	out_cap: number?,
	turn_seconds: number,
	turn_num: number,
	board_dir: string?,
	board_options: { [string]: any }?,
	before_finish: FinishCheck?,
}

type WorkerTurnResult = {
	outcome: TurnOutcome,
	limit_kind: BudgetLimitKind?,
	error: string?,
	words: string,
	steps: { any },
	usage: UsageCounts,
	outbox: { OutboxEnvelope },
	prompt_cache_key: string?,
}

type WorkerMeter = {
	usage: UsageCounts,
	known_output: number,
	limit_kind: BudgetLimitKind?,
}

type PostOfficeContext = {
	M: any,
	spec: SwarmSpec,
	run_dir: string,
	state: SwarmState,
	role_specs: { [string]: RoleSpec },
	send_grants: { [string]: { string } },
	send_sets: { [string]: { [string]: boolean } },
	role_systems: { [string]: string },
	board_dir: string?,
	concurrency_max: number,
	settle_secs: number,
	started_clock: number,
	dispatches: number,
	running: { [number]: ActiveChild },
	running_count: number,
	event_lines: { string },
}

type CliArgs = {
	mode: CliMode,
	targets: { string },
	words: { string },
	resume_id: string?,
	status_id: string?,
	add_requests: number?,
	add_output_tokens: number?,
	add_turns: number?,
	add_seconds: number?,
}

local MAX_MESSAGE_BYTES = 8192
local MAX_SENDS_PER_TURN = 16
local MAX_TURNS_DEFAULT = 20
local MAX_TURNS_LIMIT = 200
local MAX_CONCURRENCY = 64
local MAX_DISPATCHES = 2000
local DEFAULT_SETTLE_SECS = 0.25
local DEFAULT_STATE_DIR = ".hx/swarm"
local DEFAULT_WAIT_SLICE_SECS = 30
local NAME_PATTERN = "^[a-z0-9][a-z0-9%-]*$"

local EFFORTS: { [string]: boolean } = {
	minimal = true, low = true, medium = true, high = true, xhigh = true, max = true, ultra = true,
}

local ROLE_TRANSITIONS: { [RoleState]: { [RoleState]: boolean } } = {
	dormant = { running = true, exhausted = true },
	idle = { running = true, exhausted = true },
	running = { idle = true, exhausted = true, failed = true },
	exhausted = { idle = true },
	failed = {},
}

local SPEC_KEYS: { [string]: boolean } = {
	name = true, start = true, policies = true, roles = true, pool = true,
	concurrency_max = true, settle_secs = true, state_dir = true,
	output_from = true, board_options = true, allow_shared_writes = true, allow_unsandboxed = true,
}
local POLICY_KEYS: { [string]: boolean } = {
	send = true, write = true, shell_network = true, board = true, functions = true,
}
local ROLE_KEYS: { [string]: boolean } = {
	id = true, prompt = true, policy = true, model = true, effort = true, allowance = true, fresh = true, before_finish = true,
}
local ALLOWANCE_KEYS: { [string]: boolean } = { requests = true, output_tokens = true, seconds = true, turns = true }
local POOL_KEYS: { [string]: boolean } = { requests = true, output_tokens = true, seconds = true }
local BOARD_OPTION_KEYS: { [string]: boolean } = {
	messages_max = true, message_bytes_max = true, posts_per_agent_max = true,
	inject_bytes_max = true, pin_bytes_max = true, tasks_max = true,
	claim_ttl_secs = true, trusted_keys = true, persist_cursor = true,
	nudge_after_calls = true, nudge_every_calls = true, auto_inject = true, track_usage = true,
}
local RESERVED_FUNCTIONS: { [string]: boolean } = {
	agents = true, agent = true, wait = true, swarm = true, climb = true,
}

local SINGLE_KEYS: { [string]: string } = {
	name = "string", id = "string", prompt = "string", write = "any",
	shell_network = "boolean", board = "boolean", board_options = "table",
	functions = "table", before_finish = "function", model = "string", effort = "string",
	allowance = "table", fresh = "boolean", pool = "table", state_dir = "string", allow_unsandboxed = "boolean",
}
local RUN_OPTS_KEYS: { [string]: string } = { M = "table", state_dir = "string" }
local RESUME_OPTS_KEYS: { [string]: string } = {
	M = "table", state_dir = "string", before_finish = "table",
	add_requests = "number", add_output_tokens = "number", add_turns = "number", add_seconds = "number",
}
local SEND_OPTS_KEYS: { [string]: string } = { expect_reply = "boolean", in_reply_to = "number", wake = "boolean" }
local CLI_TOPUP_FLAGS: { [string]: string } = {
	["--add-requests"] = "add_requests",
	["--add-output-tokens"] = "add_output_tokens",
	["--add-turns"] = "add_turns",
	["--add-seconds"] = "add_seconds",
}
local CHILD_LOOP_FIELDS = {
	"provider", "xhigh", "model", "effort", "shell_network", "request_seconds",
	"max_output_tokens", "output_limit", "context_mode", "compact_at", "budget_wrap_up",
}

local run_seq = 0

local function make_usage(src: UsageCounts?): UsageCounts
	if not src then
		return { requests = 0, input = 0, cached = 0, output = 0 }
	end
	return {
		requests = src.requests or 0,
		input = src.input or 0,
		cached = src.cached or 0,
		output = src.output or 0,
	}
end

local function add_usage(dst: UsageCounts, src: UsageCounts)
	dst.requests += src.requests
	dst.input += src.input
	dst.cached += src.cached
	dst.output += src.output
end

local function to_set(items: { string }): { [string]: boolean }
	local set: { [string]: boolean } = {}
	for _, id in items do
		set[id] = true
	end
	return set
end

local function is_role_terminal(state: RoleState): boolean
	return state == "exhausted" or state == "failed"
end

local function is_role_runnable(state: RoleState): boolean
	return state == "dormant" or state == "idle"
end

local function transition_role(role: RoleRuntime, next_state: RoleState)
	local allowed = ROLE_TRANSITIONS[role.state]
	assert(allowed and allowed[next_state], ("swarm: invalid role transition %s -> %s for %s"):format(
		tostring(role.state), tostring(next_state), role.id))
	role.state = next_state
end

local function decode_write_policy(write_val: WritePolicy?): (WriteMode, { string }?)
	if write_val == nil or write_val == "none" then
		return "none", nil
	elseif write_val == "project" or write_val == "copy" then
		return write_val, nil
	end
	return "scoped", write_val :: { string }
end

local function is_valid_id(value: any): boolean
	return type(value) == "string" and #value >= 1 and #value <= 40 and string.match(value, NAME_PATTERN) ~= nil
end

local function is_pos_int(value: any): boolean
	return type(value) == "number" and value >= 1 and value < math.huge and math.floor(value) == value
end

local function is_pos_num(value: any): boolean
	return type(value) == "number" and value > 0 and value < math.huge
end

local function is_dense_string_list(value: any): (boolean, number)
	if type(value) ~= "table" then
		return false, 0
	end
	local n = #value
	local count = 0
	for k, item in pairs(value) do
		count += 1
		if type(k) ~= "number" or k < 1 or k > n or math.floor(k) ~= k or type(item) ~= "string" then
			return false, 0
		end
	end
	return count == n, n
end

local function collect_unknown_keys(tbl: { [any]: any }, allowed: { [string]: boolean }, prefix: string, errors: { string })
	for key in pairs(tbl) do
		if type(key) ~= "string" or not allowed[key] then
			table.insert(errors, ("%s: unknown field %q"):format(prefix, tostring(key)))
		end
	end
end

local function expand_send_targets(role_id: string, pol: PolicySpec?, order: { string }): ({ string }, { [string]: boolean }, boolean)
	local list: { string } = {}
	local set: { [string]: boolean } = {}
	local raw = if pol and type(pol.send) == "table" then pol.send else nil
	local only_self = raw ~= nil and #raw > 0
	if raw then
		for _, t in raw do
			if t == "*" then
				only_self = false
				for _, other in order do
					if other ~= role_id and not set[other] then
						set[other] = true
						table.insert(list, other)
					end
				end
			elseif t ~= role_id then
				only_self = false
				if not set[t] then
					set[t] = true
					table.insert(list, t)
				end
			end
		end
	end
	return list, set, only_self
end

local function normalize_rel_path(path: string): (string?, string?)
	if path == "" or path:find("%z") or path:sub(1, 1) == "/" or path:find("//", 1, true) or path:find("/$") then
		return nil, "must be a clean relative path without leading/trailing slash"
	end
	local parts = path:split("/")
	for _, part in parts do
		if part == "" or part == "." or part == ".." then
			return nil, "must not contain '.', '..' or empty segments"
		end
		if part == ".git" then
			return nil, "cannot grant write access to .git"
		end
	end
	return table.concat(parts, "/"), nil
end

local function paths_overlap(a: string, b: string): boolean
	return a == b or a:sub(1, #b + 1) == b .. "/" or b:sub(1, #a + 1) == a .. "/"
end

local function validate_write_policy(policy_name: string, write_val: any, allow_unsandboxed: boolean, errors: { string })
	if write_val == nil or write_val == "none" then
		if not host.sandboxed and not allow_unsandboxed then
			table.insert(errors, ("policy %q: write = \"none\" requires the sandbox"):format(policy_name))
		end
		return
	end
	if write_val == "project" or write_val == "copy" then
		return
	end
	local dense, n = is_dense_string_list(write_val)
	if not dense or n < 1 then
		table.insert(errors, ("policy %q: write must be \"none\", \"project\", \"copy\" or a nonempty list of relative paths"):format(policy_name))
		return
	end
	if not host.sandboxed and not allow_unsandboxed then
		table.insert(errors, ("policy %q: scoped write requires the sandbox"):format(policy_name))
	end
	for i = 1, n do
		local raw: string = write_val[i]
		local norm, why = normalize_rel_path(raw)
		if not norm then
			table.insert(errors, ("policy %q: write[%d] %q %s"):format(policy_name, i, raw, tostring(why)))
			continue
		end
		local cur = ""
		for _, seg in norm:split("/") do
			cur = if cur == "" then seg else cur .. "/" .. seg
			local st = host.stat(cur)
			if not st then
				table.insert(errors, ("policy %q: write[%d] %q does not exist"):format(policy_name, i, norm))
				break
			end
			if st.type == "link" then
				table.insert(errors, ("policy %q: write[%d] %q traverses a symlink"):format(policy_name, i, norm))
				break
			end
		end
	end
end

local function validate_budget(prefix: string, raw: any, keys: { [string]: boolean }, pool: PoolBudget?, allow_turns: boolean, errors: { string }): any
	if raw == nil then
		return nil
	end
	if type(raw) ~= "table" then
		table.insert(errors, prefix .. " must be a table")
		return nil
	end
	collect_unknown_keys(raw, keys, prefix, errors)
	if raw.requests ~= nil and not is_pos_int(raw.requests) then
		table.insert(errors, prefix .. ".requests must be a positive integer")
	elseif pool and pool.requests and raw.requests and raw.requests > pool.requests then
		table.insert(errors, prefix .. ".requests exceeds pool.requests")
	end
	if raw.output_tokens ~= nil and not is_pos_int(raw.output_tokens) then
		table.insert(errors, prefix .. ".output_tokens must be a positive integer")
	elseif pool and pool.output_tokens and raw.output_tokens and raw.output_tokens > pool.output_tokens then
		table.insert(errors, prefix .. ".output_tokens exceeds pool.output_tokens")
	end
	if raw.seconds ~= nil and not is_pos_num(raw.seconds) then
		table.insert(errors, prefix .. ".seconds must be a positive number")
	end
	if allow_turns and raw.turns ~= nil and (not is_pos_int(raw.turns) or raw.turns > MAX_TURNS_LIMIT) then
		table.insert(errors, ("%s.turns must be an integer in 1..%d"):format(prefix, MAX_TURNS_LIMIT))
	end
	return raw
end

local function validate_policy_functions(policy_name: string, raw: any, errors: { string })
	if raw == nil then
		return
	end
	local ok, n = is_dense_string_list(raw)
	if not ok then
		table.insert(errors, ("policy %q: functions must be a list of function names"):format(policy_name))
		return
	end
	for i = 1, n do
		local name: string = raw[i]
		if name == "" or RESERVED_FUNCTIONS[name] then
			table.insert(errors, ("policy %q: functions[%d] %q is not allowed"):format(policy_name, i, name))
		end
	end
end

local function validate_board_options(raw: any, policies: any, errors: { string })
	if raw == nil then
		return
	end
	if type(raw) ~= "table" then
		table.insert(errors, "spec.board_options must be a table")
		return
	end
	if raw.dir ~= nil then
		table.insert(errors, "spec.board_options: dir is managed by swarm")
	end
	if raw.fresh ~= nil then
		table.insert(errors, "spec.board_options: fresh is managed by swarm")
	end
	for key in pairs(raw) do
		if key ~= "dir" and key ~= "fresh" and (type(key) ~= "string" or not BOARD_OPTION_KEYS[key]) then
			table.insert(errors, ("spec.board_options: unknown field %q"):format(tostring(key)))
		end
	end
	local any_board = false
	if type(policies) == "table" then
		for _, pol in pairs(policies) do
			if type(pol) == "table" and pol.board == true then
				any_board = true
				break
			end
		end
	end
	if not any_board then
		table.insert(errors, "spec.board_options requires at least one policy with board = true")
	end
end

local function validate_policies(policies: any, role_ids: { [string]: boolean }, role_count: number, allow_unsandboxed: boolean, errors: { string })
	if type(policies) ~= "table" then
		table.insert(errors, "policies must be a table")
		return
	end
	for raw_name, raw_pol in pairs(policies) do
		if not is_valid_id(raw_name) then
			table.insert(errors, ("policy name %q must match ^[a-z0-9][a-z0-9-]*$ (1..40 chars)"):format(tostring(raw_name)))
			continue
		end
		local name: string = raw_name :: any
		if type(raw_pol) ~= "table" then
			table.insert(errors, ("policy %q must be a table"):format(name))
			continue
		end
		local pol: { [string]: any } = raw_pol :: any
		collect_unknown_keys(pol, POLICY_KEYS, "policy " .. name, errors)
		if pol.send ~= nil then
			local dense, n = is_dense_string_list(pol.send)
			if not dense then
				table.insert(errors, ("policy %q: send must be a list of role ids"):format(name))
			else
				if role_count == 1 and n > 0 then
					table.insert(errors, ("policy %q: single-role workflow cannot have send targets"):format(name))
				end
				for i = 1, n do
					local target: string = (pol.send :: { string })[i]
					if target ~= "*" and not role_ids[target] then
						table.insert(errors, ("policy %q: send target %q is not a known role"):format(name, target))
					end
				end
			end
		end
		if pol.shell_network ~= nil and type(pol.shell_network) ~= "boolean" then
			table.insert(errors, ("policy %q: shell_network must be a boolean"):format(name))
		end
		if pol.board ~= nil and type(pol.board) ~= "boolean" then
			table.insert(errors, ("policy %q: board must be a boolean"):format(name))
		elseif pol.board == true and decode_write_policy(pol.write) ~= "project" then
			table.insert(errors, ("policy %q: board = true requires write = \"project\""):format(name))
		end
		validate_policy_functions(name, pol.functions, errors)
		validate_write_policy(name, pol.write, allow_unsandboxed, errors)
	end
end

local function validate_roles(roles: any, policies: any, pool: PoolBudget?, errors: { string }): ({ [string]: RoleSpec }, { string })
	local by_id: { [string]: RoleSpec } = {}
	local order: { string } = {}
	if type(roles) ~= "table" or #roles < 1 then
		table.insert(errors, "roles must be a nonempty list")
		return by_id, order
	end
	local count = 0
	for i, raw_role in pairs(roles) do
		count += 1
		if type(i) ~= "number" or i < 1 or i > #roles or math.floor(i) ~= i then
			table.insert(errors, "roles must be a dense list")
			return by_id, order
		end
		local prefix = ("roles[%d]"):format(i)
		if type(raw_role) ~= "table" then
			table.insert(errors, prefix .. " must be a table")
			continue
		end
		local role: { [string]: any } = raw_role :: any
		collect_unknown_keys(role, ROLE_KEYS, prefix, errors)
		if not is_valid_id(role.id) then
			table.insert(errors, prefix .. ".id must match ^[a-z0-9][a-z0-9-]*$ (1..40 chars)")
		elseif by_id[role.id] then
			table.insert(errors, ("duplicate role id %q"):format(role.id))
		else
			by_id[role.id] = role :: any
			table.insert(order, role.id)
		end
		if type(role.prompt) ~= "string" or not string.find(role.prompt, "%S") then
			table.insert(errors, prefix .. ".prompt must be a nonempty string")
		end
		if type(role.policy) ~= "string" or type(policies) ~= "table" or policies[role.policy] == nil then
			table.insert(errors, ("%s.policy %q does not name a defined policy"):format(prefix, tostring(role.policy)))
		end
		if role.model ~= nil and (type(role.model) ~= "string" or role.model == "") then
			table.insert(errors, prefix .. ".model must be a nonempty string")
		end
		if role.effort ~= nil and (type(role.effort) ~= "string" or not EFFORTS[role.effort]) then
			table.insert(errors, prefix .. ".effort is not a supported effort level")
		end
		if role.fresh ~= nil and type(role.fresh) ~= "boolean" then
			table.insert(errors, prefix .. ".fresh must be a boolean")
		end
		if role.before_finish ~= nil and type(role.before_finish) ~= "function" then
			table.insert(errors, prefix .. ".before_finish must be a function")
		end
		validate_budget(prefix .. ".allowance", role.allowance, ALLOWANCE_KEYS, pool, true, errors)
	end
	if count ~= #roles then
		table.insert(errors, "roles must be a dense list")
	end
	return by_id, order
end

local function validate_reachability(spec: SwarmSpec, by_id: { [string]: RoleSpec }, order: { string }, errors: { string })
	local send_map: { [string]: { string } } = {}
	for _, id in order do
		local role = by_id[id]
		local targets, _, only_self = expand_send_targets(id, spec.policies[role.policy], order)
		if only_self then
			table.insert(errors, ("role %q: policy %q only allows sending to itself"):format(id, role.policy))
		end
		send_map[id] = targets
	end
	local reached: { [string]: boolean } = {}
	local queue: { string } = {}
	for _, sid in spec.start do
		if by_id[sid] and not reached[sid] then
			reached[sid] = true
			table.insert(queue, sid)
		end
	end
	local head = 1
	while head <= #queue do
		local cur = queue[head]
		head += 1
		for _, nxt in send_map[cur] or {} do
			if not reached[nxt] then
				reached[nxt] = true
				table.insert(queue, nxt)
			end
		end
	end
	for _, id in order do
		if not reached[id] then
			table.insert(errors, ("role %q is unreachable from start"):format(id))
		end
	end
end

local function validate_write_overlaps(spec: SwarmSpec, by_id: { [string]: RoleSpec }, order: { string }, errors: { string })
	if spec.allow_shared_writes == true then
		return
	end
	local project_writers: { string } = {}
	local scoped_writers: { { id: string, paths: { string } } } = {}
	for _, id in order do
		local pol = spec.policies[by_id[id].policy]
		local mode, paths = decode_write_policy(if pol then pol.write else nil)
		if mode == "project" then
			table.insert(project_writers, id)
		elseif mode == "scoped" and paths then
			table.insert(scoped_writers, { id = id, paths = paths })
		end
	end
	if #project_writers > 1 then
		table.insert(errors, ("multiple roles write \"project\" (%s); set allow_shared_writes = true to allow"):format(
			table.concat(project_writers, ", ")))
	elseif #project_writers == 1 and #scoped_writers > 0 then
		table.insert(errors, ("role %q writes \"project\" overlapping scoped writer %q; set allow_shared_writes = true to allow"):format(
			project_writers[1], scoped_writers[1].id))
	end
	for i = 1, #scoped_writers do
		for j = i + 1, #scoped_writers do
			for _, pa in scoped_writers[i].paths do
				for _, pb in scoped_writers[j].paths do
					if paths_overlap(pa, pb) then
						table.insert(errors, ("roles %q and %q have overlapping write paths (%q, %q); set allow_shared_writes = true to allow"):format(
							scoped_writers[i].id, scoped_writers[j].id, pa, pb))
					end
				end
			end
		end
	end
end

local function validate_role_ref_list(raw: any, field: string, role_ids: { [string]: boolean }, unique: boolean, errors: { string }): { string }
	local ok, n = is_dense_string_list(raw)
	local out: { string } = {}
	if not ok or n < 1 then
		table.insert(errors, field .. " must be a nonempty list of role ids")
		return out
	end
	local seen: { [string]: boolean } = {}
	for i = 1, n do
		local id: string = raw[i]
		if not role_ids[id] then
			table.insert(errors, ("%s[%d]: unknown role %q"):format(field, i, id))
		elseif unique and seen[id] then
			table.insert(errors, ("%s: duplicate role %q"):format(field, id))
		else
			seen[id] = true
			table.insert(out, id)
		end
	end
	return out
end

local function validate_spec(spec: any): { ok: boolean, errors: { string }, summary: { roles: number, start: { string } } }
	local errors: { string } = {}
	if type(spec) ~= "table" then
		return { ok = false, errors = { "spec must be a table" }, summary = { roles = 0, start = {} } }
	end
	collect_unknown_keys(spec, SPEC_KEYS, "spec", errors)
	if not is_valid_id(spec.name) then
		table.insert(errors, "spec.name must match ^[a-z0-9][a-z0-9-]*$ (1..40 chars)")
	end
	if spec.allow_shared_writes ~= nil and type(spec.allow_shared_writes) ~= "boolean" then
		table.insert(errors, "spec.allow_shared_writes must be a boolean")
	end
	if spec.allow_unsandboxed ~= nil and type(spec.allow_unsandboxed) ~= "boolean" then
		table.insert(errors, "spec.allow_unsandboxed must be a boolean")
	end
	if spec.concurrency_max ~= nil and (not is_pos_int(spec.concurrency_max) or spec.concurrency_max > MAX_CONCURRENCY) then
		table.insert(errors, ("spec.concurrency_max must be an integer in 1..%d"):format(MAX_CONCURRENCY))
	end
	if spec.settle_secs ~= nil and (type(spec.settle_secs) ~= "number" or spec.settle_secs < 0 or spec.settle_secs >= math.huge) then
		table.insert(errors, "spec.settle_secs must be a non-negative finite number")
	end
	if spec.state_dir ~= nil and (type(spec.state_dir) ~= "string" or spec.state_dir == "") then
		table.insert(errors, "spec.state_dir must be a nonempty string")
	end
	local pool: PoolBudget? = validate_budget("spec.pool", spec.pool, POOL_KEYS, nil, false, errors)
	local by_id, order = validate_roles(spec.roles, spec.policies, pool, errors)
	local role_id_set = to_set(order)
	validate_policies(spec.policies, role_id_set, #order, spec.allow_unsandboxed == true, errors)
	validate_board_options(spec.board_options, spec.policies, errors)
	local start_list = validate_role_ref_list(spec.start, "spec.start", role_id_set, true, errors)
	if spec.output_from ~= nil then
		validate_role_ref_list(spec.output_from, "spec.output_from", role_id_set, false, errors)
	end
	if #errors == 0 then
		validate_reachability(spec :: SwarmSpec, by_id, order, errors)
		validate_write_overlaps(spec :: SwarmSpec, by_id, order, errors)
	end
	return { ok = #errors == 0, errors = errors, summary = { roles = #order, start = start_list } }
end

local function make_single_spec(opts: SingleOpts): SwarmSpec
	assert(type(opts) == "table", "swarm.single: expected an options table")
	check_options("swarm.single", opts, SINGLE_KEYS)
	local role_id = opts.id or opts.name
	local write_policy: WritePolicy = if opts.write == nil then "none" else opts.write
	return {
		name = opts.name,
		start = { role_id },
		policies = {
			[role_id] = {
				send = {},
				write = write_policy,
				shell_network = opts.shell_network,
				board = opts.board,
				functions = opts.functions,
			},
		},
		roles = {
			{
				id = role_id,
				prompt = opts.prompt,
				policy = role_id,
				model = opts.model,
				effort = opts.effort,
				allowance = opts.allowance,
				fresh = opts.fresh,
				before_finish = opts.before_finish,
			},
		},
		pool = opts.pool,
		state_dir = opts.state_dir,
		output_from = { role_id },
		board_options = opts.board_options,
		allow_unsandboxed = opts.allow_unsandboxed,
	}
end

local function load_default_loop(): any
	local chunk: () -> any = assert(host.load(host.default_loop, "=loop"))
	return chunk()
end

local function write_json(path: string, data: any)
	local ok, err = host.write(path, json.encode(data, { indent = 2 }) .. "\n")
	if not ok then
		error(("swarm: cannot write %s: %s"):format(path, tostring(err)), 0)
	end
end

local function read_json(path: string): any
	local text, err = host.read(path)
	if not text then
		error(("swarm: cannot read %s: %s"):format(path, tostring(err)), 0)
	end
	local parsed, perr = json.decode(text)
	if type(parsed) ~= "table" then
		error(("swarm: invalid JSON in %s: %s"):format(path, tostring(perr)), 0)
	end
	return parsed
end

local function resolve_run_dir(target: string, state_dir: string?): string
	local base = state_dir or DEFAULT_STATE_DIR
	if target ~= "last" then
		if host.stat(target .. "/state.json") then
			return target
		end
		local candidate = base .. "/" .. target
		if host.stat(candidate .. "/state.json") then
			return candidate
		end
		error(("swarm: run %q not found under %s"):format(target, base), 0)
	end
	local entries = host.list(base)
	if not entries then
		error(("swarm: no runs found in %s"):format(base), 0)
	end
	local newest: string? = nil
	local newest_mtime = -1
	for _, entry in entries do
		if entry:sub(-1) == "/" then
			local dir = base .. "/" .. entry:sub(1, -2)
			local st = host.stat(dir .. "/state.json")
			if st and (st.mtime > newest_mtime or (st.mtime == newest_mtime and (newest == nil or dir > newest))) then
				newest = dir
				newest_mtime = st.mtime
			end
		end
	end
	if not newest then
		error(("swarm: no saved runs in %s"):format(base), 0)
	end
	return newest
end

local function log_progress(text: string)
	if not host.quiet then
		host.log(host.printable(text))
	end
end

local function emit_event(ctx: PostOfficeContext, kind: string, fields: { [string]: any })
	local sec, nsec = host.wall_time()
	local entry = table.clone(fields)
	entry.type = kind
	entry.ts = sec + nsec / 1e9
	table.insert(ctx.event_lines, json.encode(entry) :: string)
end

local function persist_state(ctx: PostOfficeContext)
	local roles_out: { [string]: any } = {}
	for _, id in ctx.state.role_order do
		local snap: { [string]: any } = table.clone(ctx.state.roles[id]) :: any
		snap.steps = nil
		roles_out[id] = snap
	end
	local state_out: { [string]: any } = table.clone(ctx.state) :: any
	state_out.roles = roles_out
	write_json(ctx.run_dir .. "/state.json", state_out)
	if #ctx.event_lines > 0 then
		local path = ctx.run_dir .. "/events.jsonl"
		local payload = (host.read(path) or "") .. table.concat(ctx.event_lines, "\n") .. "\n"
		table.clear(ctx.event_lines)
		local ok, err = host.write(path, payload)
		if not ok then
			error(("swarm: cannot write %s: %s"):format(path, tostring(err)), 0)
		end
	end
end

local function enqueue_mail(
	role: RoleRuntime,
	kind: MailKind,
	from: string,
	text: string,
	id: number?,
	expect_reply: boolean?,
	in_reply_to: number?,
	wake: boolean?
)
	table.insert(role.inbox, {
		id = id,
		kind = kind,
		from = from,
		to = role.id,
		text = text,
		expect_reply = expect_reply == true,
		in_reply_to = in_reply_to,
		wake = if wake == nil then true else wake,
	})
end

local function write_policy_summary(write_val: WritePolicy?): string
	local mode, paths = decode_write_policy(write_val)
	if mode == "none" then
		return "read-only (project files cannot be modified; temporary files belong in $TMPDIR)"
	elseif mode == "project" then
		return "project working tree (do not commit, push, or alter git branches)"
	elseif mode == "copy" then
		return "isolated project copy (changes return as a patch)"
	end
	return "scoped paths only: " .. table.concat(paths or {}, ", ")
end

local function build_role_system(base_system: string, spec: SwarmSpec, role: RoleSpec, pol: PolicySpec, send_list: { string }): string
	local parts = {
		base_system, "", "# Role: " .. role.id, "", role.prompt, "",
		"# Access policy", "- Write access: " .. write_policy_summary(pol.write),
	}
	if pol.shell_network == false then
		table.insert(parts, "- Shell network: disabled")
	end
	if #spec.roles > 1 then
		local peers = {}
		for _, other in spec.roles do
			if other.id ~= role.id then
				table.insert(peers, other.id)
			end
		end
		table.insert(parts, "")
		table.insert(parts, "# Team messaging")
		table.insert(parts, "- Teammates: " .. table.concat(peers, ", "))
		table.insert(parts, "- May initiate messages to: " .. (if #send_list > 0 then table.concat(send_list, ", ") else "none (reply only)"))
		table.insert(parts, "- Use `send_message(to, text, { expect_reply?, in_reply_to?, wake? })` to coordinate.")
		table.insert(parts, "- To wait for a reply, send with `expect_reply = true` and END YOUR TURN; you wake automatically when the reply arrives.")
		table.insert(parts, "- Answer incoming requests `[#N]` with `in_reply_to = N`. Do not send empty thank-you acknowledgements.")
	end
	return table.concat(parts, "\n")
end

local function format_wake_prompt(items: { MailItem }): string
	local blocks = {}
	for _, item in items do
		if item.kind == "task" then
			table.insert(blocks, item.text)
		elseif item.kind == "steer" then
			table.insert(blocks, ("[operator message from %s]\n%s"):format(item.from, item.text))
		elseif item.kind == "receipt" then
			local ref = if item.in_reply_to then (" for #%d"):format(item.in_reply_to) else ""
			table.insert(blocks, ("[receipt%s from %s]\n%s"):format(ref, item.from, item.text))
		else
			local tag = if item.id then ("#%d "):format(item.id) else ""
			local reply_tag = if item.in_reply_to then (" (in reply to #%d)"):format(item.in_reply_to) else ""
			local req_tag = if item.expect_reply then " [reply expected]" else ""
			table.insert(blocks, ("[%sfrom %s%s%s]\n%s"):format(tag, item.from, reply_tag, req_tag, item.text))
		end
	end
	return table.concat(blocks, "\n\n")
end

local function child_loop(parent_M: any, prefix: string): any
	local printer = function(...: any)
		local args = table.pack(...)
		local out = {}
		for i = 1, args.n do
			table.insert(out, tostring(args[i]))
		end
		local line = table.concat(out, "\t"):gsub("[%c]", " ")
		if line ~= "" and not host.quiet then
			host.log(prefix .. line:sub(1, 240))
		end
	end
	if coroutine.running() == nil then
		(_G :: any).print = printer
		return parent_M
	end
	local env: { [any]: any } = setmetatable({}, { __index = _G }) :: any
	env.print = printer
	env._G = env
	local chunk: () -> any = assert(host.load(host.default_loop, "=loop", env))
	local child_M = chunk()
	for _, field in CHILD_LOOP_FIELDS do
		child_M[field] = parent_M[field]
	end
	if type(parent_M.functions) == "table" then
		local existing: { [string]: boolean } = {}
		for _, fn in child_M.functions do
			if type(fn) == "table" and type(fn.name) == "string" then
				existing[fn.name] = true
			end
		end
		for _, fn in parent_M.functions do
			if type(fn) == "table" and type(fn.name) == "string" and not existing[fn.name] then
				table.insert(child_M.functions, fn)
			end
		end
	end
	return child_M
end

local function resolve_reply_grant(pending_replies: { [string]: string }, send_allowed: boolean, to: string, in_reply_to: number?): (number?, string?)
	local reply_key = if in_reply_to then tostring(in_reply_to) else nil
	if reply_key and pending_replies[reply_key] == to then
		return in_reply_to, reply_key
	end
	if not send_allowed then
		for k, sender in pairs(pending_replies) do
			if sender == to then
				if not in_reply_to then
					return tonumber(k), k
				end
				error(("send_message: policy does not allow messaging %q (pass matching in_reply_to)"):format(to), 0)
			end
		end
		error(("send_message: policy does not allow messaging %q"):format(to), 0)
	end
	return in_reply_to, reply_key
end

local function make_send_message_fn(snap: WorkerSnapshot, outbox: { OutboxEnvelope })
	local team_set = to_set(snap.team)
	local send_set = to_set(snap.may_send)
	local waiting_set = to_set(snap.waiting_on)
	local pending_replies = table.clone(snap.may_reply)
	return function(to: any, text: any, opts: any): string
		assert(type(to) == "string" and to ~= "", "send_message: recipient id must be a nonempty string")
		assert(type(text) == "string" and string.find(text, "%S"), "send_message: text must be a nonempty string")
		check_options("send_message", opts, SEND_OPTS_KEYS)
		if to == snap.me then
			error("send_message: cannot message yourself", 0)
		end
		if not team_set[to] then
			error(("send_message: unknown teammate %q"):format(to), 0)
		end
		if #text > MAX_MESSAGE_BYTES then
			error(("send_message: message exceeds %d bytes (%d); write to a file and send its path"):format(MAX_MESSAGE_BYTES, #text), 0)
		end
		if #outbox >= MAX_SENDS_PER_TURN then
			error(("send_message: at most %d messages per turn"):format(MAX_SENDS_PER_TURN), 0)
		end
		local expect_reply = opts ~= nil and opts.expect_reply == true
		local wake = if opts and opts.wake ~= nil then opts.wake ~= false else true
		local in_reply_to: number? = nil
		if opts and opts.in_reply_to ~= nil then
			assert(is_pos_int(opts.in_reply_to), "send_message: in_reply_to must be a positive integer")
			in_reply_to = opts.in_reply_to
		end
		local resolved_reply, reply_key = resolve_reply_grant(pending_replies, send_set[to] == true, to, in_reply_to)
		if expect_reply and resolved_reply == nil and waiting_set[to] then
			error(("send_message: already waiting for a reply from %q; end your turn to wait"):format(to), 0)
		end
		if reply_key and pending_replies[reply_key] == to then
			pending_replies[reply_key] = nil
		end
		if expect_reply and resolved_reply == nil then
			waiting_set[to] = true
		end
		table.insert(outbox, { to = to, text = text, expect_reply = expect_reply, in_reply_to = resolved_reply, wake = wake })
		local pstate = snap.peer_states[to]
		local note = if is_role_terminal(pstate)
			then (" (%s is %s and will not wake)"):format(to, pstate)
			elseif expect_reply then " End your turn to wait for the reply."
			else ""
		return ("Queued message to %s.%s"):format(to, note)
	end
end

local function extract_last_words(steps: { any }): string
	local words = {}
	for _, step in steps do
		if step.type == "user_input" or step.type == "function_result" then
			table.clear(words)
		elseif step.type == "model_output" then
			local parts = {}
			for _, part in step.content or {} do
				if part.type == "text" and type(part.text) == "string" and part.text ~= "" then
					table.insert(parts, part.text)
				end
			end
			if #parts > 0 then
				table.insert(words, table.concat(parts))
			end
		end
	end
	return table.concat(words, "\n")
end

local function configure_worker_functions(
	M: any,
	snap: WorkerSnapshot,
	outbox: { OutboxEnvelope },
	board_dir: string?,
	board_options: { [string]: any }?
)
	local drop_write = snap.write_mode == "none"
	local allowed: { [string]: boolean }? = if snap.allowed_functions ~= nil then to_set(snap.allowed_functions) else nil
	local filtered = {}
	for _, fn in M.functions do
		local name = fn.name
		if fn.lead or RESERVED_FUNCTIONS[name] then
			continue
		end
		if drop_write and (name == "write" or name == "edit") then
			continue
		end
		if allowed ~= nil and not allowed[name] then
			continue
		end
		table.insert(filtered, fn)
	end
	if snap.multi_role then
		table.insert(filtered, {
			name = "send_message",
			usage = "send_message(to, text, {expect_reply?, in_reply_to?, wake?}) -> text: queues a message to teammate `to`. Delivered when your turn ends; set expect_reply=true and end your turn to wait for an answer.",
			run = make_send_message_fn(snap, outbox),
		})
	end
	M.functions = filtered
	if snap.board and board_dir then
		local bind_opts: { [string]: any } = if board_options ~= nil then table.clone(board_options) else {}
		bind_opts.dir = board_dir
		bind_opts.fresh = false
		local load_board: () -> any = assert(host.load(host.extensions._board, "=hx/ext/_board"))
		load_board().bind(M, bind_opts)
	end
end

local function record_reply_usage(meter: WorkerMeter, reply: any)
	meter.usage.requests += 1
	local u = reply.usage
	if type(u) == "table" then
		meter.usage.input += u.total_input_tokens or 0
		meter.usage.cached += u.total_cached_tokens or 0
		if u.total_output_tokens ~= nil or u.total_thought_tokens ~= nil then
			meter.known_output += 1
			meter.usage.output += (u.total_output_tokens or 0) + (u.total_thought_tokens or 0)
		end
	end
end

local function install_budget_meter(M: any, req_cap: number?, out_cap: number?): WorkerMeter
	local meter: WorkerMeter = { usage = make_usage(), known_output = 0, limit_kind = nil }
	local wrap_state: WrapNoticeState = "watching"
	local wrap_ratio = if type(M.budget_wrap_up) == "number" then M.budget_wrap_up else 0.85

	for _, tool in M.tools do
		local orig_run = tool.run
		tool.run = function(args: { [string]: any })
			local out, is_err, extra = orig_run(args)
			if wrap_state == "pending" then
				wrap_state = "sent"
				out = (if type(out) == "string" then out else tostring(out or ""))
					.. "\n[budget notice: nearing allowance cap; wrap up and send any required reply now]"
			end
			return out, is_err, extra
		end
	end

	local orig_request = M.request
	M.request = function(sys: string, req_steps: { any }, req_model: string?, req_effort: string?, cache_key: string?)
		if req_cap ~= nil and meter.usage.requests >= req_cap then
			meter.limit_kind = "requests"
			error("request budget reached", 0)
		end
		if out_cap ~= nil and meter.usage.output >= out_cap then
			meter.limit_kind = "output_tokens"
			error("output token budget reached", 0)
		end
		local saved_max = M.max_output_tokens
		if out_cap ~= nil then
			local left = math.max(1, out_cap - meter.usage.output)
			M.max_output_tokens = if saved_max then math.min(saved_max, left) else left
		end
		local ok_req, reply = pcall(orig_request, sys, req_steps, req_model, req_effort, cache_key)
		M.max_output_tokens = saved_max
		if not ok_req then
			error(reply, 0)
		end
		record_reply_usage(meter, reply)
		if out_cap ~= nil and meter.known_output < meter.usage.requests then
			meter.limit_kind = "unknown_usage"
			error("output usage unknown under output token budget", 0)
		end
		if out_cap ~= nil and meter.usage.output > out_cap then
			meter.limit_kind = "output_tokens"
			error("output token budget reached", 0)
		end
		if wrap_state == "watching" and reply.status == "requires_action" then
			local near_req = req_cap ~= nil and meter.usage.requests >= math.ceil(req_cap * wrap_ratio)
			local near_out = out_cap ~= nil and meter.usage.output >= math.ceil(out_cap * wrap_ratio)
			if near_req or near_out then
				wrap_state = "pending"
			end
		end
		return reply
	end
	return meter
end

local function run_worker_turn(parent_M: any, job: WorkerTurnJob): string
	local snap = job.snap
	local M = child_loop(parent_M, ("[%s] "):format(snap.me))
	M.model = job.model
	if job.effort then
		M.effort = job.effort
	end
	if snap.shell_network ~= nil then
		M.shell_network = snap.shell_network
	end
	M.wait = nil
	M.before_finish = job.before_finish
	M.agent_before_finish = nil
	M.agent_identity = function()
		return { name = snap.me, run = job.turn_num, isolated = snap.write_mode ~= "project" }
	end

	local outbox: { OutboxEnvelope } = {}
	configure_worker_functions(M, snap, outbox, job.board_dir, job.board_options)
	local meter = install_budget_meter(M, job.req_cap, job.out_cap)

	local talk = M.Conversation.new(job.model)
	if job.prompt_cache_key then
		talk.prompt_cache_key = job.prompt_cache_key
	end
	talk.steps = table.clone(job.saved_steps)
	talk:say(job.wake_prompt)

	local ok, err = host.timed(job.turn_seconds, function()
		M.turn(job.system, talk)
	end)
	local outcome: TurnOutcome = "completed"
	if not ok then
		talk:abandon("the turn ended: " .. tostring(err))
		outcome = if meter.limit_kind ~= nil then "budget_exhausted" else "failed"
	end

	local result: WorkerTurnResult = {
		outcome = outcome,
		limit_kind = meter.limit_kind,
		error = if ok then nil else tostring(err),
		words = extract_last_words(talk.steps),
		steps = talk.steps,
		usage = meter.usage,
		outbox = outbox,
		prompt_cache_key = talk.prompt_cache_key,
	}
	return json.encode(result)
end

local function copy_project_to(dest: string)
	local skip: { [string]: boolean } = { [".git"] = true, [".hx"] = true }
	local paths = {}
	for _, entry in host.list(".") or {} do
		local name = entry:gsub("/$", "")
		if not skip[name] then
			table.insert(paths, name)
		end
	end
	host.sh({ "mkdir", "-p", "--", dest })
	if #paths > 0 then
		local cmd = { "cp", "-a", "--reflink=auto", "--" }
		for _, p in paths do
			table.insert(cmd, p)
		end
		table.insert(cmd, dest)
		if host.sh(cmd).code ~= 0 then
			for _, rel in host.walk(".") or {} do
				if rel:sub(-1) ~= "/" and rel:sub(1, 4) ~= ".hx/" then
					local data = host.read(rel)
					if data ~= nil then
						host.write(dest .. "/" .. rel, data)
					end
				end
			end
		end
	end
	host.sh({ "git", "-C", dest, "init", "-q" })
	host.sh({ "git", "-C", dest, "add", "-A" })
	host.sh({ "git", "-C", dest, "-c", "user.email=hx@local", "-c", "user.name=hx", "commit", "-q", "-m", "base", "--allow-empty" })
end

local function collect_copy_patch(copy_dir: string, patch_path: string): string?
	host.sh({ "git", "-C", copy_dir, "add", "-A" })
	local diff = host.sh({ "git", "-C", copy_dir, "diff", "--cached" }, { split = true })
	local saved: string? = nil
	if diff.code == 0 and diff.out ~= "" then
		assert(host.write(patch_path, diff.out))
		saved = patch_path
	end
	host.sh({ "rm", "-rf", "--", copy_dir })
	return saved
end

local function pool_remaining(ctx: PostOfficeContext): (number?, number?, number?)
	local pool = ctx.state.pool
	local req_left = if pool.requests then math.max(0, pool.requests - ctx.state.pool_usage.requests) else nil
	local out_left = if pool.output_tokens then math.max(0, pool.output_tokens - ctx.state.pool_usage.output) else nil
	local sec_left = if pool.seconds then math.max(0, pool.seconds - (os.clock() - ctx.started_clock)) else nil
	return req_left, out_left, sec_left
end

local function role_remaining(ctx: PostOfficeContext, role: RoleRuntime): (number?, number?, number)
	local a = role.allowance
	local req_left = if a.requests then math.max(0, a.requests - role.usage.requests) else nil
	local out_left = if a.output_tokens then math.max(0, a.output_tokens - role.usage.output) else nil
	local preq, pout, psec = pool_remaining(ctx)
	if preq ~= nil then
		req_left = if req_left ~= nil then math.min(req_left, preq) else preq
	end
	if pout ~= nil then
		out_left = if out_left ~= nil then math.min(out_left, pout) else pout
	end
	local default_sec: number = ctx.M.agent_seconds or 1800
	local turn_sec = math.min(a.seconds or default_sec, default_sec)
	if psec ~= nil then
		turn_sec = math.min(turn_sec, math.max(0.1, psec))
	end
	return req_left, out_left, turn_sec
end

local function role_is_exhausted(role: RoleRuntime): boolean
	local a = role.allowance
	return role.turns >= (a.turns or MAX_TURNS_DEFAULT)
		or (a.requests ~= nil and role.usage.requests >= a.requests)
		or (a.output_tokens ~= nil and role.usage.output >= a.output_tokens)
end

local function waiting_on_list(ctx: PostOfficeContext, role_id: string): { string }
	local seen: { [string]: boolean } = {}
	local out: { string } = {}
	for _, req in pairs(ctx.state.open_requests) do
		if req.from == role_id and not seen[req.to] then
			seen[req.to] = true
			table.insert(out, req.to)
		end
	end
	table.sort(out)
	return out
end

local function open_request_keys_for(ctx: PostOfficeContext, role_id: string): { string }
	local keys: { string } = {}
	for k, req in pairs(ctx.state.open_requests) do
		if req.to == role_id then
			table.insert(keys, k)
		end
	end
	table.sort(keys)
	return keys
end

local function settle_request_with_receipt(ctx: PostOfficeContext, req_key: string, why: string)
	local req = ctx.state.open_requests[req_key]
	if not req then
		return
	end
	ctx.state.open_requests[req_key] = nil
	local recipient = ctx.state.roles[req.to]
	if recipient then
		recipient.may_reply[req_key] = nil
	end
	local asker = ctx.state.roles[req.from]
	emit_event(ctx, "receipt", { request = req.id, from = req.to, to = req.from, reason = why })
	if asker and not is_role_terminal(asker.state) then
		enqueue_mail(asker, "receipt", req.to, why, nil, false, req.id, true)
	end
end

local function fail_open_requests_for(ctx: PostOfficeContext, role_id: string, why: string)
	for _, k in open_request_keys_for(ctx, role_id) do
		settle_request_with_receipt(ctx, k, why)
	end
end

local function has_waking_mail(role: RoleRuntime): boolean
	for _, item in role.inbox do
		if item.wake then
			return true
		end
	end
	return false
end

local function route_outbox(ctx: PostOfficeContext, sender: RoleRuntime, envelopes: { OutboxEnvelope })
	local allowed_sends = ctx.send_sets[sender.id]
	for i, env in envelopes do
		if i > MAX_SENDS_PER_TURN then
			emit_event(ctx, "message_rejected", { from = sender.id, to = env.to, reason = "per-turn send limit" })
			break
		end
		local recipient = ctx.state.roles[env.to]
		if not recipient or env.to == sender.id or #env.text == 0 or #env.text > MAX_MESSAGE_BYTES then
			emit_event(ctx, "message_rejected", { from = sender.id, to = env.to, reason = "invalid recipient or size" })
			continue
		end
		local reply_key = if env.in_reply_to then tostring(env.in_reply_to) else nil
		local used_reply = reply_key ~= nil and sender.may_reply[reply_key] == env.to
		if not allowed_sends[env.to] and not used_reply then
			emit_event(ctx, "message_rejected", { from = sender.id, to = env.to, reason = "policy denied" })
			continue
		end
		if used_reply and reply_key then
			sender.may_reply[reply_key] = nil
			local open_req = ctx.state.open_requests[reply_key]
			if open_req and open_req.to == sender.id and open_req.from == env.to then
				ctx.state.open_requests[reply_key] = nil
			end
		end

		local msg_id = ctx.state.next_msg_id
		ctx.state.next_msg_id += 1
		local wake = env.wake or (env.in_reply_to ~= nil)
		emit_event(ctx, "message", {
			id = msg_id, from = sender.id, to = env.to,
			expect_reply = env.expect_reply, in_reply_to = env.in_reply_to, wake = wake, bytes = #env.text,
		})
		log_progress(("  [%s -> %s #%d] %s"):format(sender.id, env.to, msg_id, env.text:gsub("%s+", " "):sub(1, 100)))

		if env.expect_reply then
			ctx.state.open_requests[tostring(msg_id)] = { id = msg_id, from = sender.id, to = env.to }
		end
		if is_role_terminal(recipient.state) then
			if env.expect_reply then
				settle_request_with_receipt(ctx, tostring(msg_id), ("%s is %s and could not receive message #%d"):format(
					env.to, recipient.state, msg_id))
			end
			continue
		end
		enqueue_mail(recipient, "message", sender.id, env.text, msg_id, env.expect_reply, env.in_reply_to, wake)
	end
end

local function build_worker_snapshot(ctx: PostOfficeContext, role: RoleRuntime, pol: PolicySpec): WorkerSnapshot
	local peer_states: { [string]: RoleState } = {}
	for _, id in ctx.state.role_order do
		peer_states[id] = ctx.state.roles[id].state
	end
	local write_mode, write_paths = decode_write_policy(pol.write)
	return {
		me = role.id,
		team = ctx.state.role_order,
		may_send = ctx.send_grants[role.id],
		may_reply = table.clone(role.may_reply),
		waiting_on = waiting_on_list(ctx, role.id),
		peer_states = peer_states,
		write_mode = write_mode,
		write_paths = write_paths,
		shell_network = pol.shell_network,
		board = pol.board == true,
		allowed_functions = if pol.functions ~= nil then table.clone(pol.functions) else nil,
		multi_role = #ctx.spec.roles > 1,
	}
end

local function prepare_spawn_opts(snap: WorkerSnapshot, role_id: string, turn_num: number): ({ [string]: any }, string?)
	local spawn_opts: { [string]: any } = {}
	if snap.write_mode == "none" and host.sandboxed then
		spawn_opts.read_only = true
	elseif snap.write_mode == "scoped" and host.sandboxed then
		spawn_opts.write = snap.write_paths
	elseif snap.write_mode == "copy" then
		local copy_dir = ("%s/swarm-%s-%d"):format(host.copies, role_id, turn_num)
		copy_project_to(copy_dir)
		spawn_opts.cwd = copy_dir
		return spawn_opts, copy_dir
	end
	return spawn_opts, nil
end

local function spawn_role_turn(ctx: PostOfficeContext, role: RoleRuntime)
	local rspec = ctx.role_specs[role.id]
	local req_cap, out_cap, turn_sec = role_remaining(ctx, role)
	if (req_cap ~= nil and req_cap < 1) or (out_cap ~= nil and out_cap < 1) then
		transition_role(role, "exhausted")
		fail_open_requests_for(ctx, role.id, role.id .. " exhausted its budget")
		return
	end

	local batch = role.inbox
	role.inbox = {}
	local note_reply_ids: { string } = {}
	for _, item in batch do
		if item.id ~= nil and item.kind == "message" then
			local key = tostring(item.id)
			role.may_reply[key] = item.from
			if not item.expect_reply then
				table.insert(note_reply_ids, key)
			end
		end
	end
	if rspec.fresh and role.turns > 0 then
		role.steps = {}
		role.prompt_cache_key = nil
	end

	local snap = build_worker_snapshot(ctx, role, ctx.spec.policies[rspec.policy])
	local model = rspec.model or ctx.M.agent_model or ctx.M.model
	local turn_num = role.turns + 1
	local spawn_opts, copy_dir = prepare_spawn_opts(snap, role.id, turn_num)

	transition_role(role, "running")
	ctx.dispatches += 1
	emit_event(ctx, "turn_start", { role = role.id, turn = turn_num, messages = #batch, model = model })
	log_progress(("swarm: waking %s (turn %d, %d msg)"):format(role.id, turn_num, #batch))

	local job: WorkerTurnJob = {
		snap = snap,
		system = ctx.role_systems[role.id],
		saved_steps = role.steps,
		prompt_cache_key = role.prompt_cache_key,
		wake_prompt = format_wake_prompt(batch),
		model = model,
		effort = rspec.effort or ctx.M.effort,
		req_cap = req_cap,
		out_cap = out_cap,
		turn_seconds = turn_sec,
		turn_num = turn_num,
		board_dir = ctx.board_dir,
		board_options = ctx.spec.board_options,
		before_finish = rspec.before_finish,
	}
	local child_id: number = host.spawn(spawn_opts, run_worker_turn, ctx.M, job)
	ctx.running[child_id] = {
		child_id = child_id,
		role_id = role.id,
		started_at = os.clock(),
		turn_num = turn_num,
		copy_dir = copy_dir,
		note_reply_ids = note_reply_ids,
	}
	ctx.running_count += 1
end

local function settle_role_after_turn(ctx: PostOfficeContext, role: RoleRuntime, parsed: WorkerTurnResult)
	if parsed.outcome == "budget_exhausted" then
		transition_role(role, "exhausted")
		role.last_error = parsed.error
		emit_event(ctx, "budget_exhausted", { role = role.id, reason = parsed.limit_kind, usage = role.usage })
		fail_open_requests_for(ctx, role.id, ("%s reached its %s budget"):format(role.id, tostring(parsed.limit_kind)))
		return
	end
	if parsed.outcome == "failed" then
		transition_role(role, "failed")
		role.last_error = parsed.error
		fail_open_requests_for(ctx, role.id, ("%s failed: %s"):format(role.id, tostring(parsed.error)))
		return
	end
	if role_is_exhausted(role) then
		transition_role(role, "exhausted")
		emit_event(ctx, "budget_exhausted", { role = role.id, reason = "allowance", usage = role.usage })
		fail_open_requests_for(ctx, role.id, role.id .. " reached its turn/allowance cap")
		return
	end
	transition_role(role, "idle")
	if #waiting_on_list(ctx, role.id) > 0 then
		return
	end
	local excerpt = if role.last_words ~= "" then role.last_words:sub(1, 600) else "(no final text)"
	for _, k in open_request_keys_for(ctx, role.id) do
		settle_request_with_receipt(ctx, k, ("%s ended its turn without replying. Last words:\n%s"):format(role.id, excerpt))
	end
end

local function finish_role_turn(ctx: PostOfficeContext, active: ActiveChild, child_ok: boolean, raw: string)
	local role = ctx.state.roles[active.role_id]
	role.turns = active.turn_num
	for _, note_key in active.note_reply_ids do
		role.may_reply[note_key] = nil
	end
	if active.copy_dir then
		local saved = collect_copy_patch(active.copy_dir, ("%s/patches/%s-%d.patch"):format(ctx.run_dir, role.id, active.turn_num))
		if saved then
			table.insert(role.patches, saved)
			table.insert(ctx.state.patches, saved)
		end
	end

	local dec = if child_ok and type(raw) == "string" and raw ~= "" then json.decode(raw) else nil
	local parsed: WorkerTurnResult? = if type(dec) == "table" then dec :: WorkerTurnResult else nil
	if not parsed then
		transition_role(role, "failed")
		role.last_error = if child_ok then "malformed worker payload" else tostring(raw)
		emit_event(ctx, "turn_end", { role = role.id, turn = role.turns, outcome = "failed", error = role.last_error })
		fail_open_requests_for(ctx, role.id, ("%s failed: %s"):format(role.id, tostring(role.last_error)))
		persist_state(ctx)
		return
	end

	add_usage(role.usage, parsed.usage)
	add_usage(ctx.state.pool_usage, parsed.usage)
	role.steps = parsed.steps
	role.prompt_cache_key = parsed.prompt_cache_key
	if parsed.words ~= "" then
		role.last_words = parsed.words
	end
	write_json(ctx.run_dir .. "/" .. role.conversation_file, {
		role = role.id, prompt_cache_key = role.prompt_cache_key, steps = role.steps,
	})
	if #parsed.outbox > 0 then
		route_outbox(ctx, role, parsed.outbox)
	end
	settle_role_after_turn(ctx, role, parsed)
	emit_event(ctx, "turn_end", {
		role = role.id, turn = role.turns, outcome = parsed.outcome, state = role.state,
		requests = parsed.usage.requests, output = parsed.usage.output, sends = #parsed.outbox,
		elapsed_secs = os.clock() - active.started_at,
	})
	persist_state(ctx)
end

local function reap_child(ctx: PostOfficeContext, timeout_secs: number): boolean
	local id, ok, raw = host.wait(timeout_secs, ctx.running)
	if not id then
		return false
	end
	local active = ctx.running[id]
	if active then
		ctx.running[id] = nil
		ctx.running_count -= 1
		finish_role_turn(ctx, active, ok, raw or "")
	end
	return true
end

local function stop_all_running(ctx: PostOfficeContext)
	for child_id in pairs(ctx.running) do
		host.stop(child_id)
	end
	while ctx.running_count > 0 and reap_child(ctx, 5) do
	end
end

local function check_pool_stop(ctx: PostOfficeContext): SwarmStopReason?
	local req_left, out_left, sec_left = pool_remaining(ctx)
	if sec_left ~= nil and sec_left <= 0 then
		return "timed_out"
	end
	if (req_left ~= nil and req_left <= 0) or (out_left ~= nil and out_left <= 0) or ctx.dispatches >= MAX_DISPATCHES then
		return "pool_budget_reached"
	end
	return nil
end

local function dispatch_ready_roles(ctx: PostOfficeContext)
	for _, id in ctx.state.role_order do
		if ctx.running_count >= ctx.concurrency_max then
			break
		end
		local role = ctx.state.roles[id]
		if is_role_runnable(role.state) and has_waking_mail(role) then
			spawn_role_turn(ctx, role)
		end
	end
end

local function collect_one_or_settle(ctx: PostOfficeContext, slice: number)
	if not reap_child(ctx, slice) or ctx.settle_secs <= 0 then
		return
	end
	local until_clock = os.clock() + ctx.settle_secs
	while ctx.running_count > 0 do
		local left = until_clock - os.clock()
		if left <= 0 or not reap_child(ctx, left) then
			break
		end
	end
end

local function build_context(M: any, spec: SwarmSpec, run_dir: string, state: SwarmState): PostOfficeContext
	local role_specs: { [string]: RoleSpec } = {}
	local send_grants: { [string]: { string } } = {}
	local send_sets: { [string]: { [string]: boolean } } = {}
	local role_systems: { [string]: string } = {}
	local base_system = M.system_prompt()
	local any_board = false

	for _, r in spec.roles do
		local pol = spec.policies[r.policy]
		role_specs[r.id] = r
		any_board = any_board or (pol.board == true)
		local list, set = expand_send_targets(r.id, pol, state.role_order)
		send_grants[r.id] = list
		send_sets[r.id] = set
		role_systems[r.id] = build_role_system(base_system, spec, r, pol, list)
	end

	local conc = spec.concurrency_max or math.min(#spec.roles, M.agent_limit or 8)
	return {
		M = M, spec = spec, run_dir = run_dir, state = state,
		role_specs = role_specs, send_grants = send_grants, send_sets = send_sets, role_systems = role_systems,
		board_dir = if any_board then run_dir .. "/board" else nil,
		concurrency_max = math.max(1, math.min(MAX_CONCURRENCY, conc)),
		settle_secs = if spec.settle_secs ~= nil then spec.settle_secs else DEFAULT_SETTLE_SECS,
		started_clock = os.clock(), dispatches = 0, running = {}, running_count = 0, event_lines = {},
	}
end

local function build_output(spec: SwarmSpec, state: SwarmState): string
	local sources = spec.output_from or spec.start
	if #sources == 1 then
		local r = state.roles[sources[1]]
		return if r then r.last_words else ""
	end
	local blocks = {}
	for _, id in sources do
		local r = state.roles[id]
		if r and r.last_words ~= "" then
			table.insert(blocks, ("## %s\n\n%s"):format(id, r.last_words))
		end
	end
	return table.concat(blocks, "\n\n")
end

local function quiescent_stop_reason(ctx: PostOfficeContext): SwarmStopReason
	if next(ctx.state.open_requests) ~= nil then
		return "deadlocked"
	end
	local any_failed = false
	local any_completed = false
	for _, id in ctx.state.role_order do
		local r = ctx.state.roles[id]
		if r.state == "failed" then
			any_failed = true
		elseif r.turns > 0 then
			any_completed = true
		end
	end
	return if any_failed and not any_completed then "failed" else "quiescent"
end

local function run_post_office_loop(ctx: PostOfficeContext): SwarmStopReason
	while true do
		local pool_stop = check_pool_stop(ctx)
		if pool_stop then
			stop_all_running(ctx)
			return pool_stop
		end
		dispatch_ready_roles(ctx)
		if ctx.running_count == 0 then
			return quiescent_stop_reason(ctx)
		end
		local _, _, sec_left = pool_remaining(ctx)
		local slice = if sec_left then math.min(DEFAULT_WAIT_SLICE_SECS, math.max(0.05, sec_left)) else DEFAULT_WAIT_SLICE_SECS
		collect_one_or_settle(ctx, slice)
	end
end

local function drive_post_office(ctx: PostOfficeContext): RunResult
	local ok, outcome = host.try(function()
		return run_post_office_loop(ctx)
	end)
	local stop_reason: SwarmStopReason
	if ok then
		stop_reason = outcome :: SwarmStopReason
	else
		stop_all_running(ctx)
		if outcome == "interrupted" or outcome == "terminated" then
			stop_reason = "interrupted"
		else
			stop_reason = "failed"
			emit_event(ctx, "run_error", { error = tostring(outcome) })
		end
	end

	local sec, nsec = host.wall_time()
	ctx.state.finished_at = sec + nsec / 1e9
	ctx.state.stop_reason = stop_reason
	local elapsed_secs = os.clock() - ctx.started_clock
	emit_event(ctx, "run_end", { stop_reason = stop_reason, elapsed_secs = elapsed_secs, usage = ctx.state.pool_usage })
	persist_state(ctx)

	local summary_roles: { [string]: { state: RoleState, turns: number, usage: UsageCounts, last_words: string, error: string? } } = {}
	for _, id in ctx.state.role_order do
		local r = ctx.state.roles[id]
		summary_roles[id] = {
			state = r.state, turns = r.turns, usage = make_usage(r.usage), last_words = r.last_words, error = r.last_error,
		}
	end
	return {
		run_id = ctx.state.run_id, run_dir = ctx.run_dir, stop_reason = stop_reason, elapsed_secs = elapsed_secs,
		usage = make_usage(ctx.state.pool_usage), roles = summary_roles,
		output = build_output(ctx.spec, ctx.state), patches = table.clone(ctx.state.patches),
	}
end

local function new_role_runtime(id: string, allowance: RoleAllowance?): RoleRuntime
	return {
		id = id, state = "dormant", turns = 0, usage = make_usage(),
		allowance = if allowance then table.clone(allowance) else {},
		may_reply = {}, inbox = {}, last_words = "", last_error = nil, patches = {},
		conversation_file = "conversations/" .. id .. ".json", steps = {}, prompt_cache_key = nil,
	}
end

local function serializable_spec(spec: SwarmSpec): { [string]: any }
	local out: { [string]: any } = table.clone(spec :: any)
	local roles = {}
	for _, r in spec.roles do
		local copy: { [string]: any } = table.clone(r :: any)
		copy.before_finish = nil
		table.insert(roles, copy)
	end
	out.roles = roles
	return out
end

local function collect_before_finish(spec: SwarmSpec): { [string]: FinishCheck }?
	local hooks: { [string]: FinishCheck } = {}
	local count = 0
	for _, r in spec.roles do
		if r.before_finish ~= nil then
			hooks[r.id] = r.before_finish
			count += 1
		end
	end
	return if count > 0 then hooks else nil
end

local function attach_before_finish(spec: SwarmSpec, raw_hooks: any)
	if raw_hooks == nil then
		return
	end
	local by_id: { [string]: RoleSpec } = {}
	for _, r in spec.roles do
		by_id[r.id] = r
	end
	for role_id, fn in pairs(raw_hooks) do
		local role = if type(role_id) == "string" then by_id[role_id] else nil
		if not role then
			error(("swarm.resume: before_finish references unknown role %q"):format(tostring(role_id)), 0)
		end
		if type(fn) ~= "function" then
			error(("swarm.resume: before_finish.%s must be a function"):format(tostring(role_id)), 0)
		end
		role.before_finish = fn
	end
end

local function run_swarm(spec: SwarmSpec, task: string, opts: { M: any?, state_dir: string? }?): RunResult
	check_options("swarm.run", opts, RUN_OPTS_KEYS)
	assert(type(task) == "string" and task:find("%S"), "swarm.run: expected a nonempty task")
	local v = validate_spec(spec)
	if not v.ok then
		error("swarm.validate failed:\n- " .. table.concat(v.errors, "\n- "), 0)
	end

	local base_dir = (opts and opts.state_dir) or spec.state_dir or DEFAULT_STATE_DIR
	if not host.stat(base_dir .. "/.gitignore") then
		host.write(base_dir .. "/.gitignore", "*\n")
	end
	run_seq += 1
	local sec, nsec = host.wall_time()
	local run_id = ("%s-%012d-%09d-%d"):format(spec.name, sec, nsec, run_seq)
	local run_dir = base_dir .. "/" .. run_id

	local roles: { [string]: RoleRuntime } = {}
	local order: { string } = {}
	for _, r in spec.roles do
		table.insert(order, r.id)
		roles[r.id] = new_role_runtime(r.id, r.allowance)
	end
	for _, sid in spec.start do
		enqueue_mail(roles[sid], "task", "user", task)
	end

	local state: SwarmState = {
		run_id = run_id, name = spec.name, task = task, next_msg_id = 1,
		started_at = sec + nsec / 1e9, finished_at = nil, stop_reason = nil,
		pool = if spec.pool then table.clone(spec.pool) else {}, pool_usage = make_usage(),
		open_requests = {}, roles = roles, role_order = order, patches = {},
	}
	write_json(run_dir .. "/spec.json", { spec = serializable_spec(spec), task = task })
	local M = if opts and opts.M then opts.M else load_default_loop()
	local ctx = build_context(M, spec, run_dir, state)
	emit_event(ctx, "run_start", { run_id = run_id, name = spec.name, roles = order, start = spec.start })
	persist_state(ctx)
	return drive_post_office(ctx)
end

local function normalize_steer_messages(messages: any): { { to: string, text: string } }
	assert(type(messages) == "table", "swarm.resume: expected message table or list of messages")
	if type(messages.to) == "string" and type(messages.text) == "string" then
		local single_text: string = messages.text
		assert(single_text:find("%S"), "swarm.resume: message text must be nonempty")
		return { { to = messages.to, text = single_text } }
	end
	local out: { { to: string, text: string } } = {}
	assert(#messages >= 1, "swarm.resume: expected at least one message")
	for i = 1, #messages do
		local m = messages[i]
		assert(type(m) == "table" and type(m.to) == "string" and type(m.text) == "string",
			("swarm.resume: invalid message at index %d"):format(i))
		local mtext: string = m.text
		assert(mtext:find("%S"), ("swarm.resume: invalid message at index %d"):format(i))
		table.insert(out, { to = m.to, text = mtext })
	end
	return out
end

local function bump_if_set(tbl: { [string]: any }, key: string, delta: number)
	if delta > 0 and tbl[key] ~= nil then
		tbl[key] += delta
	end
end

local function apply_budget_topup(state: SwarmState, opts: { [string]: any }?)
	if not opts then
		return
	end
	local add_req: number = opts.add_requests or 0
	local add_out: number = opts.add_output_tokens or 0
	local add_turns: number = opts.add_turns or 0
	bump_if_set(state.pool :: any, "requests", add_req)
	bump_if_set(state.pool :: any, "output_tokens", add_out)
	bump_if_set(state.pool :: any, "seconds", opts.add_seconds or 0)
	for _, id in state.role_order do
		local r = state.roles[id]
		bump_if_set(r.allowance :: any, "requests", add_req)
		bump_if_set(r.allowance :: any, "output_tokens", add_out)
		if add_turns > 0 then
			r.allowance.turns = math.min(MAX_TURNS_LIMIT, (r.allowance.turns or MAX_TURNS_DEFAULT) + add_turns)
		end
		if r.state == "exhausted" and not role_is_exhausted(r) then
			transition_role(r, "idle")
			r.last_error = nil
		end
	end
end

local function load_saved_roles(run_dir: string, saved_state: any): { [string]: RoleRuntime }
	local roles: { [string]: RoleRuntime } = {}
	for _, id in saved_state.role_order do
		local rs = saved_state.roles[id]
		assert(ROLE_TRANSITIONS[rs.state] ~= nil, ("swarm.resume: invalid saved state %q for role %s"):format(tostring(rs.state), id))
		local role = new_role_runtime(id, rs.allowance)
		role.state = if rs.state == "running" then "idle" else rs.state
		role.turns = rs.turns or 0
		role.usage = make_usage(rs.usage)
		role.may_reply = rs.may_reply or {}
		role.inbox = rs.inbox or {}
		role.last_words = rs.last_words or ""
		role.last_error = rs.last_error
		role.patches = rs.patches or {}
		role.conversation_file = rs.conversation_file
		role.prompt_cache_key = rs.prompt_cache_key
		local conv_path = run_dir .. "/" .. role.conversation_file
		if host.stat(conv_path) then
			local conv = read_json(conv_path)
			if type(conv.steps) == "table" then
				role.steps = conv.steps
			end
			if type(conv.prompt_cache_key) == "string" then
				role.prompt_cache_key = conv.prompt_cache_key
			end
		end
		roles[id] = role
	end
	return roles
end

local function resume_swarm(target: string, messages: any, opts: { [string]: any }?): RunResult
	check_options("swarm.resume", opts, RESUME_OPTS_KEYS)
	local run_dir = resolve_run_dir(target, if opts then opts.state_dir else nil)
	local spec: SwarmSpec = read_json(run_dir .. "/spec.json").spec
	if opts and opts.before_finish ~= nil then
		attach_before_finish(spec, opts.before_finish)
	end
	local saved_state = read_json(run_dir .. "/state.json")
	local v = validate_spec(spec)
	if not v.ok then
		error("swarm.resume: saved spec invalid:\n- " .. table.concat(v.errors, "\n- "), 0)
	end

	local state: SwarmState = {
		run_id = saved_state.run_id, name = saved_state.name, task = saved_state.task,
		next_msg_id = saved_state.next_msg_id or 1, started_at = saved_state.started_at or 0,
		finished_at = nil, stop_reason = nil,
		pool = saved_state.pool or {}, pool_usage = make_usage(saved_state.pool_usage),
		open_requests = saved_state.open_requests or {}, roles = load_saved_roles(run_dir, saved_state),
		role_order = saved_state.role_order, patches = saved_state.patches or {},
	}
	apply_budget_topup(state, opts)

	local steer = normalize_steer_messages(messages)
	for _, m in steer do
		local r = state.roles[m.to]
		if not r then
			error(("swarm.resume: unknown role %q"):format(m.to), 0)
		end
		if is_role_terminal(r.state) then
			error(("swarm.resume: role %q is %s (add budget to resume an exhausted role)"):format(m.to, r.state), 0)
		end
		enqueue_mail(r, "steer", "user", m.text)
	end

	local M = if opts and opts.M then opts.M else load_default_loop()
	local ctx = build_context(M, spec, run_dir, state)
	emit_event(ctx, "run_resume", { messages = #steer })
	persist_state(ctx)
	return drive_post_office(ctx)
end

local function swarm_status(target: string, state_dir: string?): any
	return read_json(resolve_run_dir(target, state_dir) .. "/state.json")
end

local function read_all_stdin(): string
	local lines = {}
	while true do
		local line = host.input("")
		if not line then
			break
		end
		table.insert(lines, line)
	end
	return table.concat(lines, "\n")
end

local function parse_cli_args(args: { string }): CliArgs
	local explicit_mode: CliMode? = nil
	local function set_mode(next_mode: CliMode)
		assert(explicit_mode == nil, ("swarm: conflicting CLI modes %q and %q"):format(tostring(explicit_mode), next_mode))
		explicit_mode = next_mode
	end
	local parsed: CliArgs = {
		mode = "run", targets = {}, words = {}, resume_id = nil, status_id = nil,
		add_requests = nil, add_output_tokens = nil, add_turns = nil, add_seconds = nil,
	}
	local i = if args[1] == "--" then 2 else 1
	while i <= #args do
		local a = args[i]
		local topup_key = CLI_TOPUP_FLAGS[a]
		if a == "--validate" then
			set_mode("validate")
		elseif a == "--status" then
			set_mode("status")
			i += 1
			parsed.status_id = args[i] or "last"
		elseif a == "--resume" then
			set_mode("resume")
			i += 1
			parsed.resume_id = assert(args[i], "--resume requires a run id or 'last'")
		elseif a == "--to" then
			i += 1
			local target = assert(args[i], "--to requires a role id")
			table.insert(parsed.targets, target)
		elseif topup_key then
			i += 1
			local dst: any = parsed
			dst[topup_key] = assert(tonumber(args[i]), a .. " requires a number")
		elseif a == "--" then
			for j = i + 1, #args do
				table.insert(parsed.words, args[j])
			end
			break
		else
			table.insert(parsed.words, a)
		end
		i += 1
	end
	parsed.mode = explicit_mode or "run"
	return parsed
end

local function print_result_summary(name: string, result: RunResult)
	if result.output ~= "" then
		print(result.output)
	end
	if #result.patches > 0 then
		host.log("patches: " .. table.concat(result.patches, ", "))
	end
	host.log(("[swarm %s: %s in %.1fs, %d replies, %d tokens in (%d read from cache), %d out · run %s]"):format(
		name, result.stop_reason, result.elapsed_secs, result.usage.requests,
		result.usage.input, result.usage.cached, result.usage.output, result.run_id
	))
end

local function swarm_main(spec: SwarmSpec, opts: { M: any?, state_dir: string? }?): number
	local cli = parse_cli_args(host.args)
	if cli.mode == "validate" then
		local v = validate_spec(spec)
		if v.ok then
			print(("OK: %s (%d role(s), start: %s)"):format(spec.name, v.summary.roles, table.concat(v.summary.start, ", ")))
			return 0
		end
		for _, e in v.errors do
			host.log("error: " .. e)
		end
		return 1
	end
	if cli.mode == "status" then
		print(json.encode(swarm_status(cli.status_id or "last", (opts and opts.state_dir) or spec.state_dir), { indent = 2 }))
		return 0
	end

	local text = table.concat(cli.words, " ")
	if not text:find("%S") then
		text = read_all_stdin()
	end
	if not text:find("%S") then
		host.log("swarm: expected a task or message on the command line or stdin")
		return 2
	end

	local result: RunResult
	if cli.mode == "resume" then
		local targets: { string } = if #cli.targets > 0 then cli.targets else { spec.start[1] }
		local msgs = {}
		for _, to in targets do
			table.insert(msgs, { to = to, text = text })
		end
		result = resume_swarm(cli.resume_id or "last", msgs, {
			M = if opts then opts.M else nil,
			state_dir = (opts and opts.state_dir) or spec.state_dir,
			before_finish = collect_before_finish(spec),
			add_requests = cli.add_requests,
			add_output_tokens = cli.add_output_tokens,
			add_turns = cli.add_turns,
			add_seconds = cli.add_seconds,
		})
	else
		result = run_swarm(spec, text, opts)
	end
	print_result_summary(spec.name, result)
	return if result.stop_reason == "quiescent" then 0 elseif result.stop_reason == "interrupted" then 130 else 1
end

local function with_loop(M: any, opts: any): any
	local merged: { [string]: any } = if opts then table.clone(opts) else {}
	merged.M = M
	return merged
end

local swarm = {
	single = make_single_spec,
	validate = validate_spec,
	run = run_swarm,
	resume = resume_swarm,
	status = swarm_status,
	main = swarm_main,
}

function swarm.bind(M: any)
	return {
		single = make_single_spec,
		validate = validate_spec,
		run = function(spec: SwarmSpec, task: string, opts: { state_dir: string? }?): RunResult
			return run_swarm(spec, task, with_loop(M, opts))
		end,
		resume = function(target: string, messages: any, opts: { [string]: any }?): RunResult
			return resume_swarm(target, messages, with_loop(M, opts))
		end,
		status = swarm_status,
		main = function(spec: SwarmSpec, opts: { state_dir: string? }?): number
			return swarm_main(spec, with_loop(M, opts))
		end,
	}
end

return swarm
