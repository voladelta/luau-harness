--!strict

local load_options: () -> any = assert(host.load(host.extensions._options, "=hx/ext/_options"))
local check_options: typeof(require("./_options")) = load_options()

type Identity = {
	name: string,
	run: number,
	isolated: boolean,
}

type Actor = {
	author: string,
	run: number,
	is_lead: boolean,
	isolated: boolean,
	owner_key: string,
}

type Message = {
	id: string,
	author: string,
	to: string?,
	run: number,
	ts_sec: number,
	topic: string?,
	reply_to: string?,
	text: string,
}

type MessagePair = {
	filename: string,
	msg: Message,
}

type DirCache = { kind: "scan" } | { kind: "clean", revision: string }
type GitignoreState = { kind: "none" } | { kind: "pending", root: string } | { kind: "ready" }
type CursorState = { kind: "off" } | { kind: "pending" } | { kind: "loaded" }
type TopicFilter = { kind: "all" } | { kind: "only", set: { [string]: boolean } }

type UsageTotals = {
	requests: number,
	lead_requests: number,
	input: number,
	cached: number,
	output: number,
	thought: number,
}

type UsageState = { kind: "off" } | { kind: "pending" } | { kind: "loaded", totals: UsageTotals }

type ClaimState =
	{ kind: "empty" }
	| { kind: "expired", owner: string, age_secs: number }
	| { kind: "active", owner: string, note: string?, ts_sec: number, age_secs: number, ttl_secs: number? }

type ActiveClaim = {
	owner: string,
	note: string?,
	ts_sec: number,
	age_secs: number,
	ttl_secs: number?,
}

type PinProvenance = "worker" | "lead" | "host"

type PinEntry = {
	value: any,
	author: string,
	note: string?,
	ts_sec: number,
	provenance: PinProvenance,
	verified: boolean,
	revision: string?,
}

type TaskStatus = "pending" | "claimed" | "done"

type TaskRecord = {
	id: string,
	title: string,
	status: TaskStatus,
	topic: string?,
	note: string?,
	blocked_by: { string },
	created_by: string,
	created_ts_sec: number,
	owner: string?,
	owner_run: number?,
	claimed_ts_sec: number?,
	ttl_secs: number?,
	completed_by: string?,
	result: string?,
	completed_ts_sec: number?,
}

type TaskView = {
	id: string,
	title: string,
	status: TaskStatus,
	topic: string?,
	note: string?,
	blocked_by: { string },
	blocked_by_open: { string },
	created_by: string,
	owner: string?,
	age_secs: number?,
	ttl_secs: number?,
	completed_by: string?,
	result: string?,
}

type PostReceipt = {
	read id: string,
	read author: string,
	read to: string?,
	read topic: string?,
	read reply_to: string?,
	read bytes: number,
}

type ClaimReceipt =
	{ read ok: boolean, read key: string, read owner: string, read note: string? }
	| {
		read ok: boolean,
		read key: string,
		read owner: string,
		read note: string?,
		read replaced: string?,
		read ttl_secs: number?,
	}

type ReleaseReceipt =
	{ read ok: boolean, read key: string }
	| { read ok: boolean, read key: string, read reason: string }
	| { read ok: boolean, read key: string, read owner: string, read reason: string }

type PinReceipt = {
	read key: string,
	read author: string,
	read bytes: number,
	read provenance: PinProvenance,
	read verified: boolean,
	read revision: string?,
}

type TaskReceipt =
	{ read ok: boolean, read id: string, read status: TaskStatus }
	| { read ok: boolean, read id: string, read reason: string }
	| { read ok: boolean, read id: string, read reason: string, read owner: string? }
	| { read ok: boolean, read id: string, read reason: string, read blocked_by: { string } }
	| {
		read ok: boolean,
		read id: string,
		read status: TaskStatus,
		read owner: string,
		read replaced: string?,
		read ttl_secs: number?,
	}

type Config = {
	session_dir: string,
	msgs_dir: string,
	claims_dir: string,
	pins_dir: string,
	tasks_dir: string,
	cursors_dir: string,
	usage_dir: string,
	project_root: string,
	default_gitignore_root: string?,
	inside_project: boolean,
	messages_max: number,
	message_bytes_max: number,
	posts_per_agent_max: number,
	inject_bytes_max: number,
	pin_bytes_max: number,
	tasks_max: number,
	claim_ttl_secs: number?,
	trusted_keys: { [string]: boolean },
	persist_cursor: boolean,
	nudge_after_calls: number,
	nudge_every_calls: number,
	auto_inject: boolean,
	track_usage: boolean,
}

type AgentState = {
	seen: { [string]: boolean },
	post_count: number,
	lua_calls: number,
	local_seq: number,
	dir_cache: DirCache,
	topics: TopicFilter,
	cursor: CursorState,
	usage: UsageState,
}

type BoardContext = {
	loop: any,
	cfg: Config,
	states: { [string]: AgentState },
	gitignore: GitignoreState,
}

type PostOpts = { topic: string?, reply_to: string?, to: string? }
type ReadOpts = {
	since: string?,
	topic: string?,
	author: string?,
	to: string?,
	limit: number?,
	unread_only: boolean?,
	mark_seen: boolean?,
}
type ClaimOpts = { force: boolean?, ttl_secs: number? }
type ForceOpts = { force: boolean? }
type PinOpts = { expected_rev: string?, verified: boolean? }
type TaskAddOpts = { blocked_by: { string }?, topic: string?, note: string?, ttl_secs: number? }
type WriteOpts = { create_only: boolean?, expected_revision: string? }

type BindOpts = {
	dir: string?,
	fresh: boolean?,
	messages_max: number?,
	message_bytes_max: number?,
	posts_per_agent_max: number?,
	inject_bytes_max: number?,
	pin_bytes_max: number?,
	tasks_max: number?,
	claim_ttl_secs: number?,
	trusted_keys: { string }?,
	persist_cursor: boolean?,
	nudge_after_calls: number?,
	nudge_every_calls: number?,
	auto_inject: boolean?,
	track_usage: boolean?,
}

type BoardApi = {
	read dir: string,
	read post: (unknown, PostOpts?) -> PostReceipt,
	read read: (ReadOpts?) -> { Message },
	read subscribe: (unknown) -> { string }?,
	read claim: (unknown, unknown, ClaimOpts?) -> ClaimReceipt,
	read release: (unknown, ForceOpts?) -> ReleaseReceipt,
	read claims: () -> { [string]: ActiveClaim },
	read pin: (unknown, unknown, unknown, PinOpts?) -> PinReceipt,
	read pins: (unknown) -> any,
	read task_add: (unknown, unknown, TaskAddOpts?) -> TaskReceipt,
	read task_claim: (unknown, unknown, ClaimOpts?) -> TaskReceipt,
	read task_done: (unknown, unknown, ForceOpts?) -> TaskReceipt,
	read task_ready: () -> { TaskView },
	read tasks: (unknown) -> { TaskView },
	read status: () -> { [string]: any },
}

type BoardHandle = BoardApi & {
	read pin_host: (unknown, unknown, unknown, PinOpts?) -> PinReceipt,
	read usage: () -> UsageTotals,
}

type CheckFn = (string, unknown, number, string, string?, boolean?) -> ()

local DEFAULT_MESSAGES_MAX = 500
local MESSAGES_MAX_CAP = 5000
local DEFAULT_MESSAGE_BYTES_MAX = 4096
local MESSAGE_BYTES_CAP = 32768
local DEFAULT_POSTS_PER_AGENT_MAX = 40
local POSTS_PER_AGENT_CAP = 1000
local DEFAULT_INJECT_BYTES_MAX = 4096
local INJECT_BYTES_CAP = 32768
local DEFAULT_PIN_BYTES_MAX = 8192
local PIN_BYTES_CAP = 65536
local DEFAULT_TASKS_MAX = 100
local TASKS_MAX_CAP = 500
local TASK_BLOCKERS_MAX = 32
local CLAIM_TTL_SECS_CAP = 86400
local DEFAULT_NUDGE_AFTER_CALLS = 6
local DEFAULT_NUDGE_EVERY_CALLS = 6
local NUDGE_CALLS_CAP = 1000
local KEY_BYTES_MAX = 64
local NOTE_BYTES_MAX = 512
local REPLY_ID_BYTES_MAX = 128
local AUTHOR_SLUG_MAX = 32
local RACY_WINDOW_SECS = 2.0
local CAS_RETRIES_MAX = 8

local USAGE = "board.post(text, {topic?, reply_to?, to?}), "
	.. "board.read({since?, topic?, author?, to?, limit?, unread_only?, mark_seen?}), "
	.. "board.subscribe({topic, ...}?), "
	.. "board.claim(key, note?, {force?, ttl_secs?}), board.release(key, {force?}), board.claims(), "
	.. "board.pin(key, value, note?, {expected_rev?, verified?}), board.pins(key?), "
	.. "board.task_add(id, title, {blocked_by?, topic?, note?, ttl_secs?}), "
	.. "board.task_claim(id, note?, {force?, ttl_secs?}), board.task_done(id, result?, {force?}), "
	.. "board.task_ready(), board.tasks(status?), board.status(), board.dir: "
	.. "shared peer message board with CAS claims, dependency tasks, provenance pins, and auto-injected updates."

local bind_counter = 0
local original_runs: { [any]: any } = setmetatable({}, { __mode = "k" })
local original_requests: { [any]: any } = setmetatable({}, { __mode = "k" })

local function load_check(): CheckFn
	local loader: () -> any = assert(host.load(host.extensions._check, "=hx/ext/_check"))
	return loader() :: CheckFn
end

local check = load_check()

local function check_int_range(fname: string, value: unknown, name: string, min_val: number, max_val: number): number
	if type(value) ~= "number" or value ~= value or value % 1 ~= 0 or value < min_val or value > max_val then
		error(("%s: %s must be an integer from %d to %d"):format(fname, name, min_val, max_val), 0)
	end
	return value
end

local function opt_int(raw: { [string]: any }, name: string, default_val: number, min_val: number, max_val: number): number
	local value = raw[name]
	return if value == nil then default_val else check_int_range("board.bind", value, name, min_val, max_val)
end

local function validate_slug(value: unknown, label: string, max_bytes: number): string
	if type(value) ~= "string" then
		error(("board: %s must be a string, not %s"):format(label, type(value)), 0)
	end
	if #value == 0 or #value > max_bytes then
		error(("board: %s length must be 1..%d bytes"):format(label, max_bytes), 0)
	end
	if value == "." or value == ".." or value:find("..", 1, true) or not value:match("^[A-Za-z0-9._-]+$") then
		error(("board: invalid %s %q"):format(label, value), 0)
	end
	return value
end

local function validate_key(value: unknown, label: string?): string
	return validate_slug(value, label or "key", KEY_BYTES_MAX)
end

local function validate_reply_id(value: unknown): string
	return validate_slug(value, "reply_to", REPLY_ID_BYTES_MAX)
end

local function validate_note(fname: string, value: unknown, pos: number): string?
	if value == nil then
		return nil
	end
	check(fname, value, pos, "note", "string", true)
	local note = value :: string
	if #note > NOTE_BYTES_MAX then
		error(("%s: note exceeds %d bytes"):format(fname, NOTE_BYTES_MAX), 0)
	end
	return note
end

local function validate_key_set(fname: string, list: unknown): { [string]: boolean }
	if list == nil then
		return {}
	end
	if type(list) ~= "table" then
		error(("%s: expected a list of keys, not %s"):format(fname, type(list)), 0)
	end
	local out: { [string]: boolean } = {}
	for _, item in list :: { unknown } do
		out[validate_key(item, "key")] = true
	end
	return out
end

local function sanitize_author(name: string): string
	local cleaned = name:gsub("[^A-Za-z0-9_-]", "_"):sub(1, AUTHOR_SLUG_MAX)
	return if #cleaned > 0 then cleaned else "agent"
end

local function normalize_path(base: string, raw: string): string
	local joined = if raw:sub(1, 1) == "/" then raw else base .. "/" .. raw
	local parts: { string } = {}
	for seg in joined:gmatch("[^/]+") do
		if seg == ".." then
			if #parts > 0 then
				table.remove(parts)
			end
		elseif seg ~= "." and seg ~= "" then
			table.insert(parts, seg)
		end
	end
	return if #parts == 0 then "/" else "/" .. table.concat(parts, "/")
end

local function is_beneath(path: string, root: string): boolean
	if root == "/" then
		return path:sub(1, 1) == "/"
	end
	return path == root or path:sub(1, #root + 1) == root .. "/"
end

local function is_json_entry(name: string): boolean
	return name:sub(1, 1) ~= "." and #name > 5 and name:sub(-5) == ".json"
end

local function is_not_found(err: string?): boolean
	return type(err) == "string" and err:find("No such file or directory", 1, true) ~= nil
end

local function list_json_entries(dir: string): { string }
	local entries, err = host.list(dir)
	if not entries then
		if is_not_found(err) then
			return {}
		end
		error(("board: cannot list %s: %s"):format(dir, tostring(err)), 0)
	end
	local out: { string } = {}
	for _, name in entries do
		if is_json_entry(name) then
			table.insert(out, name)
		end
	end
	table.sort(out)
	return out
end

local function read_json_optional(where: string, path: string): { [string]: any }?
	local raw, err = host.read(path)
	if not raw then
		if is_not_found(err) then
			return nil
		end
		error(("%s: cannot read %s: %s"):format(where, path, tostring(err)), 0)
	end
	local decoded, decode_err = json.decode(raw)
	if type(decoded) ~= "table" then
		local detail = if decode_err ~= nil then tostring(decode_err) else "expected JSON object, got " .. type(decoded)
		error(("%s: corrupt JSON in %s: %s"):format(where, path, detail), 0)
	end
	return decoded
end

local function read_versioned_json(where: string, path: string): ({ [string]: any }?, string?)
	local st, st_err = host.stat(path)
	if not st then
		if is_not_found(st_err) then
			return nil, nil
		end
		error(("%s: cannot stat %s: %s"):format(where, path, tostring(st_err)), 0)
	end
	local rec = read_json_optional(where, path)
	if not rec then
		return nil, nil
	end
	return rec, st.revision :: string
end

local function rev_write_opts(revision: string?): WriteOpts
	return if revision ~= nil then { expected_revision = revision } else { create_only = true }
end

local function is_cas_conflict(err: string?): boolean
	return type(err) == "string"
		and (err:find("File exists", 1, true) ~= nil or err:find("revision mismatch", 1, true) ~= nil)
end

local function decode_message(where: string, path: string, rec: { [string]: any }): Message
	if type(rec.id) ~= "string" or type(rec.author) ~= "string" or type(rec.text) ~= "string" then
		error(("%s: invalid message record %s"):format(where, path), 0)
	end
	return {
		id = rec.id,
		author = rec.author,
		to = if type(rec.to) == "string" then rec.to else nil,
		run = if type(rec.run) == "number" then rec.run else 0,
		ts_sec = if type(rec.ts_sec) == "number" then rec.ts_sec else 0,
		topic = if type(rec.topic) == "string" then rec.topic else nil,
		reply_to = if type(rec.reply_to) == "string" then rec.reply_to else nil,
		text = rec.text,
	}
end

local function decode_claim_state(where: string, path: string, rec: { [string]: any }?, now_sec: number): ClaimState
	if not rec then
		return { kind = "empty" }
	end
	if type(rec.owner) ~= "string" then
		if type(rec.released_by) == "string" then
			return { kind = "empty" }
		end
		error(("%s: invalid claim record %s"):format(where, path), 0)
	end
	local ts_sec = if type(rec.ts_sec) == "number" then rec.ts_sec else 0
	local age_secs = math.max(0, now_sec - ts_sec)
	if type(rec.ttl_secs) == "number" and age_secs >= rec.ttl_secs then
		return { kind = "expired", owner = rec.owner, age_secs = age_secs }
	end
	return {
		kind = "active",
		owner = rec.owner,
		note = if type(rec.note) == "string" then rec.note else nil,
		ts_sec = ts_sec,
		age_secs = age_secs,
		ttl_secs = if type(rec.ttl_secs) == "number" then rec.ttl_secs else nil,
	}
end

local function is_for_agent(msg: Message, author: string, topics: TopicFilter): boolean
	if msg.author == author then
		return false
	end
	if msg.to ~= nil then
		return msg.to == author
	end
	if topics.kind == "only" then
		return msg.topic ~= nil and topics.set[msg.topic] == true
	end
	return true
end

local function sanitize_digest_text(text: string): string
	return (text:gsub("\r\n", "\n"):gsub("\r", "\n"):gsub("%[board", "\\[board"):gsub("\n", "\n  "))
end

local function format_message_line(msg: Message): string
	local tag = msg.author
	if msg.to then
		tag ..= " -> @" .. msg.to
	end
	if msg.topic then
		tag ..= "#" .. msg.topic
	end
	if msg.reply_to then
		tag ..= " re:" .. msg.reply_to
	end
	return ("- [%s] (%s) %s"):format(tag, msg.id, sanitize_digest_text(msg.text))
end

local function digest_header(shown: number, total: number, pin_hint: string): string
	if shown == total then
		return ("[board: %d new]"):format(total)
	end
	return ("[board: %d of %d new (%d older omitted; call board.read() for full history%s)]")
		:format(shown, total, total - shown, pin_hint)
end

local function build_pin_hint(pinned_keys: { string }?): string
	if not pinned_keys or #pinned_keys == 0 then
		return ""
	end
	local limit = math.min(#pinned_keys, 6)
	local shown = table.move(pinned_keys, 1, limit, 1, {})
	return "; pins: " .. table.concat(shown, ", ") .. (if #pinned_keys > limit then ", ..." else "")
end

local function format_digest(messages: { Message }, inject_bytes_max: number, pinned_keys: { string }?): string
	local total = #messages
	if total == 0 then
		return ""
	end
	local pin_hint = build_pin_hint(pinned_keys)
	local full_len = #digest_header(total, total, "")
	local reserve = math.max(full_len, #digest_header(1, total, pin_hint))
	local picked: { string } = {}
	local used = 0
	for i = total, 1, -1 do
		local line = format_message_line(messages[i])
		local limit = if i == 1 and #picked == total - 1 then full_len else reserve
		if used + #line + 1 + limit <= inject_bytes_max then
			table.insert(picked, line)
			used += #line + 1
		else
			break
		end
	end
	if #picked == 0 then
		local hdr = digest_header(1, total, pin_hint)
		if #hdr >= inject_bytes_max - 16 then
			hdr = digest_header(1, total, "")
		end
		local line = format_message_line(messages[total])
		local suffix = "... [clipped; call board.read()]"
		local avail = inject_bytes_max - #hdr - 1
		if avail > #suffix then
			return hdr .. "\n" .. line:sub(1, avail - #suffix) .. suffix
		end
		return (hdr .. "\n" .. line):sub(1, inject_bytes_max)
	end
	local lines: { string } = { digest_header(#picked, total, pin_hint) }
	for i = #picked, 1, -1 do
		table.insert(lines, picked[i])
	end
	return table.concat(lines, "\n")
end

local function resolve_session_dir(raw: BindOpts, project_root: string, bind_seq: number): (string, string?)
	local default_root = project_root .. "/.hx/board"
	local sec, nsec = host.wall_time()
	local stamp = ("s-%012d-%09d-%04d"):format(sec, nsec, bind_seq)
	if raw.dir == nil then
		local fresh = if raw.fresh == nil then true else raw.fresh
		return (if fresh then default_root .. "/" .. stamp else default_root), default_root
	end
	if raw.dir == "" then
		error("board.bind: dir must be nonempty", 0)
	end
	local base = normalize_path(project_root, raw.dir)
	local session_dir = if raw.fresh == true then base .. "/" .. stamp else base
	return session_dir, if is_beneath(session_dir, default_root) then default_root else nil
end

local BIND_OPTIONS = {
	dir = "string", fresh = "boolean", messages_max = "any", message_bytes_max = "any", posts_per_agent_max = "any",
	inject_bytes_max = "any", pin_bytes_max = "any", tasks_max = "any", claim_ttl_secs = "any", trusted_keys = "any",
	persist_cursor = "boolean", nudge_after_calls = "any", nudge_every_calls = "any", auto_inject = "boolean",
	track_usage = "boolean",
}
local POST_OPTIONS = { topic = "any", reply_to = "any", to = "any" }
local READ_OPTIONS = {
	since = "any", topic = "any", author = "string", to = "any", limit = "any", unread_only = "boolean", mark_seen = "boolean",
}
local FORCE_OPTIONS = { force = "boolean" }
local CLAIM_OPTIONS = { force = "boolean", ttl_secs = "any" }
local PIN_OPTIONS = { expected_rev = "string", verified = "boolean" }
local TASK_ADD_OPTIONS = { blocked_by = "any", topic = "any", note = "any", ttl_secs = "any" }

local function parse_options(opts: BindOpts?, project_root: string, bind_seq: number): Config
	check_options("board.bind", opts, BIND_OPTIONS)
	local raw: BindOpts = opts or {}
	local session_dir, gitignore_root = resolve_session_dir(raw, project_root, bind_seq)
	local raw_map = raw :: { [string]: any }
	return {
		session_dir = session_dir,
		msgs_dir = session_dir .. "/msgs",
		claims_dir = session_dir .. "/claims",
		pins_dir = session_dir .. "/pins",
		tasks_dir = session_dir .. "/tasks",
		cursors_dir = session_dir .. "/cursors",
		usage_dir = session_dir .. "/usage",
		project_root = project_root,
		default_gitignore_root = gitignore_root,
		inside_project = is_beneath(session_dir, project_root),
		messages_max = opt_int(raw_map, "messages_max", DEFAULT_MESSAGES_MAX, 1, MESSAGES_MAX_CAP),
		message_bytes_max = opt_int(raw_map, "message_bytes_max", DEFAULT_MESSAGE_BYTES_MAX, 1, MESSAGE_BYTES_CAP),
		posts_per_agent_max = opt_int(raw_map, "posts_per_agent_max", DEFAULT_POSTS_PER_AGENT_MAX, 1, POSTS_PER_AGENT_CAP),
		inject_bytes_max = opt_int(raw_map, "inject_bytes_max", DEFAULT_INJECT_BYTES_MAX, 64, INJECT_BYTES_CAP),
		pin_bytes_max = opt_int(raw_map, "pin_bytes_max", DEFAULT_PIN_BYTES_MAX, 1, PIN_BYTES_CAP),
		tasks_max = opt_int(raw_map, "tasks_max", DEFAULT_TASKS_MAX, 1, TASKS_MAX_CAP),
		claim_ttl_secs = if raw.claim_ttl_secs == nil
			then nil
			else check_int_range("board.bind", raw.claim_ttl_secs, "claim_ttl_secs", 1, CLAIM_TTL_SECS_CAP),
		trusted_keys = validate_key_set("board.bind", raw.trusted_keys),
		persist_cursor = raw.persist_cursor == true,
		nudge_after_calls = opt_int(raw_map, "nudge_after_calls", DEFAULT_NUDGE_AFTER_CALLS, 0, NUDGE_CALLS_CAP),
		nudge_every_calls = opt_int(raw_map, "nudge_every_calls", DEFAULT_NUDGE_EVERY_CALLS, 1, NUDGE_CALLS_CAP),
		auto_inject = if raw.auto_inject == nil then true else raw.auto_inject,
		track_usage = if raw.track_usage == nil then true else raw.track_usage,
	}
end

local function current_actor(M: any): Actor
	if type(M.agent_identity) == "function" then
		local getter: () -> Identity? = M.agent_identity
		local id = getter()
		if id ~= nil then
			return {
				author = id.name,
				run = id.run,
				is_lead = false,
				isolated = id.isolated,
				owner_key = "worker:" .. id.name .. ":" .. tostring(id.run),
			}
		end
	end
	return { author = "lead", run = 0, is_lead = true, isolated = false, owner_key = "lead" }
end

local function require_actor(ctx: BoardContext): Actor
	local actor = current_actor(ctx.loop)
	if actor.isolated and ctx.cfg.inside_project then
		error(
			"board: isolated worker cannot access project-local board ("
				.. ctx.cfg.session_dir
				.. "); use a shared worker or bind board to an external --rw dir",
			0
		)
	end
	return actor
end

local function get_agent_state(ctx: BoardContext, owner_key: string): AgentState
	local existing = ctx.states[owner_key]
	if existing then
		return existing
	end
	local cursor: CursorState = if ctx.cfg.persist_cursor then { kind = "pending" } else { kind = "off" }
	local usage_state: UsageState = if ctx.cfg.track_usage then { kind = "pending" } else { kind = "off" }
	local fresh: AgentState = {
		seen = {},
		post_count = 0,
		lua_calls = 0,
		local_seq = 0,
		dir_cache = { kind = "scan" },
		topics = { kind = "all" },
		cursor = cursor,
		usage = usage_state,
	}
	ctx.states[owner_key] = fresh
	return fresh
end

local function ensure_gitignore(ctx: BoardContext)
	if ctx.gitignore.kind ~= "pending" then
		return
	end
	local path = ctx.gitignore.root .. "/.gitignore"
	local st, st_err = host.stat(path)
	if st then
		ctx.gitignore = { kind = "ready" :: "ready" }
		return
	end
	if not is_not_found(st_err) then
		error(("board: cannot stat %s: %s"):format(path, tostring(st_err)), 0)
	end
	local wrote, write_err = host.write(path, "*\n")
	if not wrote then
		error(("board: cannot write %s: %s"):format(path, tostring(write_err)), 0)
	end
	ctx.gitignore = { kind = "ready" :: "ready" }
end

local function write_record_cas(
	ctx: BoardContext,
	path: string,
	payload: { [string]: any },
	max_bytes: number?,
	write_opts: WriteOpts?
): (number, boolean, string?)
	local ok_enc, encoded = pcall(json.encode, payload)
	if not ok_enc or type(encoded) ~= "string" then
		error("board: cannot encode value as JSON: " .. tostring(encoded), 0)
	end
	if max_bytes and #encoded > max_bytes then
		error(("board: encoded payload is %d bytes (limit %d)"):format(#encoded, max_bytes), 0)
	end
	ensure_gitignore(ctx)
	local writer: (string, string, WriteOpts?) -> (boolean?, string?) = host.write
	local ok_w, err_w = writer(path, encoded, write_opts)
	if not ok_w then
		if write_opts and is_cas_conflict(err_w) then
			return 0, false, err_w
		end
		error("board: write failed: " .. tostring(err_w), 0)
	end
	return #encoded, true, nil
end

local function write_record(ctx: BoardContext, path: string, payload: { [string]: any }, max_bytes: number?): number
	local bytes = write_record_cas(ctx, path, payload, max_bytes, nil)
	return bytes
end

local function load_cursor_once(ctx: BoardContext, state: AgentState, actor: Actor)
	if state.cursor.kind ~= "pending" then
		return
	end
	local path = ctx.cfg.cursors_dir .. "/" .. sanitize_author(actor.owner_key) .. ".json"
	local rec = read_json_optional("board.cursor", path)
	state.cursor = { kind = "loaded" :: "loaded" }
	if not rec then
		return
	end
	if type(rec.seen) ~= "table" then
		error(("board.cursor: invalid cursor record %s"):format(path), 0)
	end
	for _, name in rec.seen :: { unknown } do
		if type(name) == "string" then
			state.seen[name] = true
		end
	end
end

local function save_cursor(ctx: BoardContext, state: AgentState, actor: Actor)
	if state.cursor.kind == "off" then
		return
	end
	local names: { string } = {}
	for name in state.seen do
		table.insert(names, name)
	end
	table.sort(names)
	local start_idx = if #names > ctx.cfg.messages_max then #names - ctx.cfg.messages_max + 1 else 1
	local capped = table.move(names, start_idx, #names, 1, {})
	local path = ctx.cfg.cursors_dir .. "/" .. sanitize_author(actor.owner_key) .. ".json"
	write_record(ctx, path, { v = 1, seen = capped }, nil)
end

local function collect_unseen(ctx: BoardContext, state: AgentState, actor: Actor): { Message }
	load_cursor_once(ctx, state, actor)
	local st, st_err = host.stat(ctx.cfg.msgs_dir)
	if not st then
		if is_not_found(st_err) then
			return {}
		end
		error(("board: cannot stat %s: %s"):format(ctx.cfg.msgs_dir, tostring(st_err)), 0)
	end
	if state.dir_cache.kind == "clean" and state.dir_cache.revision == st.revision then
		return {}
	end
	local sec, nsec = host.wall_time()
	local scan_time = sec + nsec * 1e-9
	local unseen: { Message } = {}
	local marked = false
	for _, name in list_json_entries(ctx.cfg.msgs_dir) do
		if not state.seen[name] then
			local path = ctx.cfg.msgs_dir .. "/" .. name
			local rec = read_json_optional("board", path)
			if rec then
				local msg = decode_message("board", path, rec)
				state.seen[name] = true
				marked = true
				if is_for_agent(msg, actor.author, state.topics) then
					table.insert(unseen, msg)
				end
			end
		end
	end
	if marked then
		save_cursor(ctx, state, actor)
	end
	local clean = type(st.mtime) == "number" and (scan_time - st.mtime) > RACY_WINDOW_SECS
	state.dir_cache = if clean then { kind = "clean", revision = st.revision } else { kind = "scan" }
	return unseen
end

local function parse_post_opts(opts: PostOpts?, my_author: string): (string?, string?, string?)
	if opts == nil then
		return nil, nil, nil
	end
	check("board.post", opts, 2, "options", "table", true)
	check_options("board.post", opts, POST_OPTIONS)
	local topic = if opts.topic ~= nil then validate_key(opts.topic, "topic") else nil
	local reply_to = if opts.reply_to ~= nil then validate_reply_id(opts.reply_to) else nil
	local target: string? = nil
	if opts.to ~= nil then
		target = validate_key(opts.to, "to")
		if target == my_author then
			error("board.post: cannot target yourself", 0)
		end
	end
	return topic, reply_to, target
end

local function board_post(ctx: BoardContext, text: unknown, opts: PostOpts?): PostReceipt
	local actor = require_actor(ctx)
	check("board.post", text, 1, "text", "string", false)
	local body = text :: string
	if not body:find("%S") or #body > ctx.cfg.message_bytes_max then
		error(("board.post: text must be nonempty and <= %d bytes"):format(ctx.cfg.message_bytes_max), 0)
	end
	local topic, reply_to, target = parse_post_opts(opts, actor.author)
	local state = get_agent_state(ctx, actor.owner_key)
	load_cursor_once(ctx, state, actor)
	if state.post_count >= ctx.cfg.posts_per_agent_max then
		error(("board.post: agent post limit reached (%d)"):format(ctx.cfg.posts_per_agent_max), 0)
	end
	if #list_json_entries(ctx.cfg.msgs_dir) >= ctx.cfg.messages_max then
		error(("board.post: board message limit reached (%d)"):format(ctx.cfg.messages_max), 0)
	end
	local sec, nsec = host.wall_time()
	local next_seq = state.local_seq + 1
	local id = ("%012d-%09d-%s-%04d-%04d"):format(sec, nsec, sanitize_author(actor.author), actor.run, next_seq)
	local filename = id .. ".json"
	write_record(ctx, ctx.cfg.msgs_dir .. "/" .. filename, {
		v = 1, id = id, seq = next_seq, author = actor.author, to = target,
		run = actor.run, ts_sec = sec, ts_nsec = nsec, topic = topic, reply_to = reply_to, text = body,
	}, nil)
	state.local_seq = next_seq
	state.post_count += 1
	state.seen[filename] = true
	save_cursor(ctx, state, actor)
	return table.freeze({ id = id, author = actor.author, to = target, topic = topic, reply_to = reply_to, bytes = #body })
end

local function parse_read_opts(cfg: Config, opts: ReadOpts?): (string?, string?, string?, string?, number?, boolean, boolean)
	if opts == nil then
		return nil, nil, nil, nil, nil, false, true
	end
	check("board.read", opts, 1, "options", "table", true)
	check_options("board.read", opts, READ_OPTIONS)
	local since = if opts.since ~= nil then validate_reply_id(opts.since) else nil
	local topic = if opts.topic ~= nil then validate_key(opts.topic, "topic") else nil
	local to = if opts.to ~= nil then validate_key(opts.to, "to") else nil
	local limit = if opts.limit ~= nil then check_int_range("board.read", opts.limit, "limit", 1, cfg.messages_max) else nil
	return since, topic, opts.author, to, limit, opts.unread_only == true, opts.mark_seen ~= false
end

local function board_read(ctx: BoardContext, opts: ReadOpts?): { Message }
	local actor = require_actor(ctx)
	local since, topic, author, to, limit, unread_only, mark_seen = parse_read_opts(ctx.cfg, opts)
	local state = get_agent_state(ctx, actor.owner_key)
	load_cursor_once(ctx, state, actor)
	local matched: { MessagePair } = {}
	for _, name in list_json_entries(ctx.cfg.msgs_dir) do
		local stem = name:sub(1, -6)
		if (not unread_only or not state.seen[name]) and (since == nil or stem > since) then
			local path = ctx.cfg.msgs_dir .. "/" .. name
			local rec = read_json_optional("board.read", path)
			if rec then
				local msg = decode_message("board.read", path, rec)
				if (topic == nil or msg.topic == topic) and (author == nil or msg.author == author) and (to == nil or msg.to == to) then
					table.insert(matched, { filename = name, msg = msg })
				end
			end
		end
	end
	local start_idx = if limit and #matched > limit then #matched - limit + 1 else 1
	local out: { Message } = {}
	local marked = false
	for i = start_idx, #matched do
		if mark_seen and not state.seen[matched[i].filename] then
			state.seen[matched[i].filename] = true
			marked = true
		end
		table.insert(out, matched[i].msg)
	end
	if marked then
		save_cursor(ctx, state, actor)
	end
	return out
end

local function board_subscribe(ctx: BoardContext, topics_raw: unknown): { string }?
	local actor = require_actor(ctx)
	local state = get_agent_state(ctx, actor.owner_key)
	if topics_raw == nil then
		state.topics = { kind = "all" }
		return nil
	end
	local set = validate_key_set("board.subscribe", topics_raw)
	local list: { string } = {}
	for topic in set do
		table.insert(list, topic)
	end
	table.sort(list)
	if #list == 0 then
		state.topics = { kind = "all" }
		return nil
	end
	state.topics = { kind = "only", set = set }
	return list
end

local function parse_force_opt(fname: string, opts: ForceOpts?, pos: number, kinds: { [string]: string }): boolean
	if opts == nil then
		return false
	end
	check(fname, opts, pos, "options", "table", true)
	check_options(fname, opts, kinds)
	return opts.force == true
end

local function parse_claim_opts(fname: string, opts: ClaimOpts?, default_ttl: number?): (boolean, number?)
	if opts == nil then
		return false, default_ttl
	end
	local force = parse_force_opt(fname, opts, 3, CLAIM_OPTIONS)
	local ttl = if opts.ttl_secs == nil
		then default_ttl
		else check_int_range(fname, opts.ttl_secs, "ttl_secs", 1, CLAIM_TTL_SECS_CAP)
	return force, ttl
end

local function read_active_claims(claims_dir: string): { [string]: ActiveClaim }
	local now_sec = select(1, host.wall_time())
	local out: { [string]: ActiveClaim } = {}
	for _, name in list_json_entries(claims_dir) do
		local path = claims_dir .. "/" .. name
		local rec = read_json_optional("board.claims", path)
		local state = decode_claim_state("board.claims", path, rec, now_sec)
		if state.kind == "active" and rec then
			local key = if type(rec.key) == "string" then rec.key else name:sub(1, -6)
			out[key] = {
				owner = state.owner,
				note = state.note,
				ts_sec = state.ts_sec,
				age_secs = state.age_secs,
				ttl_secs = state.ttl_secs,
			}
		end
	end
	return out
end

local function board_claim(ctx: BoardContext, key_raw: unknown, note_raw: unknown, opts: ClaimOpts?): ClaimReceipt
	local actor = require_actor(ctx)
	local key = validate_key(key_raw, "key")
	local note = validate_note("board.claim", note_raw, 2)
	local force, ttl_secs = parse_claim_opts("board.claim", opts, ctx.cfg.claim_ttl_secs)
	local path = ctx.cfg.claims_dir .. "/" .. key .. ".json"
	for _ = 1, CAS_RETRIES_MAX do
		local rec, rev = read_versioned_json("board.claim", path)
		local sec, nsec = host.wall_time()
		local claim = decode_claim_state("board.claim", path, rec, sec)
		if claim.kind == "active" and claim.owner ~= actor.author and not force then
			return table.freeze({ ok = false, key = key, owner = claim.owner, note = claim.note })
		end
		local replaced = if claim.kind == "empty" then nil else claim.owner
		local _, wrote = write_record_cas(ctx, path, {
			v = 1, key = key, owner = actor.author, run = actor.run,
			note = note, ts_sec = sec, ts_nsec = nsec, ttl_secs = ttl_secs,
		}, nil, rev_write_opts(rev))
		if wrote then
			return table.freeze({
				ok = true, key = key, owner = actor.author,
				note = note, replaced = replaced, ttl_secs = ttl_secs,
			})
		end
	end
	error(("board.claim: contention limit exceeded for %q"):format(key), 0)
end

local function board_release(ctx: BoardContext, key_raw: unknown, opts: ForceOpts?): ReleaseReceipt
	local actor = require_actor(ctx)
	local key = validate_key(key_raw, "key")
	local force = parse_force_opt("board.release", opts, 2, FORCE_OPTIONS)
	local path = ctx.cfg.claims_dir .. "/" .. key .. ".json"
	for _ = 1, CAS_RETRIES_MAX do
		local rec, rev = read_versioned_json("board.release", path)
		local sec, nsec = host.wall_time()
		local claim = decode_claim_state("board.release", path, rec, sec)
		if rev == nil or claim.kind ~= "active" then
			return table.freeze({ ok = true, key = key, reason = "not_claimed" })
		end
		if claim.owner ~= actor.author and not actor.is_lead and not force then
			return table.freeze({ ok = false, key = key, owner = claim.owner, reason = "owned_by_other" })
		end
		local _, wrote = write_record_cas(
			ctx, path, { v = 1, key = key, released_by = actor.author, ts_sec = sec, ts_nsec = nsec },
			nil, rev_write_opts(rev)
		)
		if wrote then
			return table.freeze({ ok = true, key = key })
		end
	end
	error(("board.release: contention limit exceeded for %q"):format(key), 0)
end

local function decode_pin(where: string, path: string, rec: { [string]: any }, revision: string?): PinEntry
	if rec.value == nil or type(rec.author) ~= "string" then
		error(("%s: invalid pin record %s"):format(where, path), 0)
	end
	local prov: PinProvenance = if rec.provenance == "host"
		then "host"
		elseif rec.provenance == "lead" then "lead"
		else "worker"
	return {
		value = rec.value,
		author = rec.author,
		note = if type(rec.note) == "string" then rec.note else nil,
		ts_sec = if type(rec.ts_sec) == "number" then rec.ts_sec else 0,
		provenance = prov,
		verified = rec.verified == true,
		revision = revision,
	}
end

local function read_all_pins(pins_dir: string): ({ [string]: PinEntry }, { string })
	local out: { [string]: PinEntry } = {}
	local keys: { string } = {}
	for _, name in list_json_entries(pins_dir) do
		local path = pins_dir .. "/" .. name
		local rec, rev = read_versioned_json("board.pins", path)
		if rec then
			local entry = decode_pin("board.pins", path, rec, rev)
			local key = if type(rec.key) == "string" then rec.key else name:sub(1, -6)
			out[key] = entry
			table.insert(keys, key)
		end
	end
	table.sort(keys)
	return out, keys
end

local function parse_pin_opts(opts: PinOpts?): (string?, boolean?)
	if opts == nil then
		return nil, nil
	end
	check("board.pin", opts, 4, "options", "table", true)
	check_options("board.pin", opts, PIN_OPTIONS)
	return opts.expected_rev, opts.verified
end

local function write_pin(
	ctx: BoardContext,
	author: string,
	run: number,
	provenance: PinProvenance,
	key_raw: unknown,
	value: unknown,
	note_raw: unknown,
	opts: PinOpts?
): PinReceipt
	local key = validate_key(key_raw, "key")
	if value == nil then
		error("board.pin: argument 2 (value) must not be nil", 0)
	end
	local note = validate_note("board.pin", note_raw, 3)
	local expected_rev, verified_opt = parse_pin_opts(opts)
	local path = ctx.cfg.pins_dir .. "/" .. key .. ".json"
	local write_opts: WriteOpts? = if expected_rev ~= nil then { expected_revision = expected_rev } else nil
	if provenance == "worker" then
		if ctx.cfg.trusted_keys[key] then
			error(("board.pin: key %q is restricted to lead or host"):format(key), 0)
		end
		local rec, rev = read_versioned_json("board.pin", path)
		if rec then
			local existing = decode_pin("board.pin", path, rec, rev)
			if existing.verified or existing.provenance == "host" then
				error(("board.pin: key %q is protected (verified or host-pinned)"):format(key), 0)
			end
		end
		if write_opts == nil then
			write_opts = rev_write_opts(rev)
		end
	end
	local verified = if provenance == "host"
		then verified_opt ~= false
		elseif provenance == "lead" then verified_opt == true
		else false
	local sec, nsec = host.wall_time()
	local bytes, wrote, err = write_record_cas(ctx, path, {
		v = 1, key = key, author = author, run = run, value = value, note = note,
		provenance = provenance, verified = verified, ts_sec = sec, ts_nsec = nsec,
	}, ctx.cfg.pin_bytes_max, write_opts)
	if not wrote then
		error(("board.pin: conflict on %q (%s)"):format(key, tostring(err)), 0)
	end
	local st, st_err = host.stat(path)
	if not st then
		error(("board.pin: %q was written, but its revision could not be read: %s"):format(key, tostring(st_err)), 0)
	end
	return table.freeze({
		key = key, author = author, bytes = bytes, provenance = provenance,
		verified = verified, revision = st.revision :: string,
	})
end

local function board_pins(ctx: BoardContext, key_raw: unknown): any
	require_actor(ctx)
	if key_raw == nil then
		local out = read_all_pins(ctx.cfg.pins_dir)
		return out
	end
	local key = validate_key(key_raw, "key")
	local path = ctx.cfg.pins_dir .. "/" .. key .. ".json"
	local rec, rev = read_versioned_json("board.pins", path)
	if not rec then
		return nil
	end
	local entry = decode_pin("board.pins", path, rec, rev)
	return {
		key = key, value = entry.value, author = entry.author, note = entry.note,
		ts_sec = entry.ts_sec, provenance = entry.provenance, verified = entry.verified,
		revision = entry.revision,
	}
end

local function decode_task(where: string, path: string, rec: { [string]: any }): TaskRecord
	if type(rec.id) ~= "string" or type(rec.title) ~= "string" then
		error(("%s: invalid task record %s"):format(where, path), 0)
	end
	local status: TaskStatus = if rec.status == "claimed" then "claimed" elseif rec.status == "done" then "done" else "pending"
	local blockers: { string } = {}
	if type(rec.blocked_by) == "table" then
		for _, item in rec.blocked_by :: { unknown } do
			if type(item) == "string" then
				table.insert(blockers, item)
			end
		end
	end
	return {
		id = rec.id, title = rec.title, status = status,
		topic = if type(rec.topic) == "string" then rec.topic else nil,
		note = if type(rec.note) == "string" then rec.note else nil,
		blocked_by = blockers,
		created_by = if type(rec.created_by) == "string" then rec.created_by else "lead",
		created_ts_sec = if type(rec.created_ts_sec) == "number" then rec.created_ts_sec else 0,
		owner = if type(rec.owner) == "string" then rec.owner else nil,
		owner_run = if type(rec.owner_run) == "number" then rec.owner_run else nil,
		claimed_ts_sec = if type(rec.claimed_ts_sec) == "number" then rec.claimed_ts_sec else nil,
		ttl_secs = if type(rec.ttl_secs) == "number" then rec.ttl_secs else nil,
		completed_by = if type(rec.completed_by) == "string" then rec.completed_by else nil,
		result = if type(rec.result) == "string" then rec.result else nil,
		completed_ts_sec = if type(rec.completed_ts_sec) == "number" then rec.completed_ts_sec else nil,
	}
end

local function read_all_tasks(tasks_dir: string): { [string]: TaskRecord }
	local out: { [string]: TaskRecord } = {}
	for _, name in list_json_entries(tasks_dir) do
		local path = tasks_dir .. "/" .. name
		local rec = read_json_optional("board.tasks", path)
		if rec then
			local task = decode_task("board.tasks", path, rec)
			out[task.id] = task
		end
	end
	return out
end

local function task_claim_state(task: TaskRecord, now_sec: number): ClaimState
	if task.status ~= "claimed" then
		return { kind = "empty" }
	end
	return decode_claim_state(
		"board.tasks",
		task.id,
		{ owner = task.owner, ts_sec = task.claimed_ts_sec, ttl_secs = task.ttl_secs },
		now_sec
	)
end

local function open_blockers(task: TaskRecord, all_tasks: { [string]: TaskRecord }): { string }
	local open: { string } = {}
	for _, dep in task.blocked_by do
		local dep_task = all_tasks[dep]
		if not dep_task or dep_task.status ~= "done" then
			table.insert(open, dep)
		end
	end
	return open
end

local function make_task_view(task: TaskRecord, all_tasks: { [string]: TaskRecord }, now_sec: number): TaskView
	local claim = task_claim_state(task, now_sec)
	local effective: TaskStatus = if task.status == "claimed" and claim.kind ~= "active" then "pending" else task.status
	return {
		id = task.id, title = task.title, status = effective, topic = task.topic, note = task.note,
		blocked_by = task.blocked_by, blocked_by_open = open_blockers(task, all_tasks),
		created_by = task.created_by,
		owner = if claim.kind == "active" then claim.owner else nil,
		age_secs = if claim.kind == "active" then claim.age_secs else nil,
		ttl_secs = task.ttl_secs, completed_by = task.completed_by, result = task.result,
	}
end

local function validate_blockers(task_id: string, raw_blockers: unknown): { string }
	if raw_blockers == nil then
		return {}
	end
	if type(raw_blockers) ~= "table" then
		error("board.task_add: blocked_by must be a list of task ids", 0)
	end
	local seen: { [string]: boolean } = {}
	local out: { string } = {}
	for _, item in raw_blockers :: { unknown } do
		local dep = validate_key(item, "blocked_by")
		if dep == task_id then
			error(("board.task_add: task %q cannot block itself"):format(task_id), 0)
		end
		if not seen[dep] then
			seen[dep] = true
			table.insert(out, dep)
		end
	end
	if #out > TASK_BLOCKERS_MAX then
		error(("board.task_add: blocked_by exceeds %d entries"):format(TASK_BLOCKERS_MAX), 0)
	end
	table.sort(out)
	return out
end

local function board_task_add(ctx: BoardContext, id_raw: unknown, title_raw: unknown, opts: TaskAddOpts?): TaskReceipt
	local actor = require_actor(ctx)
	local id = validate_key(id_raw, "id")
	check("board.task_add", title_raw, 2, "title", "string", false)
	local title = title_raw :: string
	if not title:find("%S") or #title > NOTE_BYTES_MAX then
		error(("board.task_add: title must be nonempty and <= %d bytes"):format(NOTE_BYTES_MAX), 0)
	end
	local blockers: { string } = {}
	local topic: string? = nil
	local note: string? = nil
	local ttl_secs: number? = ctx.cfg.claim_ttl_secs
	if opts ~= nil then
		check("board.task_add", opts, 3, "options", "table", true)
		check_options("board.task_add", opts, TASK_ADD_OPTIONS)
		blockers = validate_blockers(id, opts.blocked_by)
		topic = if opts.topic ~= nil then validate_key(opts.topic, "topic") else nil
		note = validate_note("board.task_add", opts.note, 3)
		if opts.ttl_secs ~= nil then
			ttl_secs = check_int_range("board.task_add", opts.ttl_secs, "ttl_secs", 1, CLAIM_TTL_SECS_CAP)
		end
	end
	if #list_json_entries(ctx.cfg.tasks_dir) >= ctx.cfg.tasks_max then
		error(("board.task_add: task limit reached (%d)"):format(ctx.cfg.tasks_max), 0)
	end
	local sec = select(1, host.wall_time())
	local _, wrote = write_record_cas(ctx, ctx.cfg.tasks_dir .. "/" .. id .. ".json", {
		v = 1, id = id, title = title, status = "pending", topic = topic, note = note,
		blocked_by = blockers, created_by = actor.author, created_ts_sec = sec, ttl_secs = ttl_secs,
	}, nil, rev_write_opts(nil))
	if not wrote then
		return table.freeze({ ok = false, id = id, reason = "already_exists" })
	end
	return table.freeze({ ok = true, id = id, status = "pending" :: TaskStatus })
end

local function board_task_claim(ctx: BoardContext, id_raw: unknown, note_raw: unknown, opts: ClaimOpts?): TaskReceipt
	local actor = require_actor(ctx)
	local id = validate_key(id_raw, "id")
	local note = validate_note("board.task_claim", note_raw, 2)
	local force, ttl_override = parse_claim_opts("board.task_claim", opts, nil)
	local path = ctx.cfg.tasks_dir .. "/" .. id .. ".json"
	for _ = 1, CAS_RETRIES_MAX do
		local rec, rev = read_versioned_json("board.task_claim", path)
		if not rec or not rev then
			return table.freeze({ ok = false, id = id, reason = "not_found" })
		end
		local task = decode_task("board.task_claim", path, rec)
		if task.status == "done" then
			return table.freeze({ ok = false, id = id, reason = "already_done" })
		end
		local blocked = open_blockers(task, read_all_tasks(ctx.cfg.tasks_dir))
		if #blocked > 0 and not force then
			return table.freeze({ ok = false, id = id, reason = "blocked", blocked_by = blocked })
		end
		local sec = select(1, host.wall_time())
		local claim = task_claim_state(task, sec)
		if claim.kind == "active" and claim.owner ~= actor.author and not force then
			return table.freeze({ ok = false, id = id, reason = "claimed", owner = claim.owner })
		end
		local replaced = if claim.kind == "empty" then nil else claim.owner
		local ttl = if ttl_override ~= nil then ttl_override else task.ttl_secs
		local _, wrote = write_record_cas(ctx, path, {
			v = 1, id = task.id, title = task.title, status = "claimed", topic = task.topic,
			note = if note ~= nil then note else task.note, blocked_by = task.blocked_by,
			created_by = task.created_by, created_ts_sec = task.created_ts_sec,
			owner = actor.author, owner_run = actor.run, claimed_ts_sec = sec, ttl_secs = ttl,
		}, nil, rev_write_opts(rev))
		if wrote then
			return table.freeze({
				ok = true, id = id, status = "claimed" :: TaskStatus,
				owner = actor.author, replaced = replaced, ttl_secs = ttl,
			})
		end
	end
	error(("board.task_claim: contention limit exceeded for %q"):format(id), 0)
end

local function board_task_done(ctx: BoardContext, id_raw: unknown, result_raw: unknown, opts: ForceOpts?): TaskReceipt
	local actor = require_actor(ctx)
	local id = validate_key(id_raw, "id")
	local result = validate_note("board.task_done", result_raw, 2)
	local force = parse_force_opt("board.task_done", opts, 3, FORCE_OPTIONS)
	local path = ctx.cfg.tasks_dir .. "/" .. id .. ".json"
	for _ = 1, CAS_RETRIES_MAX do
		local rec, rev = read_versioned_json("board.task_done", path)
		if not rec or not rev then
			return table.freeze({ ok = false, id = id, reason = "not_found" })
		end
		local task = decode_task("board.task_done", path, rec)
		if task.status == "done" then
			return table.freeze({ ok = true, id = id, reason = "already_done" })
		end
		local sec = select(1, host.wall_time())
		local claim = task_claim_state(task, sec)
		if claim.kind == "active" and claim.owner ~= actor.author and not actor.is_lead and not force then
			return table.freeze({ ok = false, id = id, reason = "owned_by_other", owner = claim.owner })
		end
		local _, wrote = write_record_cas(ctx, path, {
			v = 1, id = task.id, title = task.title, status = "done", topic = task.topic,
			note = task.note, blocked_by = task.blocked_by,
			created_by = task.created_by, created_ts_sec = task.created_ts_sec,
			owner = task.owner, owner_run = task.owner_run, claimed_ts_sec = task.claimed_ts_sec,
			ttl_secs = task.ttl_secs, completed_by = actor.author, result = result, completed_ts_sec = sec,
		}, nil, rev_write_opts(rev))
		if wrote then
			return table.freeze({ ok = true, id = id, status = "done" :: TaskStatus })
		end
	end
	error(("board.task_done: contention limit exceeded for %q"):format(id), 0)
end

local function list_task_views(ctx: BoardContext, filter_status: TaskStatus?, ready_only: boolean): { TaskView }
	local now_sec = select(1, host.wall_time())
	local all_tasks = read_all_tasks(ctx.cfg.tasks_dir)
	local ids: { string } = {}
	for id in all_tasks do
		table.insert(ids, id)
	end
	table.sort(ids)
	local out: { TaskView } = {}
	for _, id in ids do
		local view = make_task_view(all_tasks[id], all_tasks, now_sec)
		if ready_only then
			if view.status == "pending" and #view.blocked_by_open == 0 then
				table.insert(out, view)
			end
		elseif filter_status == nil or view.status == filter_status then
			table.insert(out, view)
		end
	end
	return out
end

local function board_tasks(ctx: BoardContext, status_raw: unknown): { TaskView }
	require_actor(ctx)
	local filter_status: TaskStatus? = nil
	if status_raw ~= nil then
		if status_raw == "pending" or status_raw == "claimed" or status_raw == "done" then
			filter_status = status_raw
		else
			error("board.tasks: status must be 'pending', 'claimed', or 'done'", 0)
		end
	end
	return list_task_views(ctx, filter_status, false)
end

local function board_status(ctx: BoardContext): { [string]: any }
	local actor = require_actor(ctx)
	local state = get_agent_state(ctx, actor.owner_key)
	load_cursor_once(ctx, state, actor)
	local authors: { [string]: number } = {}
	local message_count = 0
	local unseen_count = 0
	for _, name in list_json_entries(ctx.cfg.msgs_dir) do
		local path = ctx.cfg.msgs_dir .. "/" .. name
		local rec = read_json_optional("board.status", path)
		if rec then
			local msg = decode_message("board.status", path, rec)
			message_count += 1
			authors[msg.author] = (authors[msg.author] or 0) + 1
			if not state.seen[name] and is_for_agent(msg, actor.author, state.topics) then
				unseen_count += 1
			end
		end
	end
	local _, pinned_keys = read_all_pins(ctx.cfg.pins_dir)
	local views = list_task_views(ctx, nil, false)
	local t_pending, t_claimed, t_done, t_ready = 0, 0, 0, 0
	for _, view in views do
		if view.status == "pending" then
			t_pending += 1
			if #view.blocked_by_open == 0 then
				t_ready += 1
			end
		elseif view.status == "claimed" then
			t_claimed += 1
		else
			t_done += 1
		end
	end
	return {
		dir = ctx.cfg.session_dir,
		me = actor.author,
		messages = message_count,
		unseen = unseen_count,
		my_posts = state.post_count,
		posts_per_agent_max = ctx.cfg.posts_per_agent_max,
		messages_max = ctx.cfg.messages_max,
		authors = authors,
		claims = read_active_claims(ctx.cfg.claims_dir),
		pinned_keys = pinned_keys,
		tasks = { total = #views, pending = t_pending, claimed = t_claimed, done = t_done, ready = t_ready },
	}
end

local function should_nudge(cfg: Config, actor: Actor, state: AgentState): boolean
	if actor.is_lead or cfg.nudge_after_calls <= 0 or state.post_count > 0 or state.lua_calls < cfg.nudge_after_calls then
		return false
	end
	return (state.lua_calls - cfg.nudge_after_calls) % cfg.nudge_every_calls == 0
end

local function digest_would_truncate(messages: { Message }, inject_bytes_max: number): boolean
	local used = #digest_header(#messages, #messages, "")
	for _, msg in messages do
		used += #format_message_line(msg) + 1
		if used > inject_bytes_max then
			return true
		end
	end
	return false
end

local function wrap_lua_tool(ctx: BoardContext)
	if type(ctx.loop.tools) ~= "table" then
		return
	end
	for _, tool in ctx.loop.tools do
		if type(tool) == "table" and tool.name == "lua" and type(tool.run) == "function" then
			local base_run: ({ [string]: any }) -> (string, boolean, any) = original_runs[tool] or tool.run
			original_runs[tool] = base_run
			tool.run = function(args: { [string]: any }): (string, boolean, any)
				local out, failed, images = base_run(args)
				local actor = current_actor(ctx.loop)
				if (actor.isolated and ctx.cfg.inside_project) or type(out) ~= "string" then
					return out, failed, images
				end
				local state = get_agent_state(ctx, actor.owner_key)
				state.lua_calls += 1
				local extra: { string } = {}
				if ctx.cfg.auto_inject then
					local unseen = collect_unseen(ctx, state, actor)
					if #unseen > 0 then
						local pinned_keys: { string }? = nil
						if digest_would_truncate(unseen, ctx.cfg.inject_bytes_max) then
							local _, keys = read_all_pins(ctx.cfg.pins_dir)
							pinned_keys = keys
						end
						local digest = format_digest(unseen, ctx.cfg.inject_bytes_max, pinned_keys)
						if digest ~= "" then
							table.insert(extra, digest)
						end
					end
				end
				if should_nudge(ctx.cfg, actor, state) then
					table.insert(
						extra,
						("[board nudge] You have made %d tool calls without posting to the board. "
							.. "Share what you found, ruled out, or claimed via board.post(...) or board.pin(...).")
							:format(state.lua_calls)
					)
				end
				return (if #extra > 0 then out .. "\n\n" .. table.concat(extra, "\n\n") else out), failed, images
			end
			return
		end
	end
end

local function empty_usage(): UsageTotals
	return { requests = 0, lead_requests = 0, input = 0, cached = 0, output = 0, thought = 0 }
end

local function decode_usage(where: string, path: string, rec: { [string]: any }): UsageTotals
	local fields = { "requests", "lead_requests", "input", "cached", "output", "thought" }
	for _, key in fields do
		if type(rec[key]) ~= "number" then
			error(("%s: invalid usage record %s"):format(where, path), 0)
		end
	end
	return {
		requests = rec.requests,
		lead_requests = rec.lead_requests,
		input = rec.input,
		cached = rec.cached,
		output = rec.output,
		thought = rec.thought,
	}
end

local function usage_file_path(ctx: BoardContext, actor: Actor): string
	local slug = if actor.is_lead then "lead" else sanitize_author(actor.author) .. "-" .. tostring(math.floor(actor.run))
	return ctx.cfg.usage_dir .. "/" .. slug .. ".json"
end

local function load_usage_once(ctx: BoardContext, state: AgentState, actor: Actor): UsageTotals
	if state.usage.kind == "loaded" then
		return state.usage.totals
	end
	local path = usage_file_path(ctx, actor)
	local rec = read_json_optional("board.usage", path)
	local totals = if rec then decode_usage("board.usage", path, rec) else empty_usage()
	state.usage = { kind = "loaded" :: "loaded", totals = totals }
	return totals
end

local function record_reply_usage(ctx: BoardContext, actor: Actor, reply: any)
	local state = get_agent_state(ctx, actor.owner_key)
	if state.usage.kind == "off" then
		return
	end
	local totals = load_usage_once(ctx, state, actor)
	local u: any = if type(reply) == "table" and type(reply.usage) == "table" then reply.usage else nil
	totals.requests += 1
	if actor.is_lead then
		totals.lead_requests += 1
	end
	if u ~= nil then
		totals.input += tonumber(u.total_input_tokens or u.initial_input_tokens) or 0
		totals.cached += tonumber(u.total_cached_tokens) or 0
		totals.output += tonumber(u.total_output_tokens) or 0
		totals.thought += tonumber(u.total_thought_tokens) or 0
	end
	write_record(ctx, usage_file_path(ctx, actor), totals :: any, nil)
end

local function board_usage(ctx: BoardContext): UsageTotals
	local tot = empty_usage()
	for _, name in list_json_entries(ctx.cfg.usage_dir) do
		local path = ctx.cfg.usage_dir .. "/" .. name
		local rec = read_json_optional("board.usage", path)
		if rec then
			local row = decode_usage("board.usage", path, rec)
			tot.requests += row.requests
			tot.lead_requests += row.lead_requests
			tot.input += row.input
			tot.cached += row.cached
			tot.output += row.output
			tot.thought += row.thought
		end
	end
	return tot
end

local function wrap_request_usage(ctx: BoardContext)
	if type(ctx.loop.request) ~= "function" then
		return
	end
	if not ctx.cfg.track_usage then
		if original_requests[ctx.loop] ~= nil then
			ctx.loop.request = original_requests[ctx.loop]
		end
		return
	end
	local base_request: (...any) -> any = original_requests[ctx.loop] or ctx.loop.request
	original_requests[ctx.loop] = base_request
	ctx.loop.request = function(...: any)
		local actor = current_actor(ctx.loop)
		local reply = base_request(...)
		if not (actor.isolated and ctx.cfg.inside_project) then
			record_reply_usage(ctx, actor, reply)
		end
		return reply
	end
end

local function upsert_function(M: any, api: BoardApi)
	if type(M.functions) ~= "table" then
		return
	end
	local entry = { name = "board", lead = false, usage = USAGE, run = api }
	for i, fn in M.functions do
		if type(fn) == "table" and fn.name == "board" then
			M.functions[i] = entry
			return
		end
	end
	table.insert(M.functions, entry)
end

local function bind(M: any, opts: BindOpts?): BoardHandle
	bind_counter += 1
	local project_root = normalize_path("/", host.cwd :: string)
	local cfg = parse_options(opts, project_root, bind_counter)
	local gitignore: GitignoreState = if cfg.default_gitignore_root
		then { kind = "pending", root = cfg.default_gitignore_root }
		else { kind = "none" }
	local ctx: BoardContext = { loop = M, cfg = cfg, states = {}, gitignore = gitignore }
	local public_tbl = {
		dir = cfg.session_dir,
		post = function(text: unknown, post_opts: PostOpts?)
			return board_post(ctx, text, post_opts)
		end,
		read = function(read_opts: ReadOpts?)
			return board_read(ctx, read_opts)
		end,
		subscribe = function(topics_raw: unknown)
			return board_subscribe(ctx, topics_raw)
		end,
		claim = function(key_raw: unknown, note_raw: unknown, claim_opts: ClaimOpts?)
			return board_claim(ctx, key_raw, note_raw, claim_opts)
		end,
		release = function(key_raw: unknown, release_opts: ForceOpts?)
			return board_release(ctx, key_raw, release_opts)
		end,
		claims = function()
			require_actor(ctx)
			return read_active_claims(ctx.cfg.claims_dir)
		end,
		pin = function(key_raw: unknown, value: unknown, note_raw: unknown, pin_opts: PinOpts?)
			local actor = require_actor(ctx)
			local prov: PinProvenance = if actor.is_lead then "lead" else "worker"
			return write_pin(ctx, actor.author, actor.run, prov, key_raw, value, note_raw, pin_opts)
		end,
		pins = function(key_raw: unknown)
			return board_pins(ctx, key_raw)
		end,
		task_add = function(id_raw: unknown, title_raw: unknown, task_opts: TaskAddOpts?)
			return board_task_add(ctx, id_raw, title_raw, task_opts)
		end,
		task_claim = function(id_raw: unknown, note_raw: unknown, claim_opts: ClaimOpts?)
			return board_task_claim(ctx, id_raw, note_raw, claim_opts)
		end,
		task_done = function(id_raw: unknown, result_raw: unknown, force_opts: ForceOpts?)
			return board_task_done(ctx, id_raw, result_raw, force_opts)
		end,
		task_ready = function()
			require_actor(ctx)
			return list_task_views(ctx, nil, true)
		end,
		tasks = function(status_raw: unknown)
			return board_tasks(ctx, status_raw)
		end,
		status = function()
			return board_status(ctx)
		end,
	}
	local handle_tbl: { [string]: any } = table.clone(public_tbl)
	handle_tbl.pin_host = function(key_raw: unknown, value: unknown, note_raw: unknown, pin_opts: PinOpts?)
		return write_pin(ctx, "host", 0, "host", key_raw, value, note_raw, pin_opts)
	end
	handle_tbl.usage = function(): UsageTotals
		return board_usage(ctx)
	end
	local public_api: BoardApi = table.freeze(public_tbl)
	upsert_function(M, public_api)
	wrap_lua_tool(ctx)
	wrap_request_usage(ctx)
	return table.freeze(handle_tbl) :: any
end

return table.freeze({
	bind = bind,
	validate_key = validate_key,
	format_digest = format_digest,
})
