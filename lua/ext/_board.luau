--!strict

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

type PinEntry = {
	value: any,
	author: string,
	note: string?,
	ts_sec: number,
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
}

type BoardApi = {
	read dir: string,
	read post: (unknown, PostOpts?) -> PostReceipt,
	read read: (ReadOpts?) -> { Message },
	read claim: (unknown, unknown, ClaimOpts?) -> ClaimReceipt,
	read release: (unknown, ForceOpts?) -> ReleaseReceipt,
	read claims: () -> { [string]: ActiveClaim },
	read pin: (unknown, unknown, unknown) -> PinReceipt,
	read pins: (unknown) -> any,
	read status: () -> { [string]: any },
}

type Config = {
	session_dir: string,
	msgs_dir: string,
	claims_dir: string,
	pins_dir: string,
	project_root: string,
	default_gitignore_root: string?,
	inside_project: boolean,
	messages_max: number,
	message_bytes_max: number,
	posts_per_agent_max: number,
	inject_bytes_max: number,
	pin_bytes_max: number,
	claim_ttl_secs: number?,
	nudge_after_calls: number,
	nudge_every_calls: number,
	auto_inject: boolean,
}

type AgentState = {
	seen: { [string]: boolean },
	post_count: number,
	lua_calls: number,
	local_seq: number,
	dir_cache: DirCache,
}

type BoardContext = {
	loop: any,
	cfg: Config,
	states: { [string]: AgentState },
	gitignore: GitignoreState,
}

type PostOpts = {
	topic: string?,
	reply_to: string?,
	to: string?,
}

type ReadOpts = {
	since: string?,
	topic: string?,
	author: string?,
	to: string?,
	limit: number?,
	unread_only: boolean?,
	mark_seen: boolean?,
}

type ClaimOpts = {
	force: boolean?,
	ttl_secs: number?,
}

type ForceOpts = {
	force: boolean?,
}

type BindOpts = {
	dir: string?,
	fresh: boolean?,
	messages_max: number?,
	message_bytes_max: number?,
	posts_per_agent_max: number?,
	inject_bytes_max: number?,
	pin_bytes_max: number?,
	claim_ttl_secs: number?,
	nudge_after_calls: number?,
	nudge_every_calls: number?,
	auto_inject: boolean?,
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
local CLAIM_TTL_SECS_CAP = 86400
local DEFAULT_NUDGE_AFTER_CALLS = 6
local DEFAULT_NUDGE_EVERY_CALLS = 6
local NUDGE_CALLS_CAP = 1000
local KEY_BYTES_MAX = 64
local NOTE_BYTES_MAX = 512
local REPLY_ID_BYTES_MAX = 128
local AUTHOR_SLUG_MAX = 32
local RACY_WINDOW_SECS = 2.0

local USAGE = "board.post(text, {topic?, reply_to?, to?}), "
	.. "board.read({since?, topic?, author?, to?, limit?, unread_only?, mark_seen?}), "
	.. "board.claim(key, note?, {force?, ttl_secs?}), board.release(key, {force?}), board.claims(), "
	.. "board.pin(key, value, note?), board.pins(key?), board.status(), board.dir: "
	.. "shared peer message board with atomic claims, pinned values, and auto-injected updates."

local bind_counter = 0
local original_runs: { [any]: any } = setmetatable({}, { __mode = "k" })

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
	if value == nil then
		return default_val
	end
	return check_int_range("board.bind", value, name, min_val, max_val)
end

local function validate_slug(value: unknown, label: string, max_bytes: number): string
	if type(value) ~= "string" then
		error(("board: %s must be a string, not %s"):format(label, type(value)), 0)
	end
	if #value == 0 or #value > max_bytes then
		error(("board: %s length must be 1..%d bytes"):format(label, max_bytes), 0)
	end
	if value == "." or value == ".." or value:find("..", 1, true) then
		error(("board: invalid %s %q"):format(label, value), 0)
	end
	if not value:match("^[A-Za-z0-9._-]+$") then
		error(("board: %s %q may contain only [A-Za-z0-9._-]"):format(label, value), 0)
	end
	return value
end

local function validate_key(value: unknown, label: string?): string
	return validate_slug(value, label or "key", KEY_BYTES_MAX)
end

local function validate_reply_id(value: unknown): string
	return validate_slug(value, "reply_to", REPLY_ID_BYTES_MAX)
end

local function validate_note(fname: string, value: unknown): string?
	if value == nil then
		return nil
	end
	check(fname, value, 2, "note", "string", true)
	local note = value :: string
	if #note > NOTE_BYTES_MAX then
		error(("%s: note exceeds %d bytes"):format(fname, NOTE_BYTES_MAX), 0)
	end
	return note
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

local function list_json_entries(dir: string): { string }
	local entries = host.list(dir)
	if not entries then
		return {}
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

local function read_json_file(path: string): { [string]: any }?
	local raw = host.read(path)
	if not raw then
		return nil
	end
	local ok, decoded = pcall(json.decode, raw)
	return if ok and type(decoded) == "table" then decoded else nil
end

local function decode_message(rec: { [string]: any }): Message?
	if type(rec.id) ~= "string" or type(rec.author) ~= "string" or type(rec.text) ~= "string" then
		return nil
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

local function decode_claim_state(rec: { [string]: any }?, now_sec: number): ClaimState
	if not rec or type(rec.owner) ~= "string" then
		return { kind = "empty" }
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

local function is_for_agent(msg: Message, author: string): boolean
	return msg.author ~= author and (msg.to == nil or msg.to == author)
end

local function sanitize_digest_text(text: string): string
	local normalized = text:gsub("\r\n", "\n"):gsub("\r", "\n")
	local escaped = normalized:gsub("%[board", "\\[board")
	return (escaped:gsub("\n", "\n  "))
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

local function digest_header(shown: number, total: number): string
	if shown == total then
		return ("[board: %d new]"):format(total)
	end
	return ("[board: %d of %d new (%d older omitted; call board.read() for full history)]")
		:format(shown, total, total - shown)
end

local function clip_single_line(line: string, header: string, inject_bytes_max: number): string
	local suffix = "... [clipped; call board.read()]"
	local available = inject_bytes_max - #header - 1
	if available > #suffix then
		return header .. "\n" .. line:sub(1, available - #suffix) .. suffix
	end
	return (header .. "\n" .. line):sub(1, inject_bytes_max)
end

local function format_digest(messages: { Message }, inject_bytes_max: number): string
	local total = #messages
	if total == 0 then
		return ""
	end
	local reserve = math.max(#digest_header(total, total), #digest_header(1, total))
	local picked: { string } = {}
	local used = 0
	for i = total, 1, -1 do
		local line = format_message_line(messages[i])
		local limit = if i == 1 and #picked == total - 1 then #digest_header(total, total) else reserve
		if used + #line + 1 + limit <= inject_bytes_max then
			table.insert(picked, line)
			used += #line + 1
		else
			break
		end
	end
	if #picked == 0 then
		return clip_single_line(format_message_line(messages[total]), digest_header(1, total), inject_bytes_max)
	end
	local lines: { string } = { digest_header(#picked, total) }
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
	check("board.bind", raw.dir, 1, "dir", "string", true)
	if raw.dir == "" then
		error("board.bind: dir must be nonempty", 0)
	end
	local base = normalize_path(project_root, raw.dir)
	local session_dir = if raw.fresh == true then base .. "/" .. stamp else base
	local gitignore_root = if is_beneath(session_dir, default_root) then default_root else nil
	return session_dir, gitignore_root
end

local function parse_options(opts: BindOpts?, project_root: string, bind_seq: number): Config
	if opts ~= nil and type(opts) ~= "table" then
		error(("board.bind: options must be a table, not %s"):format(type(opts)), 0)
	end
	local raw: BindOpts = opts or {}
	check("board.bind", raw.fresh, 1, "fresh", "boolean", true)
	check("board.bind", raw.auto_inject, 1, "auto_inject", "boolean", true)
	local session_dir, gitignore_root = resolve_session_dir(raw, project_root, bind_seq)
	local raw_map = raw :: { [string]: any }
	return {
		session_dir = session_dir,
		msgs_dir = session_dir .. "/msgs",
		claims_dir = session_dir .. "/claims",
		pins_dir = session_dir .. "/pins",
		project_root = project_root,
		default_gitignore_root = gitignore_root,
		inside_project = is_beneath(session_dir, project_root),
		messages_max = opt_int(raw_map, "messages_max", DEFAULT_MESSAGES_MAX, 1, MESSAGES_MAX_CAP),
		message_bytes_max = opt_int(raw_map, "message_bytes_max", DEFAULT_MESSAGE_BYTES_MAX, 1, MESSAGE_BYTES_CAP),
		posts_per_agent_max = opt_int(raw_map, "posts_per_agent_max", DEFAULT_POSTS_PER_AGENT_MAX, 1, POSTS_PER_AGENT_CAP),
		inject_bytes_max = opt_int(raw_map, "inject_bytes_max", DEFAULT_INJECT_BYTES_MAX, 64, INJECT_BYTES_CAP),
		pin_bytes_max = opt_int(raw_map, "pin_bytes_max", DEFAULT_PIN_BYTES_MAX, 1, PIN_BYTES_CAP),
		claim_ttl_secs = if raw.claim_ttl_secs == nil
			then nil
			else check_int_range("board.bind", raw.claim_ttl_secs, "claim_ttl_secs", 1, CLAIM_TTL_SECS_CAP),
		nudge_after_calls = opt_int(raw_map, "nudge_after_calls", DEFAULT_NUDGE_AFTER_CALLS, 0, NUDGE_CALLS_CAP),
		nudge_every_calls = opt_int(raw_map, "nudge_every_calls", DEFAULT_NUDGE_EVERY_CALLS, 1, NUDGE_CALLS_CAP),
		auto_inject = if raw.auto_inject == nil then true else raw.auto_inject,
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

local function get_agent_state(states: { [string]: AgentState }, owner_key: string): AgentState
	local existing = states[owner_key]
	if existing then
		return existing
	end
	local fresh: AgentState = {
		seen = {},
		post_count = 0,
		lua_calls = 0,
		local_seq = 0,
		dir_cache = { kind = "scan" },
	}
	states[owner_key] = fresh
	return fresh
end

local function ensure_gitignore(ctx: BoardContext)
	if ctx.gitignore.kind ~= "pending" then
		return
	end
	local path = ctx.gitignore.root .. "/.gitignore"
	if host.stat(path) or host.write(path, "*\n") then
		ctx.gitignore = { kind = "ready" :: "ready" }
	end
end

local function write_record(ctx: BoardContext, path: string, payload: { [string]: any }, max_bytes: number?): number
	local ok_enc, encoded = pcall(json.encode, payload)
	if not ok_enc or type(encoded) ~= "string" then
		error("board: cannot encode value as JSON: " .. tostring(encoded), 0)
	end
	if max_bytes and #encoded > max_bytes then
		error(("board: encoded payload is %d bytes (limit %d)"):format(#encoded, max_bytes), 0)
	end
	ensure_gitignore(ctx)
	local ok_w, err_w = host.write(path, encoded)
	if not ok_w then
		error("board: write failed: " .. tostring(err_w), 0)
	end
	return #encoded
end

local function collect_unseen(cfg: Config, state: AgentState, author: string): { Message }
	local st = host.stat(cfg.msgs_dir)
	if not st then
		return {}
	end
	if state.dir_cache.kind == "clean" and state.dir_cache.revision == st.revision then
		return {}
	end
	local sec, nsec = host.wall_time()
	local scan_time = sec + nsec * 1e-9
	local unseen: { Message } = {}
	for _, name in list_json_entries(cfg.msgs_dir) do
		if not state.seen[name] then
			state.seen[name] = true
			local rec = read_json_file(cfg.msgs_dir .. "/" .. name)
			local msg = if rec then decode_message(rec) else nil
			if msg and is_for_agent(msg, author) then
				table.insert(unseen, msg)
			end
		end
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
	if not body:find("%S") then
		error("board.post: text must be nonempty", 0)
	end
	if #body > ctx.cfg.message_bytes_max then
		error(("board.post: text is %d bytes (limit %d)"):format(#body, ctx.cfg.message_bytes_max), 0)
	end
	local topic, reply_to, target = parse_post_opts(opts, actor.author)
	local state = get_agent_state(ctx.states, actor.owner_key)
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
	return table.freeze({ id = id, author = actor.author, to = target, topic = topic, reply_to = reply_to, bytes = #body })
end

local function parse_read_opts(cfg: Config, opts: ReadOpts?): (string?, string?, string?, string?, number?, boolean, boolean)
	if opts == nil then
		return nil, nil, nil, nil, nil, false, true
	end
	check("board.read", opts, 1, "options", "table", true)
	check("board.read", opts.author, 1, "author", "string", true)
	check("board.read", opts.unread_only, 1, "unread_only", "boolean", true)
	check("board.read", opts.mark_seen, 1, "mark_seen", "boolean", true)
	local since = if opts.since ~= nil then validate_reply_id(opts.since) else nil
	local topic = if opts.topic ~= nil then validate_key(opts.topic, "topic") else nil
	local to = if opts.to ~= nil then validate_key(opts.to, "to") else nil
	local limit = if opts.limit ~= nil then check_int_range("board.read", opts.limit, "limit", 1, cfg.messages_max) else nil
	return since, topic, opts.author, to, limit, opts.unread_only == true, opts.mark_seen ~= false
end

local function board_read(ctx: BoardContext, opts: ReadOpts?): { Message }
	local actor = require_actor(ctx)
	local since, topic, author, to, limit, unread_only, mark_seen = parse_read_opts(ctx.cfg, opts)
	local state = get_agent_state(ctx.states, actor.owner_key)
	local matched: { MessagePair } = {}
	for _, name in list_json_entries(ctx.cfg.msgs_dir) do
		local stem = name:sub(1, -6)
		if (not unread_only or not state.seen[name]) and (since == nil or stem > since) then
			local rec = read_json_file(ctx.cfg.msgs_dir .. "/" .. name)
			local msg = if rec then decode_message(rec) else nil
			if msg and (topic == nil or msg.topic == topic) and (author == nil or msg.author == author) and (to == nil or msg.to == to) then
				table.insert(matched, { filename = name, msg = msg })
			end
		end
	end
	local start_idx = if limit and #matched > limit then #matched - limit + 1 else 1
	local out: { Message } = {}
	for i = start_idx, #matched do
		if mark_seen then
			state.seen[matched[i].filename] = true
		end
		table.insert(out, matched[i].msg)
	end
	return out
end

local function parse_force_opt(fname: string, opts: ForceOpts?, pos: number): boolean
	if opts == nil then
		return false
	end
	check(fname, opts, pos, "options", "table", true)
	check(fname, opts.force, pos, "force", "boolean", true)
	return opts.force == true
end

local function parse_claim_opts(opts: ClaimOpts?, default_ttl: number?): (boolean, number?)
	if opts == nil then
		return false, default_ttl
	end
	local force = parse_force_opt("board.claim", opts, 3)
	local ttl = if opts.ttl_secs == nil
		then default_ttl
		else check_int_range("board.claim", opts.ttl_secs, "ttl_secs", 1, CLAIM_TTL_SECS_CAP)
	return force, ttl
end

local function read_active_claims(claims_dir: string): { [string]: ActiveClaim }
	local now_sec = select(1, host.wall_time())
	local out: { [string]: ActiveClaim } = {}
	for _, name in list_json_entries(claims_dir) do
		local rec = read_json_file(claims_dir .. "/" .. name)
		local state = decode_claim_state(rec, now_sec)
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
	local note = validate_note("board.claim", note_raw)
	local force, ttl_secs = parse_claim_opts(opts, ctx.cfg.claim_ttl_secs)
	local path = ctx.cfg.claims_dir .. "/" .. key .. ".json"
	local sec, nsec = host.wall_time()
	local claim = decode_claim_state(read_json_file(path), sec)
	if claim.kind == "active" and claim.owner ~= actor.author and not force then
		return table.freeze({ ok = false, key = key, owner = claim.owner, note = claim.note })
	end
	local replaced = if claim.kind == "empty" then nil else claim.owner
	write_record(ctx, path, {
		v = 1, key = key, owner = actor.author, run = actor.run,
		note = note, ts_sec = sec, ts_nsec = nsec, ttl_secs = ttl_secs,
	}, nil)
	return table.freeze({ ok = true, key = key, owner = actor.author, note = note, replaced = replaced, ttl_secs = ttl_secs })
end

local function board_release(ctx: BoardContext, key_raw: unknown, opts: ForceOpts?): ReleaseReceipt
	local actor = require_actor(ctx)
	local key = validate_key(key_raw, "key")
	local force = parse_force_opt("board.release", opts, 2)
	local path = ctx.cfg.claims_dir .. "/" .. key .. ".json"
	local sec, nsec = host.wall_time()
	local claim = decode_claim_state(read_json_file(path), sec)
	if claim.kind ~= "active" then
		return table.freeze({ ok = true, key = key, reason = "not_claimed" })
	end
	if claim.owner ~= actor.author and not actor.is_lead and not force then
		return table.freeze({ ok = false, key = key, owner = claim.owner, reason = "owned_by_other" })
	end
	write_record(ctx, path, { v = 1, key = key, released_by = actor.author, ts_sec = sec, ts_nsec = nsec }, nil)
	return table.freeze({ ok = true, key = key })
end

local function decode_pin(rec: { [string]: any }?): PinEntry?
	if not rec or rec.value == nil or type(rec.author) ~= "string" then
		return nil
	end
	return {
		value = rec.value,
		author = rec.author,
		note = if type(rec.note) == "string" then rec.note else nil,
		ts_sec = if type(rec.ts_sec) == "number" then rec.ts_sec else 0,
	}
end

local function read_all_pins(pins_dir: string): ({ [string]: PinEntry }, { string })
	local out: { [string]: PinEntry } = {}
	local keys: { string } = {}
	for _, name in list_json_entries(pins_dir) do
		local rec = read_json_file(pins_dir .. "/" .. name)
		local entry = decode_pin(rec)
		if entry and rec then
			local key = if type(rec.key) == "string" then rec.key else name:sub(1, -6)
			out[key] = entry
			table.insert(keys, key)
		end
	end
	table.sort(keys)
	return out, keys
end

local function board_pin(ctx: BoardContext, key_raw: unknown, value: unknown, note_raw: unknown): PinReceipt
	local actor = require_actor(ctx)
	local key = validate_key(key_raw, "key")
	if value == nil then
		error("board.pin: argument 2 (value) must not be nil", 0)
	end
	local note = validate_note("board.pin", note_raw)
	local sec, nsec = host.wall_time()
	local bytes = write_record(ctx, ctx.cfg.pins_dir .. "/" .. key .. ".json", {
		v = 1, key = key, author = actor.author, run = actor.run,
		value = value, note = note, ts_sec = sec, ts_nsec = nsec,
	}, ctx.cfg.pin_bytes_max)
	return table.freeze({ key = key, author = actor.author, bytes = bytes })
end

local function board_pins(ctx: BoardContext, key_raw: unknown): any
	require_actor(ctx)
	if key_raw == nil then
		local out = read_all_pins(ctx.cfg.pins_dir)
		return out
	end
	local key = validate_key(key_raw, "key")
	local entry = decode_pin(read_json_file(ctx.cfg.pins_dir .. "/" .. key .. ".json"))
	if not entry then
		return nil
	end
	return { key = key, value = entry.value, author = entry.author, note = entry.note, ts_sec = entry.ts_sec }
end

local function board_status(ctx: BoardContext): { [string]: any }
	local actor = require_actor(ctx)
	local state = get_agent_state(ctx.states, actor.owner_key)
	local authors: { [string]: number } = {}
	local message_count = 0
	local unseen_count = 0
	for _, name in list_json_entries(ctx.cfg.msgs_dir) do
		local rec = read_json_file(ctx.cfg.msgs_dir .. "/" .. name)
		local msg = if rec then decode_message(rec) else nil
		if msg then
			message_count += 1
			authors[msg.author] = (authors[msg.author] or 0) + 1
			if not state.seen[name] and is_for_agent(msg, actor.author) then
				unseen_count += 1
			end
		end
	end
	local _, pinned_keys = read_all_pins(ctx.cfg.pins_dir)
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
	}
end

local function should_nudge(cfg: Config, actor: Actor, state: AgentState): boolean
	if actor.is_lead or cfg.nudge_after_calls <= 0 or state.post_count > 0 then
		return false
	end
	if state.lua_calls < cfg.nudge_after_calls then
		return false
	end
	return (state.lua_calls - cfg.nudge_after_calls) % cfg.nudge_every_calls == 0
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
				local state = get_agent_state(ctx.states, actor.owner_key)
				state.lua_calls += 1
				local extra: { string } = {}
				if ctx.cfg.auto_inject then
					local digest = format_digest(collect_unseen(ctx.cfg, state, actor.author), ctx.cfg.inject_bytes_max)
					if digest ~= "" then
						table.insert(extra, digest)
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

local function bind(M: any, opts: BindOpts?): BoardApi
	bind_counter += 1
	local project_root = normalize_path("/", host.cwd :: string)
	local cfg = parse_options(opts, project_root, bind_counter)
	local gitignore: GitignoreState = if cfg.default_gitignore_root
		then { kind = "pending", root = cfg.default_gitignore_root }
		else { kind = "none" }
	local ctx: BoardContext = { loop = M, cfg = cfg, states = {}, gitignore = gitignore }
	local api = table.freeze({
		dir = cfg.session_dir,
		post = function(text: unknown, post_opts: PostOpts?)
			return board_post(ctx, text, post_opts)
		end,
		read = function(read_opts: ReadOpts?)
			return board_read(ctx, read_opts)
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
		pin = function(key_raw: unknown, value: unknown, note_raw: unknown)
			return board_pin(ctx, key_raw, value, note_raw)
		end,
		pins = function(key_raw: unknown)
			return board_pins(ctx, key_raw)
		end,
		status = function()
			return board_status(ctx)
		end,
	})
	upsert_function(M, api)
	wrap_lua_tool(ctx)
	return api
end

return table.freeze({
	bind = bind,
	validate_key = validate_key,
	format_digest = format_digest,
})
