--!strict

type Part = { type: string, text: string?, data: string?, mime_type: string? }
type Step = {
	type: string,
	content: { Part }?,
	id: string?,
	name: string?,
	arguments: any,
	arguments_error: string?,
	call_id: string?,
	result: { Part }?,
	is_error: boolean?,
}
type Usage = {
	initial_input_tokens: number?,
	total_input_tokens: number?,
	total_cached_tokens: number?,
	total_output_tokens: number?,
	total_thought_tokens: number?,
}
type Reply = { steps: { Step }, status: string, usage: Usage?, continuation: string? }
type Request = {
	prompt_cache_key: string?,
	model: string,
	system: string,
	steps: { Step },
	tools: { any },
	effort: string?,
	max_output_tokens: number?,
}
type Provider = {
	stable_prefix: boolean?,
	request: (Request, string?) -> any,
	reply: (string, Request?) -> Reply,
	http_error: ((string) -> string?)?,
	is_context_overflow: ((any, string) -> boolean)?,
	xhigh: { [string]: boolean }?,
	rpi: { lead: string, agent: string }?,
}
type Function = { name: string, usage: string, run: (...any) -> ...any, lead: boolean? }
type Schema = { type: string?, properties: { [string]: any }?, required: { string }? }
type Tool = {
	name: string,
	finish_worker: boolean?,
	description: string | () -> string,
	parameters: Schema?,
	run: ({ [string]: any }) -> (string, boolean?, { Part }?),
}
type Skill = {
	name: string,
	description: string,
	dir: string,
	path: string,
	hidden: boolean,
	source: string?,
	builtin: string?,
}
type ContextApi = {
	read list: () -> { any },
	read read: (any) -> string,
	read replace: (any, any) -> string,
	read collapse: (any, any, any) -> string,
	read stats: () -> any,
}

type Identity = { name: string, run: number, isolated: boolean }
type LoopHooks = {
	before_request: ((Request) -> ())?,
	after_request: ((Reply, Request) -> ())?,
	check_tool: ((string, { [string]: any }) -> string?)?,
	before_tool: ((string, { [string]: any }) -> any)?,
	after_tool: ((string, { [string]: any }, string, boolean, { Part }?, any) -> string?)?,
}
type ChildOptions = {
	on_output: ((string) -> ())?,
	identity: Identity?,
}

local M = {}

M.model = host.model :: string
M.default_model = nil :: string?
M.workflow = host.workflow :: string?
M.link_hops = 40
M.max_replies = 200
M.finish_retries = 2
M.repeat_call_limit = 3
M.budget_wrap_up = 0.85
M.before_turn = nil :: ((string) -> string?)?
M.before_finish = nil :: ((Reply, string) -> string?)?
M.agent_before_finish = nil :: ((Reply, string) -> string?)?
M.on_output = nil :: ((string) -> ())?
M.identity = nil :: Identity?
M.workflow_main = nil :: (() -> number)?
M.finish_feedback = "Your last reply was not shown to the user: a check this project runs on a final reply "
	.. "sent it back, saying:\n\n%s\n\nDeal with that, then write your final reply again in full, since the user "
	.. "has seen none of the last one."
M.agent_finish_feedback = "Your last reply ended the worker send: a check this project runs on a worker reply "
	.. "sent it back, saying:\n\n%s\n\nDeal with that, then finish the send."
M.compact_at = 150000
M.compact_effort = "low"
M.context_mode = "edit" :: "off" | "notices" | "edit"
M.compact_nudges = 3
M.context_warn = 0.6
M.context_urgent = 0.8
M.output_limit = 30000
M.call_seconds = 600
M.shell_network = true
M.request_seconds = 900
M.max_output_tokens = nil :: number?
M.effort = host.effort :: string?
M.ctx = nil :: ContextApi?

type Count = { model: string, replies: number, input: number, cached: number, output: number }
type Allowance = { requests: number?, output_tokens: number?, seconds: number? }
type Meter = {
	limit: Allowance,
	requests: number,
	output: number,
	known: number,
	reason: string?,
	started: number?,
	seconds_limit: number?,
}
type LivePhase = "starting" | "thinking" | "tool" | "idle"
type Liveness = {
	read elapsed_secs: number,
	read idle_secs: number,
	read phase: LivePhase,
	read tool: string?,
	read detail: string?,
	read replies: number,
	read tools: number,
}
type LiveTracker = {
	path: string,
	phase: LivePhase,
	tool: string?,
	detail: string?,
	replies: number,
	tools: number,
}
type LiveState = {
	meter: Meter?,
	usage: { Count },
	spills: number,
	subs: number,
	turns: number,
	ext_cache: { [string]: { source: string, built_in: boolean, value: any } },
	printed: { string }?,
	agent: { name: string, run: number, isolated: boolean }?,
	seen: { [string]: string },
	wrote: { string },
	shared_since: number?,
	images: { Part }?,
	talk: any,
	system: string?,
	stage: any,
	scratch: { [any]: any },
	host_views: { [boolean]: any },
	effort: string?,
	skill_dirs: { string }?,
	liveness: LiveTracker?,
	warned: { [string]: boolean },
	warned_count: number,
}
local function make_live(scratch_table: { [any]: any }?): LiveState
	return {
		meter = nil,
		usage = {},
		spills = 0,
		subs = 0,
		turns = 0,
		ext_cache = {},
		printed = nil,
		agent = nil,
		seen = {},
		wrote = {},
		shared_since = nil,
		images = nil,
		talk = nil,
		system = nil,
		stage = nil,
		scratch = scratch_table or {},
		host_views = {},
		effort = nil,
		skill_dirs = nil,
		liveness = nil,
		warned = {},
		warned_count = 0,
	}
end
local live_threads: { [thread]: LiveState } = setmetatable({}, { __mode = "k" }) :: any
local root_live: LiveState = make_live()
local function active_live(): LiveState
	local thread = coroutine.running()
	return (if thread then live_threads[thread] else nil) or root_live
end
local live: LiveState = setmetatable({}, {
	__index = function(_: any, key: any): any
		return (active_live() :: any)[key]
	end,
	__newindex = function(_: any, key: any, value: any)
		(active_live() :: any)[key] = value
	end,
}) :: any

local function wall_now(): number
	local sec, nsec = host.wall_time()
	return sec + nsec * 1e-9
end

local function worker_liveness_filename(name: string, run: number): string
	return ("hx-live-%s-%d.json"):format(name, run)
end

local function write_worker_liveness(
	phase: LivePhase,
	tool_name: string?,
	detail: string?,
	inc_replies: boolean?,
	inc_tools: boolean?
)
	local tracker = live.liveness
	if not tracker or tracker.path == "" then
		return
	end
	tracker.phase = phase
	tracker.tool = tool_name
	tracker.detail = detail
	if inc_replies then
		tracker.replies += 1
	end
	if inc_tools then
		tracker.tools += 1
	end
	local ok, encoded = pcall(json.encode, {
		v = 1,
		ts = wall_now(),
		phase = tracker.phase,
		tool = tracker.tool,
		detail = tracker.detail,
		replies = tracker.replies,
		tools = tracker.tools,
	})
	if ok and type(encoded) == "string" then
		pcall(host.write, tracker.path, encoded)
	end
end

local function prefix_agent(text: string): string
	local agent = live.agent
	if not agent then
		return text
	end
	local head = ("[%s] "):format(agent.name)
	return head .. string.gsub(text, "^%s+", ""):gsub("\n", "\n" .. head)
end

local function progress(text: string)
	if not host.quiet then
		host.log(M.printable(prefix_agent(text)))
	end
end

local function utf8_prefix(text: string, limit: number): string
	if limit <= 0 then
		return ""
	end
	if #text <= limit then
		return text
	end
	local cut = limit
	local next_byte = text:byte(cut + 1)
	if next_byte and next_byte >= 0x80 and next_byte < 0xC0 then
		while cut > 0 do
			local b = text:byte(cut)
			cut -= 1
			if b < 0x80 or b >= 0xC0 then
				break
			end
		end
	end
	return text:sub(1, cut)
end

local function clip(text: string): string
	local head: string, tail: string? = host.clip(text, M.output_limit)
	if tail == nil then
		return text
	end
	live.spills += 1
	local agent = live.agent
	local tmpdir: string = host.env("TMPDIR") or ""
	local worker = if host.file_permission then ((host.copies :: string):match("[^/]+$") or "") .. "-" else ""
	local owner = if agent then ("%s-%d-"):format(agent.name, agent.run) else ""
	local path = if tmpdir ~= "" then ("%s/hx-output-%s%s%d.txt"):format(tmpdir, worker, owner, live.spills) else nil
	local where = "; the rest is lost, since TMPDIR is not set"
	if path then
		local saved, err = host.write(path, text)
		where = if saved then "; the whole output is in " .. path
			else "; the rest is lost, since it could not be saved: " .. tostring(err)
	end
	return head .. (head:sub(-1) == "\n" and "" or "\n")
		.. ("[... %d bytes omitted%s ...]\n"):format(#text - #head - #tail, where) .. tail
end

M.printable = host.printable :: (string) -> string

local WARNED_MAX = 64
local function warn_once(text: string)
	if live.warned[text] then
		return
	end
	if live.warned_count < WARNED_MAX then
		live.warned[text] = true
		live.warned_count += 1
	end
	host.log("warning: " .. M.printable(text))
end

local function headline(text: string): string
	return M.printable((text:sub(1, 100):gsub("\n", " ")))
end

local function sh_headline(command: any): string?
	if type(command) == "string" then
		return headline(command)
	end
	if type(command) == "table" then
		local count = rawlen(command)
		if count > 0 then
			local words = {}
			for i = 1, count do
				local word = rawget(command, i)
				if type(word) ~= "string" and type(word) ~= "number" then
					return nil
				end
				table.insert(words, tostring(word))
			end
			return headline(table.concat(words, " "))
		end
	end
	return nil
end

local ext_dir = ".hx/ext/"

local function builtin(name: string): any
	local chunk: (() -> any)?, err: string? = host.load(host.extensions[name], "=hx/ext/" .. name)
	return assert(chunk, err)()
end

local display: { show: (any) -> string, clip: (string, number) -> string } = builtin("_format")
local files: typeof(require("./ext/_files")) = builtin("_files")
local check_options: typeof(require("./ext/_options")) = builtin("_options")
local context: typeof(require("./ext/_context")) = builtin("_context")

local function capture_print(...: any)
	local parts = table.pack(...)
	for i = 1, parts.n do
		parts[i] = display.show(parts[i])
	end
	local line = table.concat(parts, "\t")
	if live.printed then
		table.insert(live.printed, line)
	else
		host.log(M.printable(line))
	end
end

local is_view: { [any]: boolean } = setmetatable({}, { __mode = "k" }) :: any

local private_host_keys = { file_permission = true, permission_resume = true }

local function read_only(name: string, real: { [any]: any }, own: { [string]: any }?): any
	local view = {}
	is_view[view] = true
	local index_handler: any
	if name ~= "host" and own == nil then
		index_handler = real
	else
		index_handler = function(_, key: any): any
			if name == "host" and private_host_keys[key] then
				return nil
			end
			local mine = if own and type(key) == "string" then own[key] else nil
			if mine ~= nil then
				return mine
			end
			return real[key]
		end
	end
	setmetatable(view, table.freeze({
		__index = index_handler,
		__newindex = function(_, key: any)
			error(("%s is read-only: %s.%s cannot be assigned"):format(name, name, tostring(key)), 2)
		end,
		__iter = function()
			local key = nil
			return function(): (any, any)
				repeat
					key = next(real, key)
				until name ~= "host" or not private_host_keys[key]
				if key == nil then
					return nil, nil
				end
				return key, view[key]
			end
		end,
		__len = function(): number
			return #real
		end,
	}))
	return table.freeze(view)
end

local lookup: (any, string) -> any
local builtin_lookup: (any, string) -> any

local function load_extension(name: string, private: boolean): any
	if type(name) ~= "string" or not name:match("^[%w_%-]+$") then
		error("an extension name is letters, digits, _ and -", 0)
	end
	local own: string?, err: string? = nil, nil
	if not private then
		own, err = host.read(ext_dir .. name .. ".luau")
		if not own and not files.is_not_found(err) then
			error(("extension %s: %s"):format(name, tostring(err)), 0)
		end
	end
	local built_in: string? = if own then nil else host.extensions[name]
	local source = own or built_in
	if not source then
		error("no extension " .. name .. ": " .. tostring(err), 0)
	end
	local key = if private then "hx/" .. name else name
	local cached = live.ext_cache[key]
	local is_built_in = built_in ~= nil
	if cached and cached.source == source and cached.built_in == is_built_in then
		return cached.value
	end
	local chunk: (() -> any)?, load_err: string? = host.load(source, (built_in and "=hx/ext/" or "=ext/") .. name,
		setmetatable({}, { __index = if built_in then builtin_lookup else lookup }))
	if not chunk then
		error(load_err, 0)
	end
	local value = chunk()
	live.ext_cache[key] = { source = source, built_in = is_built_in, value = value }
	return value
end

function M.ext(name: string): any
	return load_extension(name, false)
end

local function dependency(name: string): any
	if type(name) == "string" and name:sub(1, 1) == "_" and host.extensions[name] then
		return load_extension(name, true)
	end
	return M.ext(name)
end

local function tracked(path: string): (string, { type: string, mtime: number, revision: string }?)
	return files.resolve(M.ext("path").join(host.cwd or "/", path), M.link_hops)
end

local function saw(path: string)
	local key, stat = tracked(path)
	if stat then
		live.seen[key] = stat.revision
	end
end

local function host_view_add_trace(real: { [any]: any }, parts: { [string]: any })
	parts.write = function(path: any, ...: any)
		if type(path) == "string" then
			progress("  write " .. M.printable(path))
		end
		local ok, err = real.write(path, ...)
		if not ok then
			return nil, err
		end
		saw(path)
		return ok
	end
	parts.walk = function(dir: any, opts: any, ...: any)
		if type(dir) == "string" then
			local glob = if type(opts) == "table" and type(opts.glob) == "string" then " " .. opts.glob else ""
			progress("  walk " .. headline(dir .. glob))
		end
		return real.walk(dir, opts, ...)
	end
	parts.list = function(dir: any, ...: any)
		if type(dir) == "string" then
			progress("  list " .. M.printable(dir))
		end
		return real.list(dir, ...)
	end
end

local function host_view_parts(real: { [any]: any }, fresh_globals: () -> any, trace: boolean): { [string]: any }
	local parts: { [string]: any } = {
		post = function(endpoint: any, ...: any)
			local meter = live.meter
			if endpoint == "session" and meter and (meter.limit.requests or meter.limit.output_tokens) then
				error("a metered worker cannot call the session endpoint directly", 0)
			end
			return real.post(endpoint, ...)
		end,
		log = function(text: any, ...: any)
			if not trace and type(text) == "string" then
				text = prefix_agent(text)
			end
			return real.log(if type(text) == "string" then M.printable(text) else text, ...)
		end,
		input = function(prompt: any, ...: any)
			return real.input(if type(prompt) == "string" then M.printable(prompt) else prompt, ...)
		end,
		load = function(source: any, name: any, env: any, ...: any)
			return real.load(source, name, if env == nil then fresh_globals() else env, ...)
		end,
		sh = function(command: any, opts: any, ...: any)
			local shown = if trace then sh_headline(command) else nil
			if shown and not host.quiet then
				progress("  sh " .. shown)
			end
			local track = trace and live.liveness ~= nil
			local prev_tool: string? = nil
			local prev_detail: string? = nil
			if track then
				local tracker = live.liveness :: LiveTracker
				prev_tool, prev_detail = tracker.tool, tracker.detail
				write_worker_liveness("tool", "sh", if shown then "sh " .. shown else "sh")
			end
			local res
			if not M.shell_network and (opts == nil or type(opts) == "table") then
				local restricted = if opts then table.clone(opts) else {}
				restricted.network = false
				res = real.sh(command, restricted, ...)
			else
				res = real.sh(command, opts, ...)
			end
			if track then
				write_worker_liveness("tool", prev_tool, prev_detail)
			end
			return res
		end,
		read = function(path: any, ...: any)
			if trace and type(path) == "string" then
				progress("  read " .. M.printable(path))
			end
			local key: string?, stat: { revision: string }? = nil, nil
			if type(path) == "string" then
				key, stat = tracked(path)
			end
			local text, err = real.read(path, ...)
			if text ~= nil then
				if key and stat then
					live.seen[key] = stat.revision
				end
				return text
			end
			return text, err
		end,
	}
	if trace then
		host_view_add_trace(real, parts)
	end
	return parts
end

local views: { [any]: any } = {}

local function offered(fn: Function): boolean
	return not (fn.lead and live.agent)
end

local function view_pairs(value: any): ...any
	if is_view[value] then
		return getmetatable(value).__iter(value)
	end
	return pairs(value)
end

local function make_lookup(trace: boolean): (any, string) -> any
	local function resolve(env: any, name: string): any
		if name == "wait" and not live.agent then
			return M.wait
		elseif name == "ctx" and M.context_mode == "edit" then
			return M.ctx
		elseif not trace and name == "ext" then
			return dependency
		end
		for _, fn in M.functions do
			if fn.name == name and offered(fn) then
				return fn.run
			end
		end
		if name == "print" then
			return capture_print
		elseif name == "pairs" then
			return view_pairs
		elseif name == "_G" then
			return env
		elseif name == "getfenv" or name == "setfenv" then
			return nil
		end
		local value = _G[name]
		if type(value) ~= "table" then
			return value
		end
		if name == "host" then
			local view = live.host_views[trace]
			if not view then
				view = read_only(name, value, host_view_parts(value, function(): any
					return setmetatable({}, { __index = resolve })
				end, trace))
				live.host_views[trace] = view
			end
			return view
		end
		local view = views[value]
		if not view then
			view = read_only(name, value)
			views[value] = view
		end
		return view
	end
	return resolve
end

lookup = make_lookup(true)
builtin_lookup = make_lookup(false)

local function extension_index(): { string }
	local lines, own = {}, {}
	local function add(name: string, description: string, mark: string)
		table.insert(lines, ("- %s%s: %s"):format(name, mark, description))
	end
	local function header_of(source: string): string
		return source:match("^%-%-%s*([^\n]*)") or "(no description)"
	end
	for _, file in files.optional(host.list(ext_dir)) or {} do
		local name = file:match("^([%w_%-]+)%.luau$")
		if name and name:sub(1, 1) ~= "_" then
			own[name] = true
			local source, err = host.read(ext_dir .. file)
			add(name, if source then header_of(source) else "cannot be read: " .. M.printable(tostring(err)), "")
		end
	end
	local names = {}
	local keyed = { exa = host.endpoints.exa, web = host.endpoints.exa }
	for name in host.extensions do
		if name:sub(1, 1) ~= "_" and keyed[name] ~= false then
			table.insert(names, name)
		end
	end
	table.sort(names)
	for _, name in names do
		if not own[name] then
			add(name, header_of(host.extensions[name]), " (built in)")
		end
	end
	return lines
end

local home = host.env("HOME")
M.skill_dirs = { ".hx/skills/", ".agents/skills/", ".claude/skills/" }
if home and home:sub(1, 1) == "/" then
	home = home:gsub("/+$", "")
	table.insert(M.skill_dirs, home .. "/.agents/skills/")
	table.insert(M.skill_dirs, home .. "/.claude/skills/")
end
M.skill_index_full = 30
M.skill_listed = 50
M.skill_description_limit = 250

local function trim(text: string): string
	return (text:gsub("^%s+", ""):gsub("%s+$", ""))
end

function M.skill_front_matter(text: string): ({ [string]: string }, string)
	text = text:gsub("^\239\187\191", ""):gsub("\r\n", "\n")
	local head, rest = text:match("^%-%-%-[ \t]*\n(.-)\n%-%-%-[ \t]*\n(.*)$")
	head = head or text:match("^%-%-%-[ \t]*\n(.-)\n%-%-%-[ \t]*$")
	if not head then
		return {}, text
	end
	local body = rest or ""
	local fields: { [string]: string }, lines, i = {}, head:split("\n"), 1
	while i <= #lines do
		local key, matched = lines[i]:match("^([%w_%-]+):%s*(.-)%s*$")
		i += 1
		if key and matched then
			local value: string = matched
			if value:match("^[|>][-+]?%d*$") then
				local folded, block = value:sub(1, 1) == ">", {}
				while i <= #lines and (lines[i]:match("^%s") or lines[i] == "") do
					table.insert(block, trim(lines[i]))
					i += 1
				end
				value = trim(table.concat(block, folded and " " or "\n"))
				if folded then
					value = value:gsub("  +", " ")
				end
			else
				while i <= #lines and lines[i]:match("^%s+%S") do
					value ..= " " .. trim(lines[i])
					i += 1
				end
				if value:match('^".*"$') then
					value = value:sub(2, -2):gsub("\\(.)", function(c)
						return c == "n" and "\n" or c
					end)
				elseif value:match("^'.*'$") then
					value = value:sub(2, -2):gsub("''", "'")
				end
			end
			fields[key] = value
		end
	end
	return fields, body
end

local function skill_key(name: string): string
	return (name:lower():gsub("[%-_%.%s]", ""))
end

function M.skills(): { Skill }
	local skills: { Skill }, seen = {}, {}
	local function add(text: string, fallback: string, dir: string, path: string, source: string?)
		local fields = M.skill_front_matter(text)
		local name = trim(fields.name or "")
		name = name ~= "" and name or fallback
		if not seen[name] then
			seen[name] = true
			table.insert(skills, {
				name = name,
				description = trim(M.printable(fields.description or "")),
				dir = dir,
				path = path,
				hidden = fields["disable-model-invocation"] == "true",
				source = source,
				builtin = if source then fallback else nil,
			})
		end
	end
	for _, dir in live.skill_dirs or M.skill_dirs do
		local entries, list_err = host.list(dir)
		local outside_wall = dir:sub(1, 1) == "/" and tostring(list_err):find("Permission denied", 1, true) ~= nil
		if not entries and not outside_wall and not files.is_not_found(list_err) then
			warn_once("skills skipped: " .. tostring(list_err))
		end
		for _, entry in entries or {} do
			local dir_name: string? = entry:match("^(.+)/$")
			if dir_name then
				local path = dir .. dir_name .. "/SKILL.md"
				local text: string?, read_err: string? = host.read(path)
				if text then
					add(text, dir_name, dir .. dir_name .. "/", path, nil)
				elseif not files.is_not_found(read_err) then
					warn_once("skill skipped: " .. tostring(read_err))
				end
			end
		end
	end
	local built_in: { string } = {}
	for name in host.skills do
		table.insert(built_in, name)
	end
	table.sort(built_in)
	for _, name in built_in do
		local text: string = host.skills[name]
		add(text, name, "", "built into hx", text)
	end
	return skills
end

local function skill_line(skill: Skill): string
	local description = skill.description ~= "" and display.clip(skill.description, M.skill_description_limit)
		or "(no description)"
	return ("- %s%s: %s"):format(skill.name, skill.source and " (built in)" or "", description)
end

M.skill_files_shown = 30

local function skill_files(dir: string): { string }
	local found = {}
	local function walk(path: string, depth: number)
		local entries, err = host.list(path)
		if not entries then
			table.insert(found, ("%s (cannot be listed: %s)"):format(path, tostring(err)))
			return
		end
		for _, entry in entries do
			if #found >= M.skill_files_shown then
				return
			end
			if entry:sub(-1) == "/" then
				if depth < 3 then
					walk(path .. entry, depth + 1)
				end
			elseif path .. entry ~= dir .. "SKILL.md" then
				table.insert(found, path .. entry)
			end
		end
	end
	walk(dir, 1)
	return found
end

local function listed_skills(): { Skill }
	local listed = {}
	for _, skill in M.skills() do
		if not skill.hidden then
			table.insert(listed, skill)
		end
	end
	return listed
end

local function match_skills(skills: { Skill }, name: string): { Skill }
	for _, skill in skills do
		if skill.name == name then
			return { skill }
		end
	end
	local key = skill_key(name)
	if key == "" then
		return {}
	end
	local found: { Skill } = {}
	for _, skill in skills do
		if skill_key(skill.name) == key then
			table.insert(found, skill)
		end
	end
	return found
end

local function instructions(skill: Skill): string
	local source: string?, err: string? = skill.source, nil
	if not source then
		source, err = host.read(skill.path)
	end
	if not source then
		error(("skill: %s: %s"):format(skill.path, tostring(err)), 0)
	end
	local _, body = M.skill_front_matter(source)
	progress("  skill " .. skill.name)
	if skill.source then
		return ("[skill %s, built into hx. Every path in it is the project's.]\n\n%s"):format(skill.name, trim(body))
	end
	local files = skill_files(skill.dir)
	local head = ("[skill %s, in %s. A path in it that names one of the skill's own files is relative to that "
		.. "directory; everything else is the project's."):format(skill.name, skill.dir)
	if #files > 0 then
		head ..= " Its files: " .. table.concat(files, ", ")
	end
	return head .. "]\n\n" .. trim(body)
end

function M.skill(name: string?): string
	local skills = M.skills()
	if #skills == 0 then
		if name then
			error(("No skill is named %q. There are no skills in %s."):format(name,
				table.concat(live.skill_dirs or M.skill_dirs, ", ")), 0)
		end
		return "There are no skills. A skill is a directory with a SKILL.md, looked for in "
			.. table.concat(live.skill_dirs or M.skill_dirs, ", ") .. "."
	end
	local found = if name then match_skills(skills, name) else {}
	if #found == 1 then
		return instructions(found[1])
	elseif #found > 1 then
		local lines = { ("Several skills have a name like %q; load one by its exact name:"):format(name :: string) }
		for _, skill in found do
			table.insert(lines, skill_line(skill) .. " (" .. skill.path .. ")")
		end
		error(table.concat(lines, "\n"), 0)
	end

	local listed = listed_skills()
	local lines = { if name then ("No skill is named %q."):format(name) else "The skills:" }
	if #listed == 0 then
		if name then
			error(lines[1], 0)
		end
		return "No skill is listed."
	end
	if name then
		table.insert(lines, "Pick one of these and load it by its name:")
	end
	for i = 1, math.min(#listed, M.skill_listed) do
		table.insert(lines, skill_line(listed[i]))
	end
	if #listed > M.skill_listed then
		table.insert(lines, ("and %d more, named in the system prompt"):format(#listed - M.skill_listed))
	end
	if name then
		error(table.concat(lines, "\n"), 0)
	end
	return table.concat(lines, "\n")
end

local function skill_index(): string?
	local listed = listed_skills()
	if #listed == 0 then
		return nil
	end
	local head = "# Skills\n\nSkills are instructions for particular kinds of task. When the task matches one, load it with "
		.. "skill(name) before you start, and follow it."
	if #listed <= M.skill_index_full then
		local lines = { head }
		for _, skill in listed do
			table.insert(lines, skill_line(skill))
		end
		return table.concat(lines, "\n")
	end
	local names = {}
	for _, skill in listed do
		table.insert(names, skill.name)
	end
	return ("%s There are %d: %s. To see what they are for, call skill() with no name, which lists them with "
		.. "their descriptions."):format(head, #listed, table.concat(names, ", "))
end

M.layout_lines = 60

type Dir = { names: { string }, dirs: { [string]: Dir }, files: number }

local function tree_build(paths: { string }): Dir
	local root: Dir = { names = {}, dirs = {}, files = 0 }
	local previous: string? = nil
	for _, path in paths do
		if path ~= previous then
			previous = path
			local parts = path:split("/")
			local is_file = parts[#parts] ~= ""
			local dir = root
			for i = 1, #parts - 1 do
				dir.files += is_file and 1 or 0
				local sub = dir.dirs[parts[i]]
				if not sub then
					sub = { names = {}, dirs = {}, files = 0 }
					dir.dirs[parts[i]] = sub
					table.insert(dir.names, parts[i])
				end
				dir = sub
			end
			if is_file then
				dir.files += 1
				table.insert(dir.names, parts[#parts])
			end
		end
	end
	return root
end

local function tree_render(root: Dir, open: { [Dir]: boolean }, limit: number): { string }
	local lines: { string } = {}
	local stack: { { dir: Dir, indent: string, index: number } } = { { dir = root, indent = "", index = 1 } }
	while #stack > 0 do
		local frame = stack[#stack]
		if frame.index > #frame.dir.names then
			table.remove(stack)
			continue
		end
		if #lines == limit then
			table.insert(lines, ("... and %d more"):format(#frame.dir.names - frame.index + 1))
			table.remove(stack)
			continue
		end
		local name = frame.dir.names[frame.index]
		frame.index += 1
		local sub = frame.dir.dirs[name]
		local line = frame.indent .. (M.printable(name):gsub("%s+", " "))
		if not sub then
			table.insert(lines, line)
		elseif open[sub] then
			table.insert(lines, line .. "/")
			table.insert(stack, { dir = sub, indent = frame.indent .. "  ", index = 1 })
		elseif sub.files > 0 then
			table.insert(lines, ("%s/ (%d %s)"):format(line, sub.files, sub.files == 1 and "file" or "files"))
		else
			table.insert(lines, line .. "/")
		end
	end
	return lines
end

function M.tree(paths: { string }, limit: number): string
	local root = tree_build(paths)
	local open: { [Dir]: boolean } = { [root] = true }
	local queue, shown = { root }, math.min(#root.names, limit)
	local at = 0
	while at < #queue do
		at += 1
		local dir = queue[at]
		table.sort(dir.names, function(a: string, b: string): boolean
			local a_dir, b_dir = dir.dirs[a] ~= nil, dir.dirs[b] ~= nil
			if a_dir ~= b_dir then
				return a_dir
			end
			return a < b
		end)
		for _, name in dir.names do
			local sub = dir.dirs[name]
			if sub and #sub.names > 0 and shown + #sub.names <= limit then
				open[sub] = true
				shown += #sub.names
				table.insert(queue, sub)
			end
		end
	end
	return table.concat(tree_render(root, open, limit), "\n")
end

local function or_raise<T>(value: T?, err: string?): T
	if not value then
		error(err, 0)
	end
	return value
end

local function command_status(result: any): string
	if result.timed_out then
		return "timed out and was killed"
	elseif result.signal then
		return "killed by signal " .. result.signal
	end
	return "exit " .. result.code
end

local function git_files(): { string }?
	local result = host.sh('git ls-files -z --cached --others --exclude-standard >"$TMPDIR/hx-files"',
		{ timeout = 10, split = true, env = { LC_ALL = "C" } })
	if result.code ~= 0 then
		local no_repository = result.code == 127
			or (result.code == 128 and result.err:find("not a git repository", 1, true) ~= nil)
		if not no_repository then
			local detail = trim(result.err)
			local why = if detail ~= "" then detail else command_status(result)
			warn_once("the project layout is only the top directory, since git ls-files failed: " .. why)
		end
		return nil
	end
	local text = or_raise(host.read((host.env("TMPDIR") or "") .. "/hx-files"))
	local paths: { string } = {}
	for _, path in text:split("\0") do
		if path ~= "" then
			table.insert(paths, path)
		end
	end
	return #paths > 0 and paths or nil
end

function M.layout(): string?
	if M.layout_lines < 1 then
		return nil
	end
	local listed = git_files()
	if listed then
		return ("# Project layout\n\nThe project's files as this session starts, %d in all, as git lists them: tracked, or new and not "
			.. "ignored. A directory with a count is not opened here.\n%s"):format(#listed, M.tree(listed, M.layout_lines))
	end
	local entries = or_raise(host.list("."))
	if #entries == 0 then
		return nil
	end
	return "# Project layout\n\nThe project directory as this session starts, its own entries only, since git lists no files here.\n"
		.. M.tree(entries, M.layout_lines)
end

local function file_clock(): number
	local marker = ("%s/hx-clock%s"):format(host.env("TMPDIR") :: string? or "/tmp", if live.agent then "-" .. live.agent.name else "")
	or_raise(host.write(marker, ""))
	return or_raise(host.stat(marker)).mtime
end

local function wrote(path: string)
	saw(path)
	if not table.find(live.wrote, path) then
		table.insert(live.wrote, path)
	end
end

local function unseen_change(path: string): string?
	local key, stat = tracked(path)
	if not stat or stat.type ~= "file" then
		return nil
	end
	local seen = live.seen[key]
	if seen then
		if seen ~= stat.revision then
			return ("write: %s has changed since you last read or wrote it, and this would overwrite a change you "
				.. "have not seen. Read it again, then write it, or edit it."):format(path)
		end
	elseif live.shared_since and stat.mtime > live.shared_since then
		return ("write: %s was written while agents share this directory, and not by your write or edit: this "
			.. "may overwrite another's work. Read it first. If it is not yours to change, leave it and say so "
			.. "in your report."):format(path)
	end
	return nil
end

local function check(fname: string, value: any, position: number, name: string, kind: string, optional: boolean?)
	if value == nil and optional then
		return
	end
	local got = type(value)
	if kind == "whole number" then
		if got == "number" and value % 1 == 0 then
			return
		end
		got = got == "number" and tostring(value) or got
	elseif got == kind then
		return
	end
	local usage = fname
	for _, fn in M.functions do
		if fn.name == fname then
			usage = fn.usage:match("^[^>]*%)") or fn.name
		end
	end
	error(("%s: argument %d (%s) must be a %s, not %s; usage: %s"):format(fname, position, name, kind, got, usage), 0)
end

M.vision = true
M.image_bytes = 5 * 1024 * 1024
M.images_per_call = 8
M.call_image_bytes = 20 * 1024 * 1024
M.session_image_bytes = 60 * 1024 * 1024

local image_kinds: { { type: string, starts: string, at_9: string? } } = {
	{ type = "image/png", starts = "\137PNG\r\n\26\n" },
	{ type = "image/jpeg", starts = "\255\216\255" },
	{ type = "image/webp", starts = "RIFF", at_9 = "WEBP" },
}

function M.image(data: string): Part?
	for _, kind in image_kinds do
		if data:sub(1, #kind.starts) == kind.starts and (not kind.at_9 or data:sub(9, 12) == kind.at_9) then
			return { type = "image", data = M.ext("bytes").base64(data), mime_type = kind.type }
		end
	end
	return nil
end

M.document_bytes = 20 * 1024 * 1024

local zip, ole = "PK\3\4", "\208\207\17\224\161\177\26\225"
local document_kinds: { [string]: { type: string, starts: string } } = {
	pdf = { type = "application/pdf", starts = "%PDF-" },
	docx = { type = "application/vnd.openxmlformats-officedocument.wordprocessingml.document", starts = zip },
	dotx = { type = "application/vnd.openxmlformats-officedocument.wordprocessingml.template", starts = zip },
	pptx = { type = "application/vnd.openxmlformats-officedocument.presentationml.presentation", starts = zip },
	xlsx = { type = "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet", starts = zip },
	odt = { type = "application/vnd.oasis.opendocument.text", starts = zip },
	odp = { type = "application/vnd.oasis.opendocument.presentation", starts = zip },
	ods = { type = "application/vnd.oasis.opendocument.spreadsheet", starts = zip },
	doc = { type = "application/msword", starts = ole },
	ppt = { type = "application/vnd.ms-powerpoint", starts = ole },
	xls = { type = "application/vnd.ms-excel", starts = ole },
}

function M.document(path: string, data: string): Part?
	local kind = document_kinds[(path:match("%.(%w+)$") or ""):lower()]
	if kind and data:sub(1, #kind.starts) == kind.starts then
		return { type = "document", data = M.ext("bytes").base64(data), mime_type = kind.type }
	end
	return nil
end

M.functions = {
	{
		name = "run",
		usage = "run(command, opts?) -> stdout: like host.sh with split=true. Raises on nonzero exit, signal, "
			.. "timeout or truncated stdout. Example: run({'git', 'status', '--short'}).",
		run = function(command: any, opts: any): string
			check("run", opts, 2, "opts", "table", true)
			local options = if opts then table.clone(opts) else {}
			options.split = true
			if not M.shell_network then
				options.network = false
			end
			local shown = sh_headline(command)
			if shown then
				progress("  run " .. shown)
			end
			local result = host.sh(command, options)
			if result.timed_out or result.signal or result.code ~= 0 then
				local detail = if result.err ~= "" then result.err else result.out
				error("run: " .. command_status(result) .. (if detail == "" then "" else "\n" .. detail), 0)
			end
			if result.omitted then
				error("run: stdout exceeded 16 MiB. Redirect it to a file and use host.read.", 0)
			end
			return result.out
		end,
	},
	{
		name = "bash",
		usage = "bash(command, timeout?) -> text: runs a bash command (builds, tests, git, CLI tools) in the project "
			.. "directory, a new shell each time, and returns stdout and stderr together, then [exit N], for you to "
			.. "read. Do not use bash() to run inline python/python3, awk or jq scripts when Luau can do the work. "
			.. "Output you will use as data comes from run or host.sh. The command is killed after timeout "
			.. "seconds (default 120). A process left in the background must send its output to a file, and is "
			.. "killed when this session ends, daemons included: nothing you start outlives it.",
		run = function(command: any, timeout: any): string
			check("bash", command, 1, "command", "string")
			check("bash", timeout, 2, "timeout", "number", true)
			progress("  bash " .. headline(command))
			local result = host.sh(command, { timeout = timeout, network = M.shell_network })
			local status = command_status(result)
			local out = result.out
			if out ~= "" and out:sub(-1) ~= "\n" then
				out ..= "\n"
			end
			return out .. "[" .. status .. "]"
		end,
	},
	{
		name = "read",
		usage = "read(path, offset?, limit?) -> text: whole lines of a text file from line offset (default 1), up "
			.. "to limit lines (default 2000) or what a result holds, each as `NUMBER: text`; the numbers are not part "
			.. "of the file. When that is not the whole file, it ends with the range and the offset to go on from. "
			.. "For data files (CSV, JSON, logs) or exact contents to process in Luau, load once with host.read(path) "
			.. "into a global variable instead of paging with read().",
		run = function(path: any, offset: any, limit: any): string
			check("read", path, 1, "path", "string")
			check("read", offset, 2, "offset", "whole number", true)
			check("read", limit, 3, "limit", "whole number", true)
			if limit and limit < 1 then
				error(("read: limit must be 1 or more, not %d"):format(limit), 0)
			end
			progress("  read " .. M.printable(path))
			local text: string = or_raise(host.read(path))
			saw(path)
			if text == "" then
				return "[empty file]"
			end
			local first = math.max(1, offset or 1)
			local until_line = first + (limit or 2000) - 1
			local budget = math.max(0, M.output_limit - 200)
			local shown = {}
			local at, total, last, size = 1, 0, first - 1, 0
			while at <= #text do
				local newline = text:find("\n", at, true) or #text + 1
				total += 1
				if total >= first and total <= until_line then
					local stop = newline - 1
					if stop >= at and text:byte(stop) == 13 then
						stop -= 1
					end
					local length = stop - at + 1
					local number = ("%d: "):format(total)
					if total == first and length > budget then
						local prefix = utf8_prefix(text:sub(at, at + budget), budget)
						table.insert(shown, number .. prefix)
						table.insert(shown, ("[line %d is %d bytes; only the first %d are shown]"):format(total, length, #prefix))
						last, until_line = total, total
					elseif total == first or size + 1 + #number + length <= budget then
						table.insert(shown, number .. text:sub(at, stop))
						size += (if total == first then 0 else 1) + #number + length
						last = total
					else
						until_line = last
					end
				end
				at = newline + 1
			end
			if first > total then
				error(("offset %d is past the end: the file has %d lines"):format(first, total), 0)
			end
			if last < total then
				table.insert(shown, ("[lines %d-%d of %d; offset=%d goes on]"):format(first, last, total, last + 1))
			elseif first > 1 then
				table.insert(shown, ("[lines %d-%d of %d]"):format(first, last, total))
			end
			return table.concat(shown, "\n")
		end,
	},
	{
		name = "write",
		usage = "write(path, content) -> text: creates or overwrites a file. Missing directories are created. For a "
			.. "change to part of an existing file, edit is cheaper and safer. It refuses to overwrite a file that "
			.. "has changed since you last read or wrote it: read it again first.",
		run = function(path: any, content: any): string
			check("write", path, 1, "path", "string")
			check("write", content, 2, "content", "string")
			progress("  write " .. M.printable(path))
			local changed = unseen_change(path)
			if changed then
				error(changed, 0)
			end
			or_raise(host.write(path, content))
			wrote(path)
			return ("wrote %d bytes to %s"):format(#content, path)
		end,
	},
	{
		name = "edit",
		usage = "edit(path, old, new, all?) -> text: replaces the exact text old with new in a file. old must occur "
			.. "exactly once, unless all is true, which replaces every occurrence. Copy old from the file without "
			.. "the line numbers read puts in front. For several changes to one file, pass a list in place of old: "
			.. "edit(path, {{old = ..., new = ..., all = true?}, ...}). They apply in order, each to the text the "
			.. "one before left, and the file is written only when every one applies.",
		run = function(path: any, old: any, new: any, all: any): string
			check("edit", path, 1, "path", "string")
			local changes: { { old: any, new: any, all: any } }
			if type(old) == "table" then
				if new ~= nil or all ~= nil then
					error("edit: with a list of changes, new and all go inside each change", 0)
				end
				if #old == 0 then
					error("edit: the list of changes is empty", 0)
				end
				changes = old
			else
				check("edit", old, 2, "old", "string")
				check("edit", new, 3, "new", "string")
				check("edit", all, 4, "all", "boolean", true)
				changes = { { old = old, new = new, all = all } }
			end
			progress("  edit " .. M.printable(path))
			local which = function(i: number): string
				return if type(old) == "table" then ("change %d: "):format(i) else ""
			end
			for i, change in changes do
				if type(change) ~= "table" or type(change.old) ~= "string" or type(change.new) ~= "string"
					or change.all ~= nil and type(change.all) ~= "boolean"
				then
					error(("edit: change %d must be {old = text, new = text, all = true?}"):format(i), 0)
				end
				if change.old == "" then
					error(("edit: %sold must not be empty"):format(which(i)), 0)
				end
				if change.old == change.new then
					error(("edit: %sold and new are the same, so this edit would change nothing"):format(which(i)), 0)
				end
			end
			local text: string = or_raise(host.read(path))
			local function replace(from_text: string, to_text: string): ({ string }, number)
				local pieces, count, at = {}, 0, 1
				while true do
					local from, to = text:find(from_text, at, true)
					if not from or not to then
						break
					end
					table.insert(pieces, text:sub(at, from - 1))
					table.insert(pieces, to_text)
					count += 1
					at = to + 1
				end
				table.insert(pieces, text:sub(at))
				return pieces, count
			end
			local function crlf(s: string): string
				return (s:gsub("\r?\n", "\r\n"))
			end
			local total = 0
			local crlf_file = text:find("\r\n", 1, true) ~= nil and text:byte(1) ~= 10 and text:find("[^\r]\n") == nil
			for i, change in changes do
				local from_text: string, to_text: string = change.old, change.new
				local replacement = if crlf_file or from_text:find("\r\n", 1, true) ~= nil then crlf(to_text) else to_text
				if replacement == from_text then
					replacement = to_text
					crlf_file = false
				end
				local pieces, count = replace(from_text, replacement)
				if count == 0 and text:find("\r\n", 1, true) and from_text:find("\n", 1, true) then
					pieces, count = replace(crlf(from_text), crlf(to_text))
				end
				if count == 0 then
					local hint = from_text:match("^%s*%d+: ") and " without the line numbers read adds" or ""
					error(("edit: %sold text not found in %s: read the file again and copy the text exactly%s"):format(
						which(i), path, hint), 0)
				end
				if count > 1 and not change.all then
					error(("edit: %sold text occurs %d times in %s: add surrounding lines to make it unique, or pass all = true")
						:format(which(i), count, path), 0)
				end
				text = table.concat(pieces)
				total += count
			end
			or_raise(host.write(path, text))
			wrote(path)
			return ("replaced %d occurrence%s in %s"):format(total, total == 1 and "" or "s", path)
		end,
	},
	{
		name = "see",
		usage = "see(path) -> text: puts a file into this call's result for you to look at: an image, PNG, JPEG or WebP, "
			.. "such as a screenshot, a chart or a rendered page; or a document, PDF, Word, PowerPoint, Excel "
			.. "or OpenDocument, which you take in whole, text, tables and figures. A file of plain text comes from read.",
		run = function(path: any): string
			check("see", path, 1, "path", "string")
			progress("  see " .. M.printable(path))
			if not M.vision then
				error("see: this session's model takes no files", 0)
			end
			local shown = live.images
			if not shown then
				error("see: a file is shown in the result of the lua call that asks for it, and this is not one", 0)
			end
			if #shown >= M.images_per_call then
				error(("see: one call shows %d files at most; look at these first"):format(M.images_per_call), 0)
			end
			local data: string = or_raise(host.read(path))
			local part = M.image(data) or M.document(path, data)
			if not part then
				error(("see: %s is not a PNG, JPEG or WebP image, nor a PDF, Word, PowerPoint, Excel or "
					.. "OpenDocument file"):format(path), 0)
			end
			local sent = #(part.data :: string)
			local limit = if part.type == "image" then M.image_bytes else M.document_bytes
			if sent > limit then
				error(("see: %s is %d bytes, %d as base64, and %s may be %d at most%s"):format(path, #data, sent,
					if part.type == "image" then "an image" else "a document", limit,
					if part.type == "image" then ": scale it down first" else ": split it first"), 0)
			end
			local total = sent
			for _, other in shown do
				total += #(other.data :: string)
			end
			if total > M.call_image_bytes then
				error(("see: the files of one call may be %d bytes as base64 at most; look at these first")
					:format(M.call_image_bytes), 0)
			end
			table.insert(shown, part)
			return ("[%s %d of this result: %s, %s, %d bytes]"):format(part.type, #shown, path, part.mime_type :: string, #data)
		end,
	},
	{
		name = "skill",
		usage = "skill(name?) -> text: the instructions of the skill of that name (case, -, _, . and spaces do not "
			.. "matter), headed by its directory; with no name, the skills with what each is for.",
		run = function(name: any): string
			check("skill", name, 1, "name", "string", true)
			if name == nil then
				return M.skill()
			end
			if trim(name) == "" then
				error("skill: give a skill's name, or nothing for the list", 0)
			end
			return M.skill(trim(name))
		end,
	},
	{
		name = "ext",
		usage = "ext(name) -> table: the extension .hx/ext/NAME.luau, or one built into hx.",
		run = function(name: any): any
			return M.ext(name)
		end,
	},
}

local at_work: () -> { string }

if host.file_permission then
	table.insert(M.functions, {
		name = "ask_access",
		lead = true,
		usage = 'ask_access(path, mode?) -> text: asks the user to grant read ("ro", default) or write ("rw") '
			.. "access to a path outside the wall and restart hx with it. Call this only when a bash command "
			.. "fails with Permission denied on a path the task needs (file tools prompt automatically); do not "
			.. "call it again if the user already declined.",
		run = function(path: any, mode: any)
			if type(path) ~= "string" or path == "" then
				error('ask_access(path, mode?): path is a non-empty string', 0)
			end
			local access = if mode == nil then "ro" else mode
			if access ~= "ro" and access ~= "rw" then
				error('ask_access(path, mode?): mode must be "ro" or "rw"', 0)
			end
			local ok, detail = host.file_permission("request", path, access)
			if not ok then
				error("ask_access: " .. tostring(detail), 0)
			end
			return ("requested --%s %s; the user will be prompted after this call. If approved, hx restarts with "
				.. "that grant; otherwise the request was declined."):format(access, tostring(detail))
		end,
	})
end

local function make_scratch(): { [any]: any }
	return setmetatable({}, { __index = lookup })
end
root_live.scratch = make_scratch()

local function lua_description(): string
	local lines = {
		"Run Luau in the project directory; write logic, parsing, transforms and data work in Luau instead of "
			.. "shelling out to python/python3 or jq. Print or return values to see them. Tables display as JSON, "
			.. "custom text or keyed Luau tables. Globals persist across calls (omit local). "
			.. "Calls stop after " .. M.call_seconds .. " seconds. Results over "
			.. M.output_limit .. " bytes show both ends and a path to the full output.",
		"",
	}
	for _, fn in M.functions do
		if offered(fn) then
			table.insert(lines, "- " .. fn.usage)
		end
	end
	if M.context_mode == "edit" then
		table.insert(lines, "- ctx.list() -> completed turns and tool results with permanent ids and byte sizes; "
			.. "ctx.read(id) -> full text; ctx.replace(id, summary) replaces one completed tool result in place "
			.. "(must be shorter); ctx.collapse(from_id, to_id, summary) replaces a completed turn span with one "
			.. "note (must be shorter); ctx.stats() -> budget and prefix reuse.")
	end
	table.insert(lines, "- host.sh(command, {split?, input?, timeout?, cwd?, env?}) -> {out, err?, code, "
		.. "signal?, timed_out?, omitted?}. Use for manual status checks. split=true separates stderr into err, "
		.. "otherwise out combines both. Each stream is capped at 16 MiB. For larger data redirect to a file.")
	table.insert(lines, "run and host.sh accept bash strings or {program, arg, ...} without shell quoting. "
		.. "input feeds stdin, timeout is seconds, cwd sets the directory, env={NAME=value} sets variables "
		.. "(false unsets). Example: run({'bc'}, {input=expression}).")
	table.insert(lines, "- host.walk(dir, {glob?, depth?}) -> sorted paths, .git excluded, directories end in /. "
		.. "Example glob: '**/*.luau'. host.stat(path) -> {type, size, mtime, mode, revision} or nil.")
	table.insert(lines, "- host.read(path) -> text or nil,error. host.write(path, text) -> true or nil,error. "
		.. "Use assert to retain errors: rows = assert(json.decode(assert(host.read('rows.json')))). "
		.. "Also host.list(dir), host.env(name), json.encode(value, {indent?}). List primitives with for name in host do.")
	table.insert(lines, "Write Luau (with json, host.read/write/walk and ext('bytes'|'text'|'path'|'csv'|'data'|'search'|'http')) "
		.. "for logic, parsing, formatting and file work—not python3 -c, heredocs, awk or jq in bash()/run(). "
		.. "Run programs for builds, tests, git and project commands. Reach for Python or another language only when "
		.. "Luau, its extensions and system tools do not support what you need; pass data via stdin or a file.")
	table.insert(lines, "Errors stop the call. Prior effects and printed output remain. Long brackets "
		.. "[==[like this]==] need no escaping and drop an initial newline.")
	return table.concat(lines, "\n")
end

local tools: { Tool } = {
	{
		name = "lua",
		description = lua_description,
		parameters = {
			type = "object",
			properties = { code = { type = "string" } },
			required = { "code" },
		},
		run = function(args: { [string]: any }): (string, boolean, { Part }?)
			if type(args.code) ~= "string" then
				error('argument "code" must be a string', 0)
			end
			local lines: { string } = {}
			local images: { Part } = {}
			local scratch = live.scratch
			scratch.print = capture_print
			local chunk: (() -> ...any)?, err: string? = host.load(args.code, "=lua", scratch)
			if not chunk then
				return "error: " .. tostring(err), true, nil
			end
			local outer, outer_images = live.printed, live.images
			local stage = live.stage
			local stage_snap = if stage then context.snapshot_stage(stage) else nil
			live.printed, live.images = lines, images
			local ok, results = host.timed(M.call_seconds, function()
				return table.pack(chunk())
			end)
			live.printed, live.images = outer, outer_images
			if not ok then
				if stage and stage_snap then
					context.restore_stage(stage, stage_snap)
				end
				table.insert(lines, "error: " .. tostring(results))
			else
				for i = 1, results.n do
					table.insert(lines, display.show(results[i]))
				end
			end
			local failed = not ok
			return #lines > 0 and clip(table.concat(lines, "\n")) or "[no output]", failed, #images > 0 and images or nil
		end,
	},
}
M.tools = tools

local function argument_problem(tool: Tool, args: { [string]: any }): string?
	local schema: Schema = tool.parameters or {}
	local properties, required: { string } = schema.properties, schema.required or {}
	local takes, optional = table.clone(required), {}
	if properties then
		for name in properties do
			if not table.find(required, name) then
				table.insert(optional, name)
			end
		end
	end
	table.sort(optional)
	table.move(optional, 1, #optional, #takes + 1, takes)
	local listing = ("%s takes %s"):format(tool.name, table.concat(takes, ", "))
	for name in args do
		if properties and properties[name] == nil then
			return ("unknown argument %q: %s"):format(tostring(name), listing)
		end
	end
	for _, name in required do
		if args[name] == nil then
			return ("missing argument %q: %s"):format(name, listing)
		end
	end
	return nil
end

local function find_tool(name: string?): Tool?
	for _, tool in M.tools do
		if tool.name == name then
			return tool
		end
	end
	return nil
end

type HookEntry = { name: string, hooks: LoopHooks }
local loop_hooks: { HookEntry } = {}
local HOOK_OPTIONS = {
	before_request = "function",
	after_request = "function",
	check_tool = "function",
	before_tool = "function",
	after_tool = "function",
}

function M.set_hooks(name: string, hooks: LoopHooks?)
	assert(type(name) == "string" and name ~= "", "set_hooks: name must be a nonempty string")
	if hooks == nil then
		for i, entry in loop_hooks do
			if entry.name == name then
				table.remove(loop_hooks, i)
				return
			end
		end
		return
	end
	check_options("set_hooks", hooks, HOOK_OPTIONS)
	local copy: LoopHooks = {
		before_request = hooks.before_request,
		after_request = hooks.after_request,
		check_tool = hooks.check_tool,
		before_tool = hooks.before_tool,
		after_tool = hooks.after_tool,
	}
	for _, entry in loop_hooks do
		if entry.name == name then
			entry.hooks = copy
			return
		end
	end
	table.insert(loop_hooks, { name = name, hooks = copy })
end

local function run_check_tool_hooks(tool_name: string, args: { [string]: any }): string?
	for _, entry in loop_hooks do
		local check = entry.hooks.check_tool
		if check then
			local rejection = check(tool_name, args)
			if rejection ~= nil then
				if type(rejection) ~= "string" or rejection == "" then
					error(("check_tool hook %q must return nil or a nonempty string, not %s"):format(
						entry.name, if rejection == "" then "an empty string" else "a " .. type(rejection)), 0)
				end
				return rejection
			end
		end
	end
	return nil
end

function M.run_tool(call: Step): (string, boolean, { Part }?)
	local tool = find_tool(call.name)
	if not tool then
		local problem = "error: there is no tool named " .. tostring(call.name)
		for _, fn in M.functions do
			if fn.name == call.name and find_tool("lua") then
				problem ..= (": %s is a function, for code sent to the lua tool to call, as in %s")
					:format(fn.name, fn.usage:match("^[^>]*%)") or fn.name .. "(...)")
			end
		end
		return problem, true, nil
	end
	local args = call.arguments
	if type(args) ~= "table" then
		local detail = if call.arguments_error then "valid JSON: " .. call.arguments_error else "an object"
		return "error: the tool input is not " .. detail, true, nil
	end
	if tool.name ~= "lua" then
		progress("  " .. tool.name)
	end
	local problem = argument_problem(tool, args)
	if problem then
		return "error: " .. problem, true, nil
	end
	local rejection = run_check_tool_hooks(tool.name, args)
	if rejection then
		return "error: " .. rejection, true, nil
	end
	local states: { [string]: any } = {}
	for _, entry in loop_hooks do
		if entry.hooks.before_tool then
			states[entry.name] = entry.hooks.before_tool(tool.name, args)
		end
	end
	local ok, result, failed, images = pcall(tool.run, args)
	local text: string, is_error: boolean, parts: { Part }?
	if ok then
		text, is_error, parts = result, failed == true, images
	else
		text, is_error, parts = "error: " .. tostring(result), true, nil
	end
	for _, entry in loop_hooks do
		if entry.hooks.after_tool then
			local updated = entry.hooks.after_tool(tool.name, args, text, is_error, parts, states[entry.name])
			if updated ~= nil then
				text = updated
			end
		end
	end
	return text, is_error, parts
end

local function load_provider(name: string): Provider
	local module = "_provider_" .. name
	local adapter = if host.extensions[module] then builtin(module) else M.ext(module)
	assert(type(adapter) == "table" and type(adapter.request) == "function" and type(adapter.reply) == "function",
		module .. " must return a table with request and reply functions")
	return adapter
end

M.provider = load_provider(host.provider)
M.xhigh = M.provider.xhigh

local function count_of(model: string): Count
	for _, count in live.usage do
		if count.model == model then
			return count
		end
	end
	local count: Count = { model = model, replies = 0, input = 0, cached = 0, output = 0 }
	table.insert(live.usage, count)
	return count
end

local function exhausted(meter: Meter, reason: string): never
	meter.reason = reason
	error("agent allowance: " .. reason, 0)
end

function M.agent_budget(): {
	requests_used: number,
	requests_limit: number?,
	requests_left: number?,
	output_used: number,
	output_limit: number?,
	output_left: number?,
	seconds_used: number?,
	seconds_limit: number?,
	seconds_left: number?,
}?
	local meter = live.meter
	if not meter then
		return nil
	end
	local req_limit = meter.limit.requests
	local out_limit = meter.limit.output_tokens
	local sec_limit = meter.seconds_limit
	local sec_used = if meter.started and sec_limit then math.max(0, os.clock() - meter.started) else nil
	return {
		requests_used = meter.requests,
		requests_limit = req_limit,
		requests_left = if req_limit then math.max(0, req_limit - meter.requests) else nil,
		output_used = meter.output,
		output_limit = out_limit,
		output_left = if out_limit then math.max(0, out_limit - meter.output) else nil,
		seconds_used = sec_used,
		seconds_limit = sec_limit,
		seconds_left = if sec_used and sec_limit then math.max(0, sec_limit - sec_used) else nil,
	}
end

function M.agent_identity(): Identity?
	local agent = live.agent or M.identity
	if not agent then
		return nil
	end
	return {
		name = agent.name,
		run = agent.run,
		isolated = agent.isolated,
	}
end

local function available(meter: Meter): number?
	local limit = meter.limit
	if limit.requests and meter.requests >= limit.requests then
		exhausted(meter, "requests")
	end
	if limit.output_tokens then
		if meter.known ~= meter.requests then
			exhausted(meter, "unknown usage")
		end
		if meter.output >= limit.output_tokens then
			exhausted(meter, "output_tokens")
		end
		return limit.output_tokens - meter.output
	end
	return nil
end

local function valid_tokens(value: any): boolean
	return type(value) == "number" and value >= 0 and value % 1 == 0
end

local function token(value: any): number
	return if valid_tokens(value) then value else 0
end

local function count_usage(reply: Reply, model: string)
	local counts: Usage = reply.usage or {}
	local usage = count_of(model)
	usage.replies += 1
	usage.input += token(counts.total_input_tokens)
	usage.cached += token(counts.total_cached_tokens)
	local raw_output = counts.total_output_tokens
	local raw_thought = counts.total_thought_tokens
	local output_ok = valid_tokens(raw_output)
	local thought_ok = valid_tokens(if raw_thought == nil then 0 else raw_thought)
	local output = token(raw_output)
	local thought = if thought_ok then token(raw_thought) else 0
	usage.output += output + thought
	local meter = live.meter
	if meter then
		local limit = meter.limit.output_tokens
		if output_ok and thought_ok then
			meter.known += 1
			meter.output += output + thought
		elseif limit then
			exhausted(meter, "unknown usage")
		end
		if limit and meter.output > limit then
			exhausted(meter, "output_tokens")
		end
	end
end

local carries_on: { [Step]: boolean } = setmetatable({}, { __mode = "k" }) :: any

local function text_of(steps: { Step }): string
	local chunks = {}
	for _, step in steps do
		if step.type == "model_output" then
			local parts = {}
			for _, part in step.content or {} do
				if part.type == "text" and type(part.text) == "string" and part.text ~= "" then
					table.insert(parts, part.text)
				end
			end
			if #parts > 0 and carries_on[step] and #chunks > 0 then
				chunks[#chunks] ..= table.concat(parts)
			elseif #parts > 0 then
				table.insert(chunks, table.concat(parts))
			end
		end
	end
	return table.concat(chunks, "\n")
end

local function has_content(reply: Reply): boolean
	if reply.status == "incomplete" or text_of(reply.steps) ~= "" then
		return true
	end
	for _, step in reply.steps do
		if step.type == "function_call" then
			return true
		end
	end
	return false
end

local function tool_specs(): { any }
	local specs = json.array({})
	for _, tool in M.tools do
		table.insert(specs, {
			name = tool.name,
			description = if type(tool.description) == "function" then tool.description() else tool.description,
			parameters = tool.parameters,
		})
	end
	return specs
end

local function error_message(text: any): string
	local describe = M.provider.http_error
	if describe and type(text) == "string" then
		local message = describe(text)
		if message then
			return message
		end
	end
	return tostring(text):sub(1, 500)
end

local function post(request: Request, continuation: string?): Reply
	local meter = live.meter
	local body: string? = nil
	local model = request.model
	local attempts = 5
	for attempt = 1, attempts do
		local left = if meter then available(meter) else nil
		if not body or left then
			if left then
				request.max_output_tokens = math.min(request.max_output_tokens or left, left)
			end
			body = json.encode(M.provider.request(request, continuation))
		end
		if meter then
			meter.requests += 1
		end
		local status, text, retry_after = host.post("session", body, { timeout = M.request_seconds, model = model })
		if status == 200 then
			local reply = M.provider.reply(text, request)
			if type(reply) == "table" then
				count_usage(reply, model)
			end
			assert(type(reply) == "table" and type(reply.steps) == "table"
				and (reply.status == "completed" or reply.status == "incomplete" or reply.status == "requires_action"),
				"invalid reply from provider " .. host.provider)
			if reply.continuation or has_content(reply) then
				return reply
			end
			status, text = "empty reply", "the model sent a reply with nothing in it"
		end
		local transient = type(status) ~= "number" or status == 408 or status == 409 or status == 429 or status >= 500
		if not transient or attempt == attempts or (host.chat_profile and (retry_after or 0) > 120) then
			error(("the model request failed (%s): %s"):format(tostring(status or "no response"), error_message(text)), 0)
		end
		if meter then
			available(meter)
		end
		local backoff = math.floor((2 ^ (attempt - 1)) * (1 + math.random()) * 10 + 0.5) / 10
		local wait = math.min(math.max(backoff, retry_after or 0), 120)
		progress(("model request failed (%s), retrying in %g s"):format(tostring(status or text), wait))
		host.sleep(wait)
	end
	error("unreachable")
end

local most_segments = 32

local function said_at_end(steps: { Step }, last: boolean): Step?
	local from, to, by = 1, #steps, 1
	if last then
		from, to, by = #steps, 1, -1
	end
	for i = from, to, by do
		if steps[i].type ~= "thought" then
			return steps[i]
		end
	end
	return nil
end

local function continued(reply: Reply, segment: Reply)
	local before, after = said_at_end(reply.steps, true), said_at_end(segment.steps, false)
	if before and after and before.type == "model_output" and after.type == "model_output" then
		carries_on[after] = true
	end
	table.move(segment.steps, 1, #segment.steps, #reply.steps + 1, reply.steps)
	local sum: Usage, more: Usage = reply.usage or {}, segment.usage or {}
	reply.usage = {
		initial_input_tokens = sum.initial_input_tokens,
		total_input_tokens = token(sum.total_input_tokens) + token(more.total_input_tokens),
		total_cached_tokens = token(sum.total_cached_tokens) + token(more.total_cached_tokens),
		total_output_tokens = token(sum.total_output_tokens) + token(more.total_output_tokens),
		total_thought_tokens = token(sum.total_thought_tokens) + token(more.total_thought_tokens),
	}
	reply.status, reply.continuation = segment.status, segment.continuation
end

function M.request(system: string, steps: { Step }, model: string?, effort: string?, cache_key: string?): Reply
	local name = model or M.model
	local requested = effort or live.effort or M.effort
	local xhigh = M.xhigh
	local request: Request = {
		prompt_cache_key = cache_key,
		model = name,
		system = system,
		steps = steps,
		tools = tool_specs(),
		effort = if requested == "xhigh" and xhigh and not xhigh[name] then "high" else requested,
		max_output_tokens = M.max_output_tokens,
	}
	for _, entry in loop_hooks do
		if entry.hooks.before_request then
			entry.hooks.before_request(request)
		end
	end
	local reply = post(request, nil)
	local usage: Usage = reply.usage or {}
	usage.initial_input_tokens = usage.initial_input_tokens or usage.total_input_tokens
	reply.usage = usage
	for _ = 2, most_segments do
		local token = reply.continuation
		if not token then
			break
		end
		continued(reply, post(request, token))
	end
	if reply.continuation then
		reply.status, reply.continuation = "incomplete", nil
	end
	for _, entry in loop_hooks do
		if entry.hooks.after_request then
			entry.hooks.after_request(reply, request)
		end
	end
	return reply
end

local CHILD_OPTIONS = {
	on_output = "function",
	identity = "table",
}
local CHILD_CONFIG_FIELDS = {
	"provider", "xhigh", "model", "effort", "shell_network", "request_seconds",
	"max_output_tokens", "output_limit", "context_mode", "compact_at", "budget_wrap_up",
	"call_seconds", "max_replies", "finish_retries", "repeat_call_limit",
	"compact_effort", "compact_nudges", "context_warn", "context_urgent",
}

function M.child(opts: ChildOptions?): any
	check_options("child", opts, CHILD_OPTIONS)
	local chunk: () -> any = assert(host.load(host.default_loop, "=loop"))
	local child_M: any = chunk()
	local parent_M: any = M
	for _, field in CHILD_CONFIG_FIELDS do
		child_M[field] = parent_M[field]
	end
	if type(M.functions) == "table" then
		local existing: { [string]: boolean } = {}
		for _, fn in child_M.functions do
			if type(fn) == "table" and type(fn.name) == "string" then
				existing[fn.name] = true
			end
		end
		for _, fn in M.functions do
			if type(fn) == "table" and type(fn.name) == "string" and not existing[fn.name] then
				table.insert(child_M.functions, fn)
			end
		end
	end
	if opts then
		child_M.on_output = opts.on_output
		if opts.identity ~= nil then
			local id = opts.identity
			assert(type(id.name) == "string" and id.name ~= "", "child: identity.name must be a nonempty string")
			assert(type(id.run) == "number", "child: identity.run must be a number")
			assert(type(id.isolated) == "boolean", "child: identity.isolated must be a boolean")
			child_M.identity = { name = id.name, run = id.run, isolated = id.isolated }
		end
	end
	return child_M
end

local started_on = os.date("%Y-%m-%d")

local function prompt_core_sections(ripgrep: boolean): { string }
	return {
		("# Role\n\nYou are a coding agent working in %s. This session started on %s. Be efficient: get the right result "
			.. "with the least effort, skipping unnecessary reads, searches and detours. You act by running Luau code with the lua "
			.. "tool; the code calls the functions the tool lists. Put several steps in one call when you know what "
			.. "each will do, and take one step at a time when the next depends on what the last returned.")
			:format(host.cwd, started_on),
		"# Constraints\n\n"
			.. (host.sandboxed
				and "- The kernel confines you: you can write inside this project directory and $TMPDIR, and read "
					.. "those plus the system directories and the programs on PATH. \"Permission denied\" anywhere "
					.. "else is that wall. Do not refuse in advance: try what the task needs, and only when the wall "
					.. "denies it, say so and stop rather than looking for a way around it. When a program the task "
					.. "needs is denied, name the path it needs, which the user can open by starting hx with --ro PATH."
				or "- Nothing confines you in this session: you act with the user's full access to this machine. Stay "
					.. "inside this project directory unless the task says otherwise.")
			.. (if host.file_permission
				then "\n- When hx tells you the user approved a new path after a denial, continue the task with that grant."
				else "")
			.. "\n- Do the task you were given, as its instructions say. When it is unclear, or doing it would take "
			.. "a step it did not ask for, stop and ask: end your reply with the question."
			.. "\n- Reading, searching and running the project's own checks need no permission. Before a step that "
			.. "cannot be undone and that the task did not ask for, such as deleting work that is not yours, "
			.. "rewriting git history or pushing, stop and ask."
			.. "\n- Never sleep or poll to wait for something outside your control, such as a market, a deploy or "
			.. "a person: report what you found and ask whether to wait.",
		"# Tools\n\n"
			.. "- Read AGENTS.md and README.md first if they exist in the project, unless the user asks not to, so you "
			.. "follow the project's conventions and know its layout before exploring further."
			.. "\n- Write Luau directly in lua() for logic, math, parsing, formatting, JSON/CSV/text transforms, file "
			.. "generation and joining command outputs; do not run inline python/python3, node, perl, awk or jq "
			.. "scripts (such as python3 -c or heredocs) through bash(), run() or host.sh(). Use Python or another "
			.. "language only when Luau, its built-in extensions and system tools lack a library or capability the "
			.. "task needs, or to run the project's own scripts and tests."
			.. "\n- Use read(), not bash() with cat, sed, head or tail, to inspect source and prose files; its offset "
			.. "and limit read a range of lines or go on through a large file. Read a file before you edit it, unless "
			.. "you wrote or edited it yourself in this session."
			.. "\n- For data files, avoid paging raw rows into context with read(). Load CSV, TSV, JSON or JSONL "
			.. "with ext(\"data\").load(path) or CSV with ext(\"csv\").load(path). Both cache by file revision. "
			.. "Inspect with ext(\"data\").summary and print only the results you need."
			.. "\n- ext(\"search\").grep(pattern, opts) uses regexes. Pass {fixed = true} for literal text. "
			.. "ext(\"search\").files(glob) lists files matching a glob."
			.. (ripgrep and " For other searches, use rg through bash rather than plain grep." or "")
			.. "\n- When a call fails, read the error and change the approach or the arguments. Repeat a call "
			.. "unchanged only after a failure that passes by itself, such as a timeout or a busy service.",
	}
end

function M.system_prompt(): string
	local ripgrep = host.sh("command -v rg", { timeout = 10 }).code == 0
	local parts = prompt_core_sections(ripgrep)
	table.insert(parts, "# For the next reader\n\n"
		.. "Write code, tests and docs for someone who will not see this session, its prior versions or its "
		.. "rejected attempts. Keep them focused on how the system works now, and put change history and "
		.. "rationale in commit messages or pull request descriptions. Make names, invariants, file layout and "
		.. "error messages clear on their own so a future reader or agent can act safely without outside context. "
		.. "Before finishing, re-read your changes as that reader and cut anything that makes sense only to "
		.. "someone who watched you edit, such as comments or tests saying deleted code is gone.")
	table.insert(parts, "# Verification\n\n"
		.. "Check your work against something that can fail: the project's tests or build, the command the task "
		.. "names, or a check you write when there is none. Run it before the change where the starting state "
		.. "matters, run it after, and keep fixing until it passes. Say which checks you could not run.")
	table.insert(parts, "# Extending the harness\n\n"
		.. "You run on the loop built into hx; .hx/loop.luau, if the project has one, starts "
		.. "from it and changes parts. Your code can read the built-in source as host.default_loop. Extensions "
		.. "are Luau modules in .hx/ext/NAME.luau: the first line is a `--` comment saying what the module does, "
		.. "and it returns "
		.. "a table of functions. Call one from your code as ext(\"NAME\").fn(...); write it with write(). Extensions stay with "
		.. "the project, so write one when you notice a chore you will meet again, and keep it as small as the chore. "
		.. "A procedure you will follow again, rather than code, is a skill: .hx/skills/NAME/SKILL.md, with front "
		.. "matter giving its name and a description of when to use it."
		.. (host.skills.hx and " skill(\"hx\") says which of these a need calls for and how each is written "
			.. "and tried, and covers the loop, sub-agents and scripts: load it before you add to the harness." or ""))
	table.insert(parts, "# Output\n\n"
		.. "While you work, write at most a line beside a tool call, and only when it tells the user something "
		.. "the call does not, unless a skill or workflow you follow asks for more, such as a plan. When the task is done, finish with a short report: what you changed, what you "
		.. "checked, what is left.")
	if host.provider == "deepseek" or M.model:lower():find("deepseek", 1, true) then
		table.insert(parts, 2, "Minimize thinking tokens. Reason only as much as necessary. Do not loop, "
			.. "re-evaluate correct ideas, or generate long theoretical discussions. Prefer action and verification "
			.. "over endless deliberation. Be concise in both thinking and final response.")
	end
	local extensions = extension_index()
	if #extensions > 0 then
		table.insert(parts, "# Extensions\n\n" .. table.concat(extensions, "\n"))
	end
	local skills = skill_index()
	if skills then
		table.insert(parts, skills)
	end
	if M.provider.stable_prefix then
		local role = table.remove(parts, 1)
		if role then
			table.insert(parts, role)
		end
	end
	local layout = M.layout()
	if layout then
		table.insert(parts, layout)
	end
	local notes = files.optional(host.read(".hx/prompt.md"))
	if notes and notes ~= "" then
		table.insert(parts, "# Notes from the project owner\n\n" .. notes)
	end
	return table.concat(parts, "\n\n")
end

local Conversation = {}
Conversation.__index = Conversation
M.Conversation = Conversation
type PermissionHooks = {
	before_answer: () -> (),
	after_answer: (number) -> boolean,
}
type ConversationFields = {
	prompt_cache_key: string?,
	steps: { Step },
	model: string?,
	on_answer: ((Conversation) -> ())?,
	permission: PermissionHooks?,
	replies: number?,
	ids: any,
	budget: any,
	prefix: any,
}
type Conversation = typeof(setmetatable({} :: ConversationFields, Conversation))
type State = "idle" | "ready" | "owing"
type Operation = "say" | "reply" | "answer" | "restart" | "edit"

local allowed: { [State]: { [Operation]: boolean } } = {
	idle = { say = true, restart = true, edit = true },
	ready = { say = true, restart = true, reply = true, edit = true },
	owing = { answer = true },
}

function Conversation.new(model: string?): Conversation
	return setmetatable({
		prompt_cache_key = if host.chat_profile then ("hx-%d-%09d"):format(host.wall_time()) else nil,
		steps = {},
		model = model,
		on_answer = nil,
		ids = context.new_ids(),
		budget = context.new_budget(),
		prefix = context.new_prefix(),
	}, Conversation)
end

local function owed(steps: { Step }): { Step }
	local answered: { [string]: boolean } = {}
	local calls: { Step } = {}
	for i = #steps, 1, -1 do
		local step = steps[i]
		if type(step) ~= "table" then
			continue
		elseif step.type == "user_input" then
			break
		elseif step.type == "function_result" and type(step.call_id) == "string" and step.call_id ~= "" then
			answered[step.call_id] = true
		elseif step.type == "function_call" and not (step.id and answered[step.id]) then
			table.insert(calls, step)
		end
	end
	for i = 1, math.floor(#calls / 2) do
		local j = #calls + 1 - i
		calls[i], calls[j] = calls[j], calls[i]
	end
	return calls
end

local function inspect(steps: { Step }): (State, { Step })
	local calls = owed(steps)
	if #calls > 0 then
		return "owing", calls
	end
	local last = steps[#steps]
	if last and (last.type == "user_input" or last.type == "function_result") then
		return "ready", calls
	end
	return "idle", calls
end

function Conversation.state(self: Conversation): State
	return (inspect(self.steps))
end

local function expect(self: Conversation, operation: Operation): { Step }
	local state, calls = inspect(self.steps)
	if not allowed[state][operation] then
		error(("conversation: cannot %s while %s"):format(operation, state), 3)
	end
	return calls
end

function Conversation.say(self: Conversation, text: string)
	expect(self, "say")
	local last = self.steps[#self.steps]
	if last and last.type == "user_input" then
		table.insert(last.content :: { Part }, { type = "text", text = text })
	else
		table.insert(self.steps, { type = "user_input", content = { { type = "text", text = text } } })
	end
end

local function reply_problem(steps: { Step }, offset: number): string?
	local seen: { [string]: boolean } = {}
	for i, step in steps do
		local at = offset + i
		if type(step) ~= "table" then
			return ("step %d is not a step"):format(at)
		elseif step.type == "user_input" or step.type == "function_result" then
			return ("step %d is %s, not a model step"):format(at, tostring(step.type))
		elseif step.type == "function_call" then
			local id = step.id
			if type(id) ~= "string" or id == "" then
				return ("step %d is a tool call without an id"):format(at)
			end
			if seen[id] then
				return ("step %d repeats tool call id %s"):format(at, id)
			end
			seen[id] = true
		end
	end
	return nil
end

function Conversation.reply(self: Conversation, steps: { Step }): { Step }
	expect(self, "reply")
	local problem = reply_problem(steps, #self.steps)
	if problem then
		error("conversation: " .. problem, 0)
	end
	table.move(steps, 1, #steps, #self.steps + 1, self.steps)
	return owed(self.steps)
end

local function media_part(part: Part): boolean
	return (part.type == "image" or part.type == "document") and type(part.data) == "string"
end

local function step_parts(step: Step): { Part }?
	return if step.type == "function_result" then step.result else step.content
end

local function trim_media(steps: { Step }): boolean
	local total = 0
	local last_step, last_part = 0, 0
	for i, step in steps do
		for j, part in step_parts(step) or {} do
			if media_part(part) then
				total += #(part.data :: string)
				last_step, last_part = i, j
			end
		end
	end
	if total <= M.session_image_bytes then
		return false
	end
	local trimmed = false
	for i = 1, last_step do
		if total <= M.session_image_bytes then
			break
		end
		local step = steps[i]
		local parts = step_parts(step)
		if not parts then
			continue
		end
		local stop_part = if i == last_step then last_part - 1 else #parts
		local cloned_parts: { Part }? = nil
		for j = 1, stop_part do
			if total <= M.session_image_bytes then
				break
			end
			local part = parts[j]
			if media_part(part) then
				local updated = cloned_parts or table.clone(parts)
				if not cloned_parts then
					cloned_parts = updated
					local cloned_step = table.clone(step)
					if step.type == "function_result" then
						cloned_step.result = updated
					else
						cloned_step.content = updated
					end
					steps[i] = cloned_step
				end
				total -= #(part.data :: string)
				trimmed = true
				updated[j] = {
					type = "text",
					text = ("[earlier %s omitted to stay within the request size limit]"):format(part.type),
				}
			end
		end
	end
	return trimmed
end

function Conversation.answer(self: Conversation, run: (Step) -> (string, boolean?, { Part }?))
	local calls = expect(self, "answer")
	local results: { Step } = {}
	local added_media = false
	for _, call in calls do
		local text, failed, images = run(call)
		local result: { Part } = { { type = "text", text = text } }
		if images then
			for _, part in images do
				if media_part(part) then
					added_media = true
				end
			end
			table.move(images, 1, #images, 2, result)
		end
		table.insert(results,
			{ type = "function_result", call_id = call.id, name = call.name, is_error = failed or nil, result = result })
	end
	table.move(results, 1, #results, #self.steps + 1, self.steps)
	if added_media and trim_media(self.steps) then
		context.mark_reduced(self.budget, false)
	end
	if self.on_answer then
		self.on_answer(self)
	end
end

function Conversation.abandon(self: Conversation, reason: string)
	if self:state() == "owing" then
		self:answer(function()
			return "error: " .. reason, true, nil
		end)
	end
end

function Conversation.restart(self: Conversation, text: string, tail: { Step }?)
	expect(self, "restart")
	table.clear(self.steps)
	self:say(text)
	if tail then
		table.move(tail, 1, #tail, 2, self.steps)
	end
	context.mark_reduced(self.budget, true)
end

function Conversation.fork(self: Conversation, upto: number?): Conversation
	local copy = Conversation.new(self.model)
	copy.steps = table.move(self.steps, 1, upto or #self.steps, 1, {})
	local last = copy.steps[#copy.steps]
	if last and last.type == "user_input" then
		copy.steps[#copy.steps] = { type = "user_input", content = table.clone(last.content :: { Part }) }
	end
	return copy
end

local function steps_problem(steps: { Step }): string?
	local open: { [string]: boolean } = {}
	local unanswered = 0
	local phase: "model" | "results" = "model"
	for i, step in steps do
		if type(step) ~= "table" then
			return ("step %d is not a step"):format(i)
		elseif i == 1 and step.type ~= "user_input" then
			return "step 1 is the model's, where the user should speak"
		elseif phase == "results" and step.type ~= "function_result" then
			return ("step %d leaves a tool call unanswered"):format(i)
		elseif step.type == "function_call" then
			local id = step.id
			if type(id) ~= "string" or id == "" then
				return ("step %d is a tool call without an id"):format(i)
			end
			if open[id] then
				return ("step %d repeats tool call id %s"):format(i, id)
			end
			open[id] = true
			unanswered += 1
		elseif step.type == "function_result" then
			local call_id = step.call_id
			if type(call_id) ~= "string" or not open[call_id] then
				return ("step %d answers a tool call that was not made"):format(i)
			end
			open[call_id] = nil
			unanswered -= 1
			phase = if unanswered > 0 then "results" else "model"
		elseif step.type == "user_input" and unanswered > 0 then
			return ("step %d leaves a tool call unanswered"):format(i)
		end
	end
	return nil
end

function Conversation.problem(self: Conversation): string?
	return steps_problem(self.steps)
end

function Conversation.turns(self: Conversation)
	return context.index_turns(self.steps, self.ids)
end

local function checked_edit(prefix: string, updated: { Step }?, saved: number?, err: string?): ({ Step }, number)
	if not updated then
		error(prefix .. ": " .. tostring(err), 0)
	end
	local problem = steps_problem(updated)
	if problem then
		error(prefix .. ": " .. problem, 0)
	end
	return updated, saved :: number
end

function Conversation.replace_result(self: Conversation, id: any, replacement: string): number
	expect(self, "edit")
	local updated, saved = checked_edit("conversation", context.replace_result(self.steps, self.ids, id, replacement))
	self.steps = updated
	context.mark_reduced(self.budget, false)
	return saved
end

function Conversation.collapse(self: Conversation, from_id: any, to_id: any, summary: string): number
	expect(self, "edit")
	local updated, saved = checked_edit("conversation", context.collapse_turns(self.steps, self.ids, from_id, to_id, summary))
	self.steps = updated
	context.mark_reduced(self.budget, false)
	return saved
end

local function active_context(): (Conversation, { Step }, any, string)
	local talk: Conversation? = live.talk
	if not talk then
		error("ctx: no active conversation", 0)
	end
	local stage = live.stage
	return talk, if stage then stage.draft else talk.steps, stage, live.system or ""
end

local function run_ctx_edit(
	kind: string,
	label: string,
	apply_direct: (Conversation) -> number,
	apply_staged: ({ Step }, any) -> ({ Step }?, number?, string?)
): string
	local talk, draft, stage = active_context()
	if not stage then
		local saved = apply_direct(talk)
		progress(("  ctx %s %s (-%d B)"):format(kind, label, saved))
		return ("%s %s (-%d bytes)"):format(if kind == "replace" then "replaced" else "collapsed", label, saved)
	end
	local updated, saved = checked_edit("ctx." .. kind, apply_staged(draft, talk.ids))
	stage.draft = updated
	stage.status = "dirty"
	progress(("  ctx %s %s (-%d B)"):format(kind, label, saved))
	return ("staged %s %s (-%d bytes)"):format(kind, label, saved)
end

local ctx_api: ContextApi = table.freeze({
	list = function()
		local talk, draft = active_context()
		return context.index_turns(draft, talk.ids)
	end,
	read = function(id: any): string
		local talk, draft = active_context()
		local text, err = context.read_entry(draft, talk.ids, id)
		if not text then
			error("ctx.read: " .. tostring(err), 0)
		end
		return text
	end,
	replace = function(id: any, summary: any): string
		local label = "#" .. tostring(context.parse_id(id) or id)
		return run_ctx_edit("replace", label, function(talk)
			return talk:replace_result(id, summary)
		end, function(draft, ids)
			return context.replace_result(draft, ids, id, summary)
		end)
	end,
	collapse = function(from_id: any, to_id: any, summary: any): string
		local label = ("#%s..#%s"):format(tostring(context.parse_id(from_id) or from_id), tostring(context.parse_id(to_id) or to_id))
		return run_ctx_edit("collapse", label, function(talk)
			return talk:collapse(from_id, to_id, summary)
		end, function(draft, ids)
			return context.collapse_turns(draft, ids, from_id, to_id, summary)
		end)
	end,
	stats = function()
		local talk, draft, stage, system = active_context()
		local effective = if stage then (context.commit_stage(talk.steps, stage)) else talk.steps
		local bytes = context.payload_bytes(system, tool_specs(), effective)
		return context.snapshot(talk.budget, talk.prefix, effective, talk.ids, bytes, M.compact_at, #draft)
	end,
})
M.ctx = ctx_api

local function ask(system: string, talk: Conversation, effort: string?): Reply
	local state = talk:state()
	local problem = if state == "ready" then talk:problem() else "it is " .. state .. ", not ready"
	if problem then
		error("this conversation cannot be sent: " .. problem, 0)
	end
	local specs = tool_specs()
	local _, prefix_total = context.record_prefix(talk.prefix, system, specs, talk.steps)
	local payload_bytes = prefix_total - 1
	write_worker_liveness("thinking", nil, nil)
	local reply = M.request(system, talk.steps, talk.model, effort, talk.prompt_cache_key)
	write_worker_liveness("thinking", nil, nil, true, false)
	if reply.usage then
		context.observe_usage(talk.budget, reply.usage.initial_input_tokens, payload_bytes)
	end
	return reply
end

M.compact_prompt = table.concat({
	"The conversation is about to be replaced by a summary, and you will continue from that summary alone. "
		.. "Write it now as a checkpoint, without calling tools, in concise English, with exactly these sections "
		.. "in this order. Use terse bullets; write (none) for an empty section rather than leaving it out.",
	"",
	"## Task",
	"- what the user asked for, and how that changed; quote the user where the exact words matter",
	"## Files",
	"- exact path: why it matters, what was changed",
	"## Errors and fixes",
	"- the error, and how it was fixed",
	"## Ruled out",
	"- dead ends, rejected approaches, and commands or queries already tried with why they failed (do not retry)",
	"## Learned",
	"- facts about this project that were costly to find out: commands, conventions, traps",
	"## Done",
	"- what is finished and checked",
	"## Current work",
	"- what was in progress just now",
	"## Next step",
	"- the single next action",
	"",
	"Keep exact file paths, commands, error text, identifiers and numbers. Distinguish verified facts and values "
		.. "from unverified assumptions. Keep the user's corrections and instructions. Do not drop settled details "
		.. "that would force re-reading files or repeating work. If the conversation starts with an earlier checkpoint, "
		.. "merge it: keep what is still true, drop what is not, and do not copy it over unchanged.",
}, "\n")

M.resume_prompt = "Earlier turns were replaced by the checkpoint above, written by you. Treat it as established "
	.. "and continue the work from it directly, without restating or acknowledging it."
M.resume_kept_prompt = "Earlier turns were replaced by the checkpoint above, written by you; the newest turns follow "
	.. "it as they were. Treat the checkpoint as established and continue the work from the last turn, without "
	.. "restating or acknowledging it."
M.compact_keep = 0.3
M.globals_listed = 40

local function preview_list(names: { string }, limit: number): string
	local shown = math.min(#names, limit)
	local rest = if #names > shown then (" and %d more"):format(#names - shown) else ""
	return table.concat(names, ", ", 1, shown) .. rest
end

function M.resume_text(kept: boolean?): string
	local prompt = if kept then M.resume_kept_prompt else M.resume_prompt
	local names = {}
	for name in pairs(live.scratch :: { [any]: any }) do
		if type(name) == "string" and name ~= "print" then
			table.insert(names, name)
		end
	end
	if #names == 0 then
		return prompt
	end
	table.sort(names)
	return ("%s The globals your Luau code set before the checkpoint are still set: %s. The checkpoint may not "
		.. "say what is in them, so look at one before you rely on it."):format(prompt,
		preview_list(names, M.globals_listed))
end

local function said_to_model(step: Step): boolean
	return step.type == "user_input" or step.type == "function_result"
end

local function kept_from(steps: { Step }): (number?, number)
	local sizes, total = {}, 0
	for i, step in steps do
		sizes[i] = #json.encode(step)
		total += sizes[i]
	end
	local kept, start: number?, replaced = 0, nil, total
	for i = #steps, 2, -1 do
		kept += sizes[i]
		if kept > total * M.compact_keep then
			break
		elseif not said_to_model(steps[i]) and said_to_model(steps[i - 1]) then
			start, replaced = i, total - kept
		end
	end
	return start, replaced
end

function M.compact(system: string, talk: Conversation)
	progress("  compacting the conversation")
	local start, replaced = kept_from(talk.steps)
	local asking = talk:fork(if start then start - 1 else nil)
	asking:say(M.compact_prompt)
	local ok, reply = pcall(ask, system, asking, M.compact_effort)
	if not ok then
		if live.meter and live.meter.reason then
			error(reply, 0)
		end
		progress("  compaction failed, the conversation stays as it is: " .. tostring(reply))
		return
	end
	local summary = text_of(reply.steps)
	if summary == "" then
		progress("  no summary came back; keeping the conversation as it is")
		return
	end
	local text = summary .. "\n\n" .. M.resume_text(start ~= nil)
	if #text >= replaced then
		progress("  the summary is no shorter than what it would replace; keeping the conversation as it is")
		return
	end
	talk:restart(text, if start then table.move(talk.steps, start, #talk.steps, 1, {}) else nil)
end

local function show_text(reply: Reply)
	local text = text_of(reply.steps)
	if text == "" then
		return
	elseif M.on_output then
		M.on_output(text)
	elseif live.agent then
		progress(text)
	else
		print(host.tty and M.printable(text) or text)
	end
end

function M.agents_reminder(names: { string }): string
	return ("Your last reply was not shown to the user because your agents are still at work: %s. What they are "
		.. "doing ends half done when this session does. Wait for their reports with agents(), check the work, then "
		.. "write your final reply. If you mean to stop without them, write your final reply again in full and say "
		.. "so."):format(table.concat(names, ", "))
end

type FinishCheck = (Reply, string) -> string?

function M.checks(...: FinishCheck?): FinishCheck
	local checks = table.pack(...)
	return function(reply: Reply, text: string): string?
		for i = 1, checks.n do
			local check = checks[i]
			if check ~= nil then
				local feedback = check(reply, text)
				if feedback ~= nil then
					return feedback
				end
			end
		end
		return nil
	end
end

local function append_notice(steps: { Step }, ids: any, notice: string)
	local idx = #steps
	if idx == 0 then
		return
	end
	local step = steps[idx]
	if step.type ~= "function_result" and step.type ~= "user_input" then
		return
	end
	local updated = table.clone(step)
	local parts = table.clone((if step.type == "function_result" then step.result else step.content) or {})
	table.insert(parts, { type = "text", text = notice })
	if step.type == "function_result" then
		updated.result = parts
	else
		updated.content = parts
	end
	if ids.step_ids[step] then
		ids.step_ids[updated] = ids.step_ids[step]
	end
	steps[idx] = updated
end

local function is_overflow_error(err: any): boolean
	local check_overflow = M.provider.is_context_overflow
	if not check_overflow then
		return false
	end
	local status_text, detail = tostring(err):match("^the model request failed %((%d+)%): (.+)$")
	local status = if status_text then tonumber(status_text) else nil
	return status ~= nil and detail ~= nil and check_overflow(status, detail)
end

local function recover_overflow(system: string, talk: Conversation): boolean
	local before = context.steps_bytes(talk.steps)
	if #context.index_turns(talk.steps, talk.ids) > 2 then
		M.compact(system, talk)
		if context.steps_bytes(talk.steps) < before then
			return true
		end
	end
	local fallbacks: { { label: string, run: ({ Step }, any) -> ({ Step }?, number) } } = {
		{ label = "trimmed oversized tail results", run = context.shrink_tail_results },
		{ label = "trimmed bulky earlier results", run = function(steps, ids) return context.evict_bulky_results(steps, ids, 0.5) end },
		{ label = "omitted oldest turns after overflow", run = context.drop_oldest_turns },
	}
	for _, fallback in fallbacks do
		local updated, saved = fallback.run(talk.steps, talk.ids)
		if updated and saved > 0 then
			talk.steps = updated
			context.mark_reduced(talk.budget, false)
			progress(("  %s (-%d bytes)"):format(fallback.label, saved))
			return true
		end
	end
	return false
end

local function ask_with_recovery(system: string, talk: Conversation): Reply
	for recoveries = 0, 2 do
		local ok, result = pcall(ask, system, talk, nil)
		if ok then
			return result
		end
		local meter = live.meter
		if recoveries == 2 or not is_overflow_error(result) or (meter and meter.reason) then
			error(result, 0)
		end
		progress("  context overflow; attempting automatic recovery")
		if not recover_overflow(system, talk) then
			error(result, 0)
		end
	end
	error("unreachable")
end

type RepeatGuard =
	{ kind: "empty" }
	| { kind: "tracking", key: string, out: string, failed: boolean, count: number }
	| { kind: "warned", key: string, count: number }
type RepeatBox = { state: RepeatGuard }
type WrapUpState = "none" | "warned" | "final"

local REPEAT_ABORT = {}

local function effective_repeat_limit(limit: number): number?
	if type(limit) ~= "number" or limit <= 0 then
		return nil
	end
	return math.max(2, math.floor(limit))
end

local function repeat_call_key(call: Step): string
	local ok, encoded = pcall(json.encode, call.arguments)
	local body = if ok and type(encoded) == "string" then encoded else tostring(call.arguments)
	return (call.name or "") .. "\0" .. body
end

local function repeat_before_call(box: RepeatBox, name: string?, key: string, eff: number?): ("run" | "skip" | "abort", string?)
	if not eff then
		return "run", nil
	end
	local state = box.state
	if state.kind == "warned" then
		if state.key == key then
			return "abort", ("repeated identical %s call %d times"):format(tostring(name), state.count + 1)
		end
		return "run", nil
	end
	if state.kind == "tracking" and state.key == key and state.count >= 2 and state.count >= eff - 1 then
		local next_count = state.count + 1
		box.state = { kind = "warned", key = key, count = next_count }
		return "skip", ("error: repeated the identical %s call %d times without progress; call skipped. "
			.. "Change your arguments or approach, or stop and report."):format(tostring(name), next_count)
	end
	return "run", nil
end

local function repeat_after_call(
	box: RepeatBox,
	name: string?,
	key: string,
	out: string,
	failed: boolean,
	eff: number?
): string?
	if not eff then
		return nil
	end
	local lead_waiting = not live.agent and #at_work() > 0
	local state = box.state
	if state.kind == "tracking" and state.key == key then
		local both_failed = failed and state.failed
		local same_ok = not failed and not state.failed and out == state.out and not lead_waiting
		if both_failed or same_ok then
			local next_count = state.count + 1
			if next_count >= eff then
				box.state = { kind = "warned", key = key, count = next_count }
				return ("\n[loop breaker: repeated the identical %s call %d times without progress. "
					.. "Change your arguments or approach, or stop and report.]"):format(tostring(name), next_count)
			end
			box.state = { kind = "tracking", key = key, out = out, failed = failed, count = next_count }
			return nil
		end
	end
	box.state = { kind = "tracking", key = key, out = out, failed = failed, count = 1 }
	return nil
end

local function call_headline(call: Step): string?
	if call.name == "lua" and type(call.arguments) == "table" and type(call.arguments.code) == "string" then
		local code: string = call.arguments.code
		local line = string.match(code, "%S[^\n]*")
		return if line then headline(line):sub(1, 60) else "lua"
	end
	return call.name
end

local function turn_execute_call(
	call: Step,
	cut_off: boolean,
	repeat_box: RepeatBox,
	on_abort: (string) -> ()
): (string, boolean, { Part }?)
	if cut_off then
		return "error: this call was cut off by the output limit and did not run. Send it again, smaller.", true, nil
	end
	local eff = effective_repeat_limit(M.repeat_call_limit)
	local key = if eff then repeat_call_key(call) else ""
	local action, detail = repeat_before_call(repeat_box, call.name, key, eff)
	if action == "skip" then
		return detail :: string, true, nil
	elseif action == "abort" then
		if live.meter then
			live.meter.reason = "repeated_tool_call"
		end
		on_abort(detail :: string)
		error(REPEAT_ABORT)
	end
	write_worker_liveness("tool", call.name, call_headline(call), false, true)
	local text, failed, images = M.run_tool(call)
	write_worker_liveness("idle", call.name, nil)
	local warning = repeat_after_call(repeat_box, call.name, key, text, failed, eff)
	if warning then
		return text .. warning, failed, images
	end
	return text, failed, images
end

local function budget_wrap_up_notice(state: WrapUpState, count: number, max_replies: number): (WrapUpState, string?)
	local frac = M.budget_wrap_up
	if type(frac) ~= "number" or frac <= 0 or frac >= 1 then
		return state, nil
	end
	local final_reason: string? = nil
	local warn_reasons: { string } = {}
	local meter = live.meter
	local used = if meter and meter.limit.requests then meter.requests else count
	local limit = if meter and meter.limit.requests then math.min(meter.limit.requests, max_replies) else max_replies
	local left = limit - used
	local singular = if meter then "request" else "reply"
	local plural = if meter then "requests" else "replies"
	if limit >= 2 and left == 1 then
		final_reason = ("1 %s left before hard stop"):format(singular)
	elseif limit >= 2 and left > 1 and used >= limit * frac then
		table.insert(warn_reasons, ("%d/%d %s used (%d left)"):format(used, limit, plural, left))
	end
	if meter then
		local out_limit = meter.limit.output_tokens
		if out_limit and meter.output < out_limit and meter.output >= out_limit * frac then
			table.insert(warn_reasons, ("%d/%d output tokens used (%d left)"):format(
				meter.output, out_limit, out_limit - meter.output))
		end
		if meter.seconds_limit and meter.started then
			local elapsed = math.max(0, os.clock() - meter.started)
			if elapsed < meter.seconds_limit and elapsed >= meter.seconds_limit * frac then
				table.insert(warn_reasons, ("%.0f/%.0fs elapsed (%.0fs left)"):format(
					elapsed, meter.seconds_limit, math.max(0, meter.seconds_limit - elapsed)))
			end
		end
	end
	if final_reason and state ~= "final" then
		return "final", ("[budget final: %s. Do not call any more tools; write your final report now.]"):format(final_reason)
	end
	if #warn_reasons > 0 and state == "none" then
		return "warned", ("[budget wrap-up: %s. Start no new work; save or post what you have and finish.]"):format(
			table.concat(warn_reasons, "; "))
	end
	return state, nil
end

local function turn_post_answer_notices(
	system: string,
	talk: Conversation,
	count: number,
	max_replies: number,
	wrap_up: WrapUpState
): WrapUpState
	local current_bytes = context.payload_bytes(system, tool_specs(), talk.steps)
	local decision = context.evaluate_budget(
		talk.budget, current_bytes, M.compact_at, M.context_mode, M.context_warn, M.context_urgent, M.compact_nudges)
	if decision.action == "compact" then
		M.compact(system, talk)
	elseif decision.notice then
		append_notice(talk.steps, talk.ids, decision.notice)
	end
	local next_wrap_up, wrap_notice = budget_wrap_up_notice(wrap_up, count, max_replies)
	if wrap_notice then
		append_notice(talk.steps, talk.ids, wrap_notice)
	end
	return next_wrap_up
end

local function turn_answer_calls(
	system: string,
	talk: Conversation,
	calls: { any },
	cut_off: boolean,
	count: number,
	max_replies: number,
	repeat_box: RepeatBox,
	wrap_up: WrapUpState
): (boolean, string?, WrapUpState)
	local permission = talk.permission
	if permission then
		permission.before_answer()
	end
	local terminal = if live.agent and #calls == 1 then find_tool(calls[1].name) else nil
	local stage = context.begin_stage(talk.steps)
	local outer_stage = live.stage
	live.stage = stage
	local repeat_abort: string? = nil
	local answer_ok, answer_err = pcall(talk.answer, talk, function(call): (string, boolean, { Part }?)
		return turn_execute_call(call, cut_off, repeat_box, function(reason: string)
			repeat_abort = reason
		end)
	end)
	live.stage = outer_stage
	if not answer_ok then
		if answer_err == REPEAT_ABORT and repeat_abort ~= nil then
			talk:abandon(repeat_abort)
			error(repeat_abort, 0)
		end
		error(answer_err, 0)
	end
	local committed, edited = context.commit_stage(talk.steps, stage)
	if edited then
		talk.steps = committed
		assert(talk:problem() == nil, "context edit produced invalid history")
		trim_media(talk.steps)
		context.mark_reduced(talk.budget, false)
		if talk.on_answer then
			talk.on_answer(talk)
		end
	end
	if permission and permission.after_answer(count) then
		return true, nil, wrap_up
	end
	local last = talk.steps[#talk.steps]
	if terminal and terminal.finish_worker and not last.is_error and last.result then
		return true, last.result[1].text, wrap_up
	end
	return false, nil, turn_post_answer_notices(system, talk, count, max_replies, wrap_up)
end

local function turn(system: string, talk: Conversation): string?
	local waited = false
	local max_replies = M.max_replies
	local retries = M.finish_retries
	local repeat_box: RepeatBox = { state = { kind = "empty" } }
	local wrap_up: WrapUpState = "none"
	local before_finish, finish_feedback, hook_name
	if live.agent then
		before_finish, finish_feedback, hook_name = M.agent_before_finish, M.agent_finish_feedback, "agent_before_finish"
	elseif live.turns == 1 then
		before_finish, finish_feedback, hook_name = M.before_finish, M.finish_feedback, "before_finish"
	else
		before_finish, finish_feedback, hook_name = nil, "", ""
	end
	local spent = talk.replies or 0
	talk.replies = nil
	for count = spent + 1, max_replies do
		local reply = ask_with_recovery(system, talk)
		local cut_off = reply.status == "incomplete"
		local calls = talk:reply(reply.steps)
		if #calls > 0 then
			show_text(reply)
			local stop_now, result_text
			stop_now, result_text, wrap_up = turn_answer_calls(
				system, talk, calls, cut_off, count, max_replies, repeat_box, wrap_up)
			if stop_now then
				return result_text
			end
		elseif cut_off then
			show_text(reply)
			talk:say("Your reply was cut off by the output limit. Continue.")
		else
			local busy = if live.turns == 1 and not live.agent and not waited then at_work() else {}
			if #busy > 0 then
				waited = true
				talk:say(M.agents_reminder(busy))
				continue
			end
			local feedback = if before_finish then before_finish(reply, text_of(reply.steps)) else nil
			if feedback ~= nil and (type(feedback) ~= "string" or feedback == "") then
				error((hook_name .. " must return nil or the text to send back, not %s"):format(
					if feedback == "" then "an empty string" else "a " .. type(feedback)), 0)
			end
			if feedback == nil then
				show_text(reply)
				return nil
			end
			if retries <= 0 or count == max_replies then
				error(hook_name .. " rejected the reply and no retries remain: " .. M.printable(feedback), 0)
			end
			retries -= 1
			talk:say(finish_feedback:format(feedback))
		end
	end
	talk:say(("You have used all %d replies this task allows. Do not call any more tools. Write your final "
		.. "report now: what you changed, what you checked, what is left."):format(max_replies))
	local reply = ask_with_recovery(system, talk)
	show_text(reply)
	if #talk:reply(reply.steps) > 0 then
		talk:abandon("the reply limit was reached")
	end
	error(("stopped after %d model replies without a final answer"):format(max_replies), 0)
end

local started_at: number, started_ns: number = host.wall_time()
local log_path = (".hx/log/%s-t%dn%09dx%s.json"):format(os.date("%Y%m%d-%H%M%S", started_at), started_at, started_ns,
	(host.env("TMPDIR") :: string? or ""):match("([%w]+)/*$") or "0")
local function save(
	system: string,
	talk: Conversation,
	path: string,
	options: { steps: { Step }?, restart_replies: number? }?
): (boolean?, string?)
	local restart = options and options.restart_replies
	if live.agent and live.agent.isolated then
		return nil, nil
	end
	local hx_dir, hx_err = host.stat(".hx")
	if not hx_dir and not files.is_not_found(hx_err) then
		return nil, hx_err
	end
	if restart or hx_dir then
		local gi_st, gi_err = host.stat(".hx/log/.gitignore")
		if not gi_st then
			if not files.is_not_found(gi_err) then
				return nil, gi_err
			end
			local ok_gi, err_gi = host.write(".hx/log/.gitignore", "*\n")
			if not ok_gi then
				return nil, err_gi
			end
		end
		local prefix = context.prefix_summary(talk.prefix)
		return host.write(path, json.encode({
			system = system,
			chat_profile = host.chat_profile,
			prompt_cache_key = talk.prompt_cache_key,
			started_on = if M.provider.stable_prefix then started_on else nil,
			steps = (options and options.steps) or talk.steps,
			seen = if restart then live.seen else nil,
			replies = restart,
			prefix = if prefix.requests > 0 then prefix else nil,
		}))
	end
	return nil, nil
end

local function save_or_warn(
	system: string,
	talk: Conversation,
	path: string,
	options: { steps: { Step }?, restart_replies: number? }?
)
	local saved, why = save(system, talk, path, options)
	if not saved and why ~= nil then
		host.log(M.printable(("warning: could not save conversation log %s: %s"):format(path, tostring(why))))
	end
end

local sub_logs: { [Conversation]: string } = {}
setmetatable(sub_logs, { __mode = "k" })
local function sub_log(talk: Conversation): string
	local path = sub_logs[talk]
	if not path then
		live.subs += 1
		path = (log_path:gsub("%.json$", ("-sub-%d.json"):format(live.subs)))
		sub_logs[talk] = path
	end
	return path
end

function M.turn(system: string, talk: Conversation)
	local path: string? = if live.turns > 0 then sub_log(talk) else nil
	if path and not talk.on_answer then
		talk.on_answer = function()
			save_or_warn(system, talk, path)
		end
	end
	local outer_talk, outer_system = live.talk, live.system
	live.talk, live.system = talk, system
	live.turns += 1
	local ok, result = pcall(turn, system, talk)
	live.turns -= 1
	live.talk, live.system = outer_talk, outer_system
	if path then
		save_or_warn(system, talk, path)
	end
	if not ok then
		error(result, 0)
	end
	return result
end

M.agent_model = nil :: string?
M.agent_limit = 8
M.agent_wait = 270
M.agent_settle_secs = nil :: number?
M.agent_liveness_after_secs = 5
M.agent_heartbeat_secs = 90
M.agent_seconds = 1800
M.agent_fork_prompt = "You are a forked sub-agent starting from a snapshot of the lead's conversation above. "
	.. "Focus only on the task below."
M.agent_prompt = "# Working beside other agents\n\nYou are one of several agents at work in this directory at the same time, each on a task from "
	.. "the lead agent. The lead reads your last message as your report, checks your work, and sends it back "
	.. "to you if something is wrong. The other agents are changing other files right now. Change only what your "
	.. "task gives you, and leave git's index, branches and stash as they are: no commit, checkout, reset or "
	.. "stash. Check your own work as the task says; where it does not say, check narrowly, your own files and "
	.. "tests, since a whole build or test run may trip over what the others have half written. If the task "
	.. "cannot be done as given, or needs a change outside it, stop and say so in your report rather than work "
	.. "around it. Finish with the report: what you changed, file by file, what you ran to check it and what "
	.. "that showed, and what is left."
M.agent_copy_prompt = "# Working in a copy\n\nYou are one of several agents, each on a task from the lead agent, and this "
	.. "directory is your own copy of the lead's project, made fresh for this task. No one else sees it and you see "
	.. "no one else's, so build and test as fully as the task needs. The lead's project is out of your reach, to "
	.. "read or write: change only what your task gives you, here. When you finish, your changes go to the lead as "
	.. "a patch, which it may take or leave; files git ignores are left out of it, and the report names them. The "
	.. "copy holds an empty git repository so that tools read .gitignore; leave it alone, since the patch is made "
	.. "apart from it. A "
	.. "tool set up before the copy, such as a build directory, a virtualenv's scripts or an editable install, may "
	.. "still point at the lead's project and fail with Permission denied: then set it up again here. If the task cannot "
	.. "be done as given, or needs a change outside it, stop and say so in your report rather than work around it. "
	.. "Finish with the report: what you changed, file by file, what you ran to check it and what that showed, and "
	.. "what is left."

local workspace: typeof(require("./ext/_workspace")) = builtin("_workspace")
type AgentMode = "shared" | "copy" | "workspace"
type AgentRun = {
	dir: string,
	base: string?,
	forced: { string }?,
	live_path: string?,
}
type Agent = {
	worker: Worker,
	name: string,
	talk: Conversation,
	mode: AgentMode,
	model: string?,
	effort: string?,
	fresh: boolean,
	fork: boolean,
	files: { string }?,
	artifacts: { string }?,
	allowance: Allowance?,
	run: AgentRun?,
	runs: number,
	seen: { [string]: string },
}
local fleet: {
	agents: { [string]: Agent },
	names: { string },
	base: string?,
	system: string?,
	copy_system: string?,
} = { agents = {}, names = {} }

local function copy_base(base: string): string
	local role = "# Role\n\nYou are a coding agent working in " .. host.cwd .. "."
	local at, stop = base:find(role, 1, true)
	if at and stop then
		return base:sub(1, at - 1)
			.. "# Role\n\nYou are a coding agent working in your own copy of the project."
			.. base:sub(stop + 1)
	end
	return base
end

local function agent_system(copy: boolean): string
	local prompt = fleet.base or M.system_prompt()
	fleet.base = prompt
	local base = if copy then copy_base(prompt) else prompt
	return base .. "\n\n" .. (if copy then M.agent_copy_prompt else M.agent_prompt)
end

local function quoted(text: string): string
	return "'" .. text:gsub("'", "'\\''") .. "'"
end

local function git_in(agent: Agent, args: { string }, input: string?): { out: string, err: string, code: number }
	local dir = (agent.run :: AgentRun).dir
	local command = { "git", "-c", "core.autocrlf=false", "-c", "core.fileMode=true", "-c", "core.symlinks=true", "-c",
		"core.checkStat=minimal", "-c", "core.trustctime=false", "-c", "core.compression=0" }
	table.move(args, 1, #args, #command + 1, command)
	local result = host.sh(command, {
		cwd = dir,
		input = input,
		env = {
			GIT_DIR = host.copies .. "/git",
			GIT_WORK_TREE = dir,
			GIT_INDEX_FILE = ("%s/%s.index"):format(host.copies, agent.name),
			GIT_CONFIG_NOSYSTEM = 1,
		},
		timeout = 600,
		split = true,
	})
	if result.timed_out or result.signal or result.omitted then
		error(("git %s in copy: %s"):format(args[1],
			if result.omitted then "output exceeded 16 MiB" else command_status(result)), 0)
	end
	return result
end

local function copy_git(agent: Agent, ...: string): string
	local result = git_in(agent, { ... })
	if result.code ~= 0 then
		error(("git %s: %s"):format((...), trim(result.err)), 0)
	end
	return result.out
end

local function copy_tree(agent: Agent): string
	local run = agent.run :: AgentRun
	copy_git(agent, "add", "--all", "--", ".", ":!.hx")
	if run.forced then
		local present = {}
		for _, path in run.forced do
			local st = files.optional(host.stat(run.dir .. "/" .. path))
			if st and st.type ~= "dir" then
				table.insert(present, path .. "\0")
			end
		end
		if #present > 0 then
			local result = git_in(agent, { "update-index", "--add", "-z", "--stdin" }, table.concat(present))
			if result.code ~= 0 then
				error("git update-index: " .. trim(result.err), 0)
			end
		end
	end
	return trim(copy_git(agent, "write-tree"))
end

local function copy_entries(from: string, skip: { [string]: boolean }): string
	local listed_entries, list_err = host.list(from)
	if not listed_entries then
		error(("make_copy: cannot list %s: %s"):format(from, tostring(list_err)), 0)
	end
	local paths = {}
	for _, name in listed_entries do
		local bare = name:gsub("/$", "")
		if not skip[bare] then
			table.insert(paths, quoted(from .. "/" .. bare))
		end
	end
	return table.concat(paths, " ")
end

local function make_copy_forced(dir: string): { string }?
	local listed = host.sh({ "git", "ls-files", "-z", "--cached", "--ignored", "--exclude-standard" },
		{ cwd = host.cwd, timeout = 60, split = true, env = { LC_ALL = "C" } })
	if listed.timed_out or listed.signal or listed.omitted then
		error("git ls-files: " .. command_status(listed), 0)
	end
	if listed.code ~= 0 then
		if listed.code == 127 or (listed.code == 128 and listed.err:find("not a git repository", 1, true) ~= nil) then
			return nil
		end
		error("git ls-files: " .. trim(listed.err), 0)
	end
	local forced = {}
	for path in (listed.out :: string):gmatch("[^%z]+") do
		if files.optional(host.stat(dir .. "/" .. path)) then
			table.insert(forced, path)
		end
	end
	return if #forced > 0 then forced else nil
end

local function make_copy(agent: Agent)
	local dir = ("%s/%s-%d"):format(host.copies, agent.name, agent.runs)
	local run: AgentRun = { dir = dir }
	agent.run = run
	local top = copy_entries(host.cwd, { [".git"] = true, [".hx"] = true })
	local hx_dir = host.cwd .. "/.hx"
	local hx_st, hx_err = host.stat(hx_dir)
	if not hx_st and not files.is_not_found(hx_err) then
		error(("make_copy: cannot stat %s: %s"):format(hx_dir, tostring(hx_err)), 0)
	end
	local own = if hx_st then copy_entries(hx_dir, { log = true }) else nil
	local made = host.sh(("copy() { cp -a --reflink=auto -- \"$@\" 2>/dev/null || cp -a -- \"$@\"; }; "
		.. "mkdir -p %s && { [ -d %s/git ] || git init --quiet --bare %s/git; } && { [ -z %s ] || copy %s %s/; } && "
		.. "%s find %s -mindepth 2 -name .git -prune -exec rm -rf {} + && git init --quiet %s && : > %s.since")
		:format(quoted(dir), quoted(host.copies), quoted(host.copies), quoted(top), top, quoted(dir),
			if own then ("mkdir %s/.hx && { [ -z %s ] || copy %s %s/.hx/; } &&"):format(quoted(dir), quoted(own), own,
				quoted(dir)) else "", quoted(dir), quoted(dir), quoted(dir)), { timeout = 600 })
	if made.timed_out or made.signal or made.code ~= 0 then
		error(trim(made.out) ~= "" and trim(made.out) or command_status(made), 0)
	end
	run.forced = make_copy_forced(dir)
	local seed, index = host.copies .. "/seed.index", ("%s/%s.index"):format(host.copies, agent.name)
	local seed_st, seed_err = host.stat(seed)
	if seed_st then
		local seeded = host.sh({ "cp", "-f", seed, index })
		if seeded.timed_out or seeded.signal or seeded.code ~= 0 then
			error("cp seed index: " .. (trim(seeded.out) ~= "" and trim(seeded.out) or command_status(seeded)), 0)
		end
	elseif not files.is_not_found(seed_err) then
		error(("make_copy: cannot stat %s: %s"):format(seed, tostring(seed_err)), 0)
	end
	local stale = git_in(agent, { "ls-files", "-z", "--cached", "--ignored", "--exclude-standard" })
	if stale.code ~= 0 then
		error("git ls-files: " .. trim(stale.err), 0)
	end
	if stale.out ~= "" then
		local result = git_in(agent, { "update-index", "--force-remove", "-z", "--stdin" }, stale.out)
		if result.code ~= 0 then
			error("git update-index: " .. trim(result.err), 0)
		end
	end
	run.base = copy_tree(agent)
	local saved_seed = host.sh({ "cp", "-f", index, seed })
	if saved_seed.timed_out or saved_seed.signal or saved_seed.code ~= 0 then
		error("cp seed index: " .. (trim(saved_seed.out) ~= "" and trim(saved_seed.out) or command_status(saved_seed)), 0)
	end
end

local function moved(seen: { [string]: string }, from: string, to: string): { [string]: string }
	local rebased: { [string]: string } = {}
	for path, revision in seen do
		if path:sub(1, #from + 1) == from .. "/" then
			rebased[to .. path:sub(#from + 1)] = revision
		end
	end
	return rebased
end

local function left_out(agent: Agent, patched: { string }): { string }
	local dir = (agent.run :: AgentRun).dir
	local found = host.sh({ "find", ".", "-cnewer", dir .. ".since", "(", "-type", "f", "-o", "-type", "l", ")",
		"-print0" }, { cwd = dir, timeout = 600, split = true })
	if found.timed_out or found.signal or found.code ~= 0 then
		local detail = trim(found.err)
		error("find in copy: " .. (if detail ~= "" then detail else command_status(found)), 0)
	end
	if found.omitted then
		error("find in copy: output exceeded 16 MiB", 0)
	end
	local in_patch: { [string]: boolean } = {}
	for _, file in patched do
		in_patch[file] = true
	end
	local left, asked = {}, {}
	for found_path in found.out:gmatch("[^%z]+") do
		local path = found_path:gsub("^%./", "")
		if in_patch[path] then
			continue
		end
		if path:sub(1, 5) ~= ".git/" then
			table.insert(if path:sub(1, 4) == ".hx/" then left else asked, path)
		end
	end
	if #asked > 0 then
		local ignored = git_in(agent, { "check-ignore", "-z", "--stdin" }, table.concat(asked, "\0") .. "\0")
		if ignored.code > 1 then
			error("git check-ignore: " .. trim(ignored.err), 0)
		end
		for path in ignored.out:gmatch("[^%z]+") do
			table.insert(left, path)
		end
	end
	table.sort(left)
	return left
end

local function take_patch(agent: Agent): (string, string?, string?)
	local run = agent.run :: AgentRun
	local dir = run.dir
	local base = run.base :: string
	local final = copy_tree(agent)
	local changed = {}
	for path in copy_git(agent, "diff", "--name-only", "--no-renames", "-z", base, final):gmatch("[^%z]+") do
		table.insert(changed, path)
	end
	local lines = { "[it changed nothing in its copy that a patch carries]" }
	local patch: string? = nil
	if #changed > 0 then
		patch = dir .. ".patch"
		copy_git(agent, "diff", "--binary", "--full-index", "--no-color", "--no-ext-diff", "--no-textconv",
			"--src-prefix=a/", "--dst-prefix=b/", "--output=" .. patch, base, final)
		lines[1] = ("[its change, as a patch to %s: %s; git apply %s takes it into the project]"):format(
			preview_list(changed, M.agent_wrote_listed), patch, patch)
	end
	local left = left_out(agent, changed)
	if #left > 0 then
		table.insert(lines, ("[left out of the patch, since git ignores them or they are hx's own: %s]"):format(
			preview_list(left, M.agent_wrote_listed)))
	end
	local removed = host.sh(("chmod -R u+w %s 2>/dev/null; rm -rf %s %s.since"):format(quoted(dir), quoted(dir), quoted(dir)))
	agent.run = nil
	local cleanup_error: string? = nil
	if removed.timed_out or removed.signal or removed.code ~= 0 then
		local detail = trim(removed.out)
		cleanup_error = ("its copy could not be removed: %s; it is still in %s"):format(
			if detail ~= "" then detail else command_status(removed), dir)
	end
	return table.concat(lines, "\n"), patch, cleanup_error
end

local function last_words(steps: { Step }): string
	local said = #steps
	while said > 0 and not said_to_model(steps[said]) do
		said -= 1
	end
	return text_of(table.move(steps, said + 1, #steps, 1, {}))
end

local function work_init_live(agent: Agent)
	local parent_live = active_live()
	local child_scratch = make_scratch()
	if not agent.fresh then
		for k, v in parent_live.scratch do
			child_scratch[k] = v
		end
	end
	local child_live = make_live(child_scratch)
	child_live.spills = parent_live.spills
	child_live.subs = parent_live.subs
	child_live.turns = parent_live.turns
	if not agent.fresh then
		child_live.ext_cache = table.clone(parent_live.ext_cache)
	end
	local thread = coroutine.running()
	if thread then
		live_threads[thread] = child_live
	else
		root_live = child_live
	end
	local isolated = agent.mode ~= "shared"
	live.agent = { name = agent.name, run = agent.runs, isolated = isolated }
	live.usage = {}
	live.seen = if isolated then moved(agent.seen, "", host.cwd) else table.clone(agent.seen)
	live.wrote, live.shared_since = {}, if isolated then nil else file_clock()
	live.effort = agent.effort
	local tmpdir: string = host.env("TMPDIR") or ""
	live.liveness = if tmpdir ~= ""
		then { path = tmpdir .. "/" .. worker_liveness_filename(agent.name, agent.runs), phase = "starting", replies = 0, tools = 0 }
		else nil
end

local function work(agent: Agent, system: string, task: string): string
	local began = os.clock()
	work_init_live(agent)
	write_worker_liveness("starting", nil, nil)
	local talk = Conversation.new(agent.model or M.agent_model or M.model)
	talk.prompt_cache_key = agent.talk.prompt_cache_key
	talk.steps = table.clone(agent.talk.steps)
	sub_logs[talk] = sub_logs[agent.talk] or sub_log(agent.talk)
	talk:say(task)
	local limit: Allowance = agent.allowance or {}
	local seconds = agent.allowance and agent.allowance.seconds or M.agent_seconds
	local meter: Meter = {
		limit = limit,
		requests = 0,
		output = 0,
		known = 0,
		started = began,
		seconds_limit = math.min(seconds, M.agent_seconds),
	}
	live.meter = meter
	local artifacts: { [string]: string }? = nil
	local submission: string? = nil
	local ok, err = host.timed(math.min(seconds, M.agent_seconds), function()
		if agent.mode == "workspace" then
			live.skill_dirs = { ".hx/skills/", ".agents/skills/", ".claude/skills/" }
			system = M.system_prompt() .. "\n\nWork only in this temporary workspace. Return your results to the lead."
			if agent.artifacts then
				system ..= " Write these UTF-8 files before finishing: " .. table.concat(agent.artifacts, ", ")
			end
		end
		submission = M.turn(system, talk)
		if agent.artifacts then
			artifacts = workspace.collect(agent.artifacts)
		end
	end)
	if not ok then
		local was_owing = talk:state() == "owing"
		talk:abandon("the turn ended: " .. tostring(err))
		if not was_owing then
			save_or_warn(system, talk, sub_log(talk))
		end
	end
	local words = submission or last_words(talk.steps)
	return json.encode({
		steps = talk.steps,
		words = words,
		usage = live.usage,
		requests = meter.requests,
		complete = meter.known == meter.requests,
		reason = if err == "timeout" then "timeout" else meter.reason,
		artifacts = artifacts,
		wrote = live.wrote,
		seen = live.seen,
		seconds = os.clock() - began,
		error = if ok then nil else tostring(err),
	})
end

local function start(name: string, task: string): number
	local agent = fleet.agents[name]
	live.shared_since = live.shared_since or file_clock()
	if agent.fresh and agent.runs > 0 then
		agent.talk, agent.seen = Conversation.new(), {}
		sub_log(agent.talk)
	end
	agent.runs += 1
	progress(("  agent %s: %s"):format(agent.name, headline(task)))
	if agent.mode == "workspace" then
		local dir = ("%s/%s-%d"):format(host.copies, agent.name, agent.runs)
		agent.run = { dir = dir }
		return workspace.spawn(dir, agent.files :: { string }, work, agent, "", task)
	end
	if agent.mode == "copy" then
		make_copy(agent)
		fleet.copy_system = fleet.copy_system or agent_system(true)
		return host.spawn({ cwd = (agent.run :: AgentRun).dir }, work, agent, fleet.copy_system, task)
	end
	fleet.system = fleet.system or agent_system(false)
	return host.spawn(work, agent, fleet.system, task)
end

M.agent_wrote_listed = 20

local function trail(agent: Agent, files: { string }, change: string?): string
	local lines = {}
	if change then
		table.insert(lines, change)
	elseif #files > 0 then
		table.insert(lines, ("[wrote, with write and edit: %s]"):format(preview_list(files, M.agent_wrote_listed)))
	end
	local log = sub_logs[agent.talk]
	if log and host.stat(log) then
		table.insert(lines, ("[its conversation: %s]"):format(log))
	end
	return if #lines > 0 then table.concat(lines, "\n") .. "\n" else ""
end

type AgentUsage = { requests: number, input: number, cached: number, output: number, complete: boolean }
type Report =
	{ kind: "completed", usage: AgentUsage, report: string, text: string, patch: string?,
		artifacts: { [string]: string }? }
	| { kind: "failed", usage: AgentUsage, report: string, error: string, text: string?, patch: string?,
		reason: string? }
	| { kind: "cancelled", usage: AgentUsage, report: string, patch: string? }

local function finish_collect_copy(agent: Agent, copied: string?): (string?, string?, string?, string?)
	if agent.mode == "workspace" then
		local removed, why = workspace.remove(copied :: string)
		agent.run = nil
		if not removed then
			return nil, nil, nil, ("its workspace could not be removed: %s; it is still in %s"):format(
				tostring(why), tostring(copied))
		end
		return nil, nil, nil, nil
	end
	if agent.mode == "copy" then
		local taken, description, path, cleanup_error = pcall(take_patch, agent)
		if taken then
			return description, path, nil, cleanup_error
		end
		local patch_error = ("its copy could not be read: %s; it is still in %s"):format(
			tostring(description), tostring(copied))
		return "[" .. patch_error .. "]", nil, patch_error, nil
	end
	return nil, nil, nil, nil
end

local function finish_stopped(
	agent: Agent,
	returned: boolean,
	text: string,
	started: number,
	stopping: boolean,
	change: string?,
	patch: string?,
	cleanup_error: string?,
	usage: AgentUsage
): Report
	local touched = if agent.mode == "shared" then ", and may have changed files" else ""
	local cancelled = stopping and text == "terminated"
	local reason = if cancelled then "as you asked, " else ""
	local detail = if cancelled then "" else " (" .. (if returned then "its result could not be read" else text) .. ")"
	local report = ("[agent %s: stopped %safter %.0f s%s. It has the conversation it had before this task%s.]\n%s")
		:format(agent.name, reason, os.clock() - started, detail, touched, trail(agent, {}, change)):gsub("\n$", "")
	if cleanup_error then
		report ..= "\n[" .. cleanup_error .. "]"
	end
	if cancelled then
		return { kind = "cancelled", usage = usage, report = report, patch = patch }
	end
	return { kind = "failed", usage = usage, error = report, report = report, patch = patch }
end

type WorkerDone = {
	steps: { Step },
	words: string?,
	usage: { Count },
	requests: number,
	complete: boolean,
	reason: string?,
	artifacts: { [string]: string }?,
	wrote: { string }?,
	seen: { [string]: string }?,
	seconds: number,
	error: string?,
}

local function finish(name: string, returned: boolean, text: string, started: number, stopping: boolean): Report
	local agent = fleet.agents[name]
	local copied = if agent.run then agent.run.dir else nil
	local change, patch, patch_error, cleanup_error = finish_collect_copy(agent, copied)
	local done: WorkerDone? = nil
	local decode_err: string? = nil
	if returned then
		local decoded: any, err: string? = json.decode(text, host.chat_profile ~= nil)
		if type(decoded) == "table" and type(decoded.steps) == "table" then
			done = decoded
		else
			decode_err = err
		end
	end
	local usage: AgentUsage = { requests = 0, input = 0, cached = 0, output = 0, complete = false }
	if not done then
		local failed_text = if returned and decode_err then "its result could not be read: " .. decode_err else text
		return finish_stopped(agent, returned and decode_err == nil, failed_text, started, stopping, change, patch,
			cleanup_error, usage)
	end
	usage.requests, usage.complete = done.requests, done.complete
	if agent.mode == "copy" and fleet.copy_system then
		save_or_warn(fleet.copy_system, agent.talk, sub_log(agent.talk), { steps = done.steps })
	end
	if not agent.fresh then
		agent.talk.steps = done.steps
		local seen = if type(done.seen) == "table" then done.seen else {}
		agent.seen = if copied then moved(seen, copied, "") else seen
	end
	for _, count in done.usage do
		usage.input += count.input
		usage.cached += count.cached
		usage.output += count.output
		local mine = count_of(count.model)
		mine.replies += count.replies
		mine.input += count.input
		mine.cached += count.cached
		mine.output += count.output
	end
	local words = if type(done.words) == "string" then done.words else last_words(done.steps)
	local how, failure = ("done in %.0f s"):format(done.seconds), done.error or patch_error or cleanup_error
	if failure == "timeout" then
		local seconds = agent.allowance and agent.allowance.seconds or M.agent_seconds
		how = ("stopped at the %g s one run may take"):format(math.min(seconds, M.agent_seconds))
	elseif failure then
		how = ("failed after %.0f s: %s"):format(done.seconds, failure)
	end
	local report = ("[agent %s: %s]\n%s%s"):format(agent.name, how, trail(agent, done.wrote or {}, change),
		if words ~= "" then words else "(it said nothing)")
	if cleanup_error and cleanup_error ~= failure then
		report ..= "\n[" .. cleanup_error .. "]"
	end
	if failure then
		return { kind = "failed", usage = usage, text = words, error = failure, report = report, patch = patch,
			reason = done.reason }
	end
	return { kind = "completed", usage = usage, text = words, report = report, patch = patch,
		artifacts = done.artifacts }
end

local function lead_only()
	if live.agent then
		error("agents: an agent has no agents of its own", 0)
	end
end

local function find_isolated_liveness_path(agent: Agent, parent_tmp: string, filename: string): string?
	local run = agent.run
	if run and run.live_path then
		return run.live_path
	end
	local entries = host.list(parent_tmp)
	if not entries then
		return nil
	end
	local sorted = table.clone(entries)
	table.sort(sorted)
	for _, entry in sorted do
		local bare = entry:gsub("/$", "")
		if bare:match("^spawn%-") then
			local candidate = parent_tmp .. "/" .. bare .. "/" .. filename
			if host.stat(candidate) then
				if run then
					run.live_path = candidate
				end
				return candidate
			end
		end
	end
	return nil
end

local function read_worker_liveness(agent: Agent?, elapsed_secs: number): Liveness?
	if not agent then
		return nil
	end
	local parent_tmp: string = host.env("TMPDIR") or ""
	if parent_tmp == "" then
		return nil
	end
	local filename = worker_liveness_filename(agent.name, agent.runs)
	local path = if agent.mode == "shared"
		then parent_tmp .. "/" .. filename
		else find_isolated_liveness_path(agent, parent_tmp, filename)
	if not path then
		return nil
	end
	local raw = host.read(path)
	if not raw then
		return nil
	end
	local rec = json.decode(raw)
	if type(rec) ~= "table" or type(rec.ts) ~= "number" then
		return nil
	end
	local idle_secs = math.min(elapsed_secs, math.max(0, wall_now() - rec.ts))
	local phase: LivePhase = if rec.phase == "thinking" or rec.phase == "tool" or rec.phase == "idle"
		then rec.phase
		else "starting"
	return table.freeze({
		elapsed_secs = elapsed_secs,
		idle_secs = idle_secs,
		phase = phase,
		tool = if type(rec.tool) == "string" then rec.tool else nil,
		detail = if type(rec.detail) == "string" then rec.detail else nil,
		replies = if type(rec.replies) == "number" then rec.replies else 0,
		tools = if type(rec.tools) == "number" then rec.tools else 0,
	})
end

local function format_liveness_latest(info: Liveness): string
	return M.printable(utf8_prefix(info.detail or info.tool or info.phase, 50))
end

local function read_agent_liveness(name: string, elapsed_secs: number): Liveness?
	return read_worker_liveness(fleet.agents[name], elapsed_secs)
end

local function log_agent_heartbeat(name: string, elapsed: number)
	local info = read_worker_liveness(fleet.agents[name], elapsed)
	if info then
		progress(("  agent %s: still running (%.0fs elapsed, last activity %.0fs ago, %s)")
			:format(name, elapsed, info.idle_secs, format_liveness_latest(info)))
	else
		progress(("  agent %s: still running (%.0fs elapsed)"):format(name, elapsed))
	end
end

local create_scheduler: typeof(require("./ext/_agents")) = builtin("_agents")
local scheduler = create_scheduler(M, start, finish, lead_only, read_agent_liveness, log_agent_heartbeat)
type Handle = typeof(scheduler.send("", ""))
type Worker = { read name: string, read send: (Worker, string) -> Handle }
M.wait = scheduler.wait

function at_work(): { string }
	local names = {}
	for _, handle in scheduler.pending() do
		table.insert(names, handle.name)
	end
	table.sort(names)
	return names
end

local mode_labels: { [AgentMode]: string } = {
	shared = "in the project",
	copy = "in a copy",
	workspace = "in a workspace",
}
local valid_efforts: { [string]: boolean } = { low = true, medium = true, high = true, xhigh = true }
local deepseek_efforts: { [string]: boolean } = { minimal = true, max = true, ultra = true }

local function is_valid_agent_name(name: unknown): boolean
	return type(name) == "string" and name:match("^[%w_%-]+$") ~= nil and #name <= 40
end

type AgentOptions = {
	copy: boolean?, model: string?, effort: string?, fresh: boolean?, fork: boolean?,
	workspace: { files: { string } }?, artifacts: { string }?, allowance: Allowance?,
}
local AGENT_OPTIONS = {
	copy = "any", fork = "any", fresh = "any", model = "any", effort = "any",
	workspace = "any", artifacts = "any", allowance = "any",
}
local TASK_OPTIONS = table.clone(AGENT_OPTIONS) :: { [string]: string }
TASK_OPTIONS.name, TASK_OPTIONS.task, TASK_OPTIONS.stop = "string", "string", "boolean"
local WORKSPACE_OPTIONS = { files = "any" }

local function validate_agent(name: string, options: AgentOptions)
	local agent = fleet.agents[name]
	assert(options.copy == nil or type(options.copy) == "boolean", "copy must be a boolean")
	if agent and options.copy ~= nil and (agent.mode == "workspace" or options.copy ~= (agent.mode == "copy")) then
		error(("agents: %s works %s, as its first task set; an agent keeps that, so give the other way of "
			.. "working to a new name"):format(name, mode_labels[agent.mode]), 0)
	end
	assert(options.fresh == nil or type(options.fresh) == "boolean", "fresh must be a boolean")
	if agent and options.fresh ~= nil then
		assert(agent.fresh == options.fresh, "agent fresh mode already set")
	end
	assert(options.fork == nil or type(options.fork) == "boolean", "fork must be a boolean")
	if options.fork then
		assert(options.fresh ~= true and options.workspace == nil, "fork cannot be combined with fresh or workspace")
	end
	if agent and options.fork ~= nil then
		assert(agent.fork == options.fork, "agent fork mode already set")
	end
	if options.workspace ~= nil then
		assert(type(options.workspace) == "table" and options.copy == nil and options.fresh ~= false,
			"workspace requires fresh execution and cannot be combined with copy")
		check_options("agent workspace", options.workspace, WORKSPACE_OPTIONS)
		assert(not agent or agent.mode == "workspace", "agent workspace already set")
		workspace.validate(options.workspace.files, if agent then agent.files else nil)
	end
	if options.artifacts ~= nil then
		assert(options.workspace ~= nil, "artifacts require a workspace")
		assert(not agent or agent.artifacts, "agent artifacts already set")
		workspace.validate(options.artifacts, if agent then agent.artifacts else nil)
	end
	if options.allowance ~= nil then
		assert(type(options.allowance) == "table", "expected an allowance")
		for key, value in options.allowance :: any do
			assert(key == "seconds" or key == "requests" or key == "output_tokens", "unknown allowance")
			assert(type(value) == "number" and value > 0 and value < math.huge
				and (key == "seconds" or value % 1 == 0), "invalid allowance: " .. key)
		end
	end
	if agent then
		local limit, fixed = options.allowance, agent.allowance
		assert(not limit or fixed and limit.seconds == fixed.seconds and limit.requests == fixed.requests
			and limit.output_tokens == fixed.output_tokens, "agent allowance already set")
	end
	assert(options.model == nil or type(options.model) == "string" and options.model:find("%S"), "invalid agent model")
	local effort = options.effort
	assert(effort == nil or valid_efforts[effort] or (host.provider == "deepseek" and deepseek_efforts[effort]),
		"invalid agent effort")
	if agent then
		assert(not options.model or options.model == agent.model, "agent model already set")
		assert(effort == nil or effort == agent.effort, "agent effort already set")
	end
end

local function named_agent(name: string, config: AgentOptions): Worker
	local agent = fleet.agents[name]
	if agent then
		return agent.worker
	end
	local talk: Conversation
	if config.fork and live.talk then
		local source: { Step } = if live.stage then live.stage.draft else live.talk.steps
		local upto = if live.stage then #source else context.active_turn_start(source) - 1
		if upto > 0 then
			local seed = Conversation.new()
			seed.steps = table.move(source, 1, upto, 1, {})
			local last = seed.steps[#seed.steps]
			if last and last.type == "user_input" then
				seed.steps[#seed.steps] = { type = "user_input", content = table.clone(last.content :: { Part }) }
			end
			seed:say(M.agent_fork_prompt)
			talk = seed
		else
			talk = Conversation.new()
		end
	else
		talk = Conversation.new()
	end
	sub_log(talk)
	local worker = table.freeze({
		name = name,
		send = function(_: Worker, task: string) return scheduler.send(name, task) end,
	})
	local mode: AgentMode = if config.workspace then "workspace" elseif config.copy then "copy" else "shared"
	fleet.agents[name] = {
		name = name, worker = worker, talk = talk, mode = mode, model = config.model, effort = config.effort,
		runs = 0, seen = {},
		fresh = config.fresh == true or mode == "workspace",
		fork = config.fork == true,
		files = if config.workspace then table.clone(config.workspace.files) else nil,
		artifacts = if config.artifacts then table.clone(config.artifacts) else nil,
		allowance = if config.allowance then table.clone(config.allowance) else nil,
	}
	table.insert(fleet.names, name)
	return worker
end

function M.agent(name: string, options: AgentOptions?): Worker
	lead_only()
	assert(is_valid_agent_name(name), "invalid agent name")
	check_options("agent", options, AGENT_OPTIONS)
	local config: AgentOptions = options or {}
	validate_agent(name, config)
	return named_agent(name, config)
end

table.insert(M.functions, {
	name = "agent",
	lead = true,
	usage = 'agent(name, {copy?, fork?, model?, effort?, fresh?, workspace={files}, artifacts?, allowance={requests?, output_tokens?, seconds?}}?) -> named worker. For separate waits use '
		.. 'r = agent("parser"):send(task), then r:wait(seconds?), wait.any({r, s}, seconds?) or wait.all({r, s}, seconds?). '
		.. 'Keep handles in globals across calls. Results have id, name, kind (completed, failed, cancelled), report, '
		.. 'usage (requests, input, cached, output, complete) and optional text, error, patch, artifacts, reason. '
		.. 'fork seeds the worker with a snapshot of completed turns from your conversation. '
		.. 'fresh resets history each send. workspace stages only the listed files, implies fresh and requires artifacts as UTF-8 text. '
		.. 'all returns results in input order. Timeout returns nil. Zero polls without starting queued work. Waits are repeatable. '
		.. 'r:status() returns frozen state and live elapsed/idle activity. r:cancel() asks to stop. Wait before reusing a worker.',
	run = M.agent,
})

local reports: { [Handle]: boolean } = {}

type Task = AgentOptions & { name: string, task: string?, stop: boolean? }
local function checked_tasks(tasks: any): { Task }
	check("agents", tasks, 1, "tasks", "table", true)
	if not tasks then
		return {}
	end
	if type(tasks.name) == "string" and (type(tasks.task) == "string" or tasks.stop == true) then
		tasks = { tasks }
	end
	local seen, count = {}, 0
	for i, item in pairs(tasks) do
		if type(i) ~= "number" or i % 1 ~= 0 or i < 1 or i > #tasks then
			error('agents: tasks is a list, as in agents({ { name = "parser", task = "..." } })', 0)
		end
		count += 1
		local stop = type(item) == "table" and item.stop == true
		if stop and item.task ~= nil then
			error(("agents: task %d has a task and stop = true; send one or the other"):format(i), 0)
		end
		if type(item) ~= "table" or type(item.name) ~= "string" or not (stop or type(item.task) == "string") then
			error(('agents: task %d must be a table { name = "...", task = "..." }'):format(i), 0)
		end
		local name: string, task: string? = item.name, item.task
		if item.copy ~= nil and (type(item.copy) ~= "boolean" or stop) then
			error(("agents: task %d: copy = true goes with a task, as in { name = %q, task = \"...\", copy = true }")
				:format(i, name), 0)
		end
		if not is_valid_agent_name(name) then
			error(("agents: task %d: a name is up to 40 letters, digits, _ and -, not %q"):format(i, name), 0)
		end
		if task and task:match("^%s*$") then
			error(("agents: the task for %s is empty"):format(name), 0)
		end
		if seen[name] then
			error(("agents: %s is given two tasks in one call; an agent takes one at a time"):format(name), 0)
		end
		seen[name] = true
		check_options("agents", item, TASK_OPTIONS)
		validate_agent(name, item)
		local busy = scheduler.current(name)
		if busy and not stop then
			error(("agents: %s is still at work on its last task. Wait for its report, with agents() and no "
				.. "tasks, before you send it more, or stop it with { name = %q, stop = true }."):format(name, name), 0)
		elseif stop and not busy then
			error(("agents: %s is not at work, so there is nothing to stop"):format(name), 0)
		end
	end
	assert(count == #tasks, "agents: tasks is a list without gaps")
	return tasks
end

table.insert(M.functions, {
	name = "agents",
	lead = true,
	usage = "agents(tasks) -> text: gives each task to an agent and returns the agents' reports. An agent is a "
		.. "model with a conversation of its own, at work in this directory with these functions; all of them work "
		.. 'at the same time. tasks is a list of { name = "...", task = "..." }. An agent knows nothing of your '
		.. "conversation: its task has to say all it needs, the files to change, what to leave alone and how to "
		.. "check the work. Agents at work together must not write the same files. With copy = true in a task, its "
		.. "agent works alone in a fresh copy of the project, and its report gives its changes as a patch you take "
		.. "with git apply or leave: for ideas that compete, or that would write the same files. The copy goes when "
		.. "it reports, and the agent's next task starts from a fresh copy of the project as it then is, so apply a "
		.. "patch before you send work on it back; an agent keeps working in a copy, or not, as its first task set. A task for a name that already "
		.. "has an agent goes to that agent as your next message to it, with all it did still in its "
		.. "conversation: that is how work goes back to be fixed. The call returns after a few minutes at most, "
		.. "with the reports so far and the names of the agents still at work; agents() with no tasks waits for "
		.. "those. { name = \"...\", stop = true } stops an agent at work, which keeps the conversation it had before that task. A report "
		.. "names the files the agent wrote and, when the project keeps logs, the file its whole conversation "
		.. "is in, to read when the report leaves something out.",
	run = function(tasks: any): string
		lead_only()
		for _, send in ipairs(checked_tasks(tasks)) do
			if send.task then
				reports[named_agent(send.name, send):send(send.task)] = true
			else
				local handle = assert(scheduler.current(send.name))
				reports[handle] = true
				handle:cancel()
			end
		end
		local pending = scheduler.pending()
		for _, handle in pending do
			reports[handle] = true
		end
		M.wait.all(pending)
		local handles: { Handle } = {}
		for handle in reports do
			table.insert(handles, handle)
		end
		table.sort(handles, function(a: Handle, b: Handle) return a.id < b.id end)
		local lines: { string } = {}
		local busy = 0
		for _, handle in handles do
			local result, started = scheduler.status(handle)
			if result then
				table.insert(lines, result.report)
				reports[handle] = nil
			else
				busy += 1
				if started then
					local elapsed = math.max(0, os.clock() - started)
					local info = if elapsed >= M.agent_liveness_after_secs
						then read_worker_liveness(fleet.agents[handle.name], elapsed)
						else nil
					if info then
						table.insert(lines, ("[agent %s: still at work, %.0f s so far, last activity %.0f s ago (%s)]")
							:format(handle.name, elapsed, info.idle_secs, format_liveness_latest(info)))
					else
						table.insert(lines, ("[agent %s: still at work, %.0f s so far]"):format(handle.name, elapsed))
					end
				else
					table.insert(lines, ("[agent %s: waiting for one of the %d places at work]"):format(handle.name, math.max(M.agent_limit, 1)))
				end
			end
		end
		if busy > 0 then
			table.insert(lines, "agents() with no tasks waits for the agents still at work.")
		elseif #lines == 0 then
			local names = fleet.names
			return if #names > 0
				then "No agent is at work, and you have every report. Your agents so far: " .. table.concat(names, ", ") .. "."
				else "You have no agents yet: give agents a list of tasks."
		end
		return table.concat(lines, "\n\n")
	end,
})

local function selected_workflow(): Skill?
	local raw = M.workflow
	if not raw then
		return nil
	end
	local name = trim(raw)
	if name == "" then
		return nil
	end
	local found = match_skills(M.skills(), name)
	if #found == 1 then
		return found[1]
	elseif #found > 1 then
		error(("the workflow %s matches several skills; name one exactly"):format(name), 0)
	end
	error(("the workflow %s needs a skill of that name, and there is none"):format(name), 0)
end

function M.lead_prompt(skill: Skill?): string?
	local selected = skill or selected_workflow()
	if not selected then
		return nil
	end
	return ("# Workflow\n\nThis session follows the %s workflow, whatever the task: its instructions are below, already "
		.. "loaded, and they are yours to follow from the first step.\n\n%s"):format(selected.name, instructions(selected))
end

local function initialize(skill: Skill)
	local path = skill.dir .. "init.luau"
	local source: string?
	if skill.builtin then
		source = host.initializers[skill.builtin]
		path = "hx/skills/" .. skill.builtin .. "/init.luau"
	elseif files.optional(host.stat(path)) then
		local text, err = host.read(path)
		source = assert(text, err)
	end
	if source then
		local chunk, err = host.load(source, "=" .. path)
		local load_init: () -> any = assert(chunk, err)
		local init = load_init()
		assert(type(init) == "function", path .. " must return an initializer function")
		local apply = init :: (any) -> ()
		apply(M)
	end
end

local function report()
	local used: { Count } = live.usage
	if #used == 0 then
		used = { { model = M.model, replies = 0, input = 0, cached = 0, output = 0 } }
	end
	for _, usage in used do
		progress(("[%s%d replies, %d tokens in (%d read from cache), %d out]"):format(
			#used > 1 and usage.model .. ": " or "", usage.replies, usage.input, usage.cached, usage.output))
	end
end

local PASTE_ON, PASTE_OFF = "\27[?2004h", "\27[?2004l"
local PASTE_START, PASTE_END = "\27[200~", "\27[201~"

function M.read_message(read: () -> string?): string?
	local line = read()
	if not line or not line:find(PASTE_START, 1, true) then
		return line
	end
	local lines = { line }
	while not line:find(PASTE_END, 1, true) do
		line = read()
		if not line then
			break
		end
		table.insert(lines, line)
	end
	return (table.concat(lines, "\n"):gsub("\27%[20[01]~", ""))
end

function M.resume_log(named: string): string
	if named ~= "last" then
		local logged = ".hx/log/" .. named
		if not named:find("/", 1, true) and not host.read(named) and host.read(logged) then
			return logged
		end
		return named
	end
	local newest: string? = nil
	local newest_seconds, newest_nanos = -math.huge, 0
	for _, name in files.optional(host.list(".hx/log")) or {} do
		if name:match("%.json$") and not name:match("%-sub%-%d+%.json$") then
			local epoch: string?, fraction: string? = name:match("^%d+%-%d+%-t(%d+)n(%d+)x%w+%.json$")
			local seconds: number, nanos: number
			if epoch and fraction then
				seconds, nanos = tonumber(epoch) :: number, tonumber(fraction) :: number
			else
				local stat = files.optional(host.stat(".hx/log/" .. name))
				if not stat then
					continue
				end
				seconds = math.floor(stat.mtime)
				nanos = (stat.mtime - seconds) * 1e9
			end
			if not newest or seconds > newest_seconds or (seconds == newest_seconds
				and (nanos > newest_nanos or (nanos == newest_nanos and name > newest))) then
				newest, newest_seconds, newest_nanos = name, seconds, nanos
			end
		end
	end
	if not newest then
		error("--resume last: .hx/log holds no conversation; one is saved there when the project has .hx/", 0)
	end
	return ".hx/log/" .. newest
end

function M.resumed(talk: Conversation, named: string): string?
	local path = M.resume_log(named)
	local saved, decode_err = json.decode(or_raise(host.read(path)), host.chat_profile ~= nil)
	if type(saved) ~= "table" or type(saved.steps) ~= "table" then
		local why = if decode_err then ": " .. tostring(decode_err) else ""
		error(("--resume: %s is not a conversation hx saved%s"):format(path, why), 0)
	end
	assert(saved.chat_profile == host.chat_profile, "--resume requires the original ChatGPT profile and provider")
	if host.chat_profile and type(saved.prompt_cache_key) == "string" then
		talk.prompt_cache_key = saved.prompt_cache_key
	end
	local date = saved.started_on
	if M.provider.stable_prefix and type(date) == "string" and string.match(date, "^%d%d%d%d%-%d%d%-%d%d$") then
		started_on = date
	end
	talk.steps = saved.steps
	if host.permission_resume and type(saved.seen) == "table" then
		for file, revision in saved.seen do
			if type(file) == "string" and type(revision) == "string" then
				live.seen[file] = revision
			end
		end
	end
	if host.permission_resume and type(saved.replies) == "number" and saved.replies >= 0
		and math.floor(saved.replies) == saved.replies
	then
		talk.replies = saved.replies
	end
	local problem = talk:problem()
	if problem then
		error(("--resume: %s cannot be gone on from: %s"):format(path, problem), 0)
	end
	talk:abandon("the session ended before this call was answered")
	progress(("hx: going on from %s, %d steps"):format(path, #talk.steps))
	return if type(saved.system) == "string" then saved.system else nil
end

local function lead_turn(system: string, talk: Conversation, task: string)
	local before_turn = M.before_turn
	local context = if before_turn then before_turn(task) else nil
	if context ~= nil and type(context) ~= "string" then
		error(("before_turn must return nil or text to add, not a %s"):format(type(context)), 0)
	end
	talk:say(task)
	if context and context ~= "" then
		talk:say(context)
	end
	talk.replies = nil
	M.turn(system, talk)
end

local function announce_permission_resume(talk: Conversation)
	talk:say("hx restarted with the access the user approved: " .. host.permission_resume
		.. ". The denied call was not replayed. Continue the task.")
end

local function attach_permission_hooks(system: string, talk: Conversation, state: { restarting: boolean })
	if not host.file_permission then
		return
	end
	talk.permission = {
		before_answer = function()
			host.file_permission("watch")
		end,
		after_answer = function(replies: number): boolean
			local granted = host.file_permission("ask", log_path)
			if granted then
				local interrupted = at_work()
				if #interrupted > 0 then
					talk:say("Access restart interrupts outstanding requests: " .. table.concat(interrupted, ", ")
						.. ". Review partial edits before starting fresh agents. Old request handles are gone.")
				end
				local saved, why = save(system, talk, log_path, { restart_replies = replies })
				if not saved then
					host.log(M.printable("hx: cannot save the conversation for restart: " .. tostring(why)))
				else
					state.restarting = host.file_permission("commit") == true
				end
			elseif granted == false then
				talk:say("The user declined the access request. Do not ask again for that path; report the denial and stop.")
			end
			return state.restarting
		end,
	}
end

local function main_noninteractive(system: string, talk: Conversation, task: string, state: { restarting: boolean }): number
	local ok, err
	if host.permission_resume and talk:state() == "ready" then
		announce_permission_resume(talk)
		ok, err = host.try(M.turn, system, talk)
	else
		if task == "" then
			local lines = {}
			for line in host.input do
				table.insert(lines, line)
			end
			task = table.concat(lines, "\n")
		end
		if task:match("^%s*$") then
			error('no task: give it as arguments, as in hx "fix the tests", or on stdin', 0)
		end
		ok, err = host.try(lead_turn, system, talk, task)
	end
	if not state.restarting then
		save_or_warn(system, talk, log_path)
		report()
	end
	if not ok then
		error(err, 0)
	end
	return 0
end

local function main_interactive(system: string, talk: Conversation, state: { restarting: boolean }): number
	local function run_turn(fn: (...any) -> (), ...: any)
		local ok, err = host.try(fn, system, talk, ...)
		if not ok then
			if err == "terminated" then
				save_or_warn(system, talk, log_path)
				host.log(PASTE_OFF)
				error(err, 0)
			end
			if err == "interrupted" then
				talk:abandon("interrupted by the user")
				host.log("[interrupted]")
			else
				talk:abandon("the turn failed: " .. tostring(err))
				host.log(M.printable("[the turn failed: " .. tostring(err) .. "]"))
			end
		end
		if not state.restarting then
			save_or_warn(system, talk, log_path)
		end
	end

	progress(("hx: %s in %s. Ctrl-C stops a turn, Ctrl-D leaves."):format(M.model, host.cwd :: string))
	if host.permission_resume and talk:state() == "ready" then
		announce_permission_resume(talk)
		run_turn(M.turn)
	end
	while not state.restarting do
		local prompt = PASTE_ON .. "> "
		local read_ok, line = host.try(M.read_message, function()
			local text = host.input(prompt)
			prompt = ""
			return text
		end)
		if not read_ok then
			host.log(PASTE_OFF)
			error(line, 0)
		end
		if not line then
			break
		end
		if not line:match("^%s*$") then
			run_turn(lead_turn, line)
		end
	end
	host.log(PASTE_OFF)
	if not state.restarting then
		report()
	end
	return 0
end

function M.main(): number
	local workflow = selected_workflow()
	if workflow then
		initialize(workflow)
	end
	if not host.model_explicit and M.model == host.model and M.default_model then
		M.model = M.default_model
	end
	if M.workflow_main ~= nil then
		assert(type(M.workflow_main) == "function", "M.workflow_main must be a function")
		return M.workflow_main()
	end
	local talk = Conversation.new()
	local saved_system = if host.resume then M.resumed(talk, host.resume) else nil
	local base = M.system_prompt()
	fleet.base = base
	local system = base
	local lead = M.lead_prompt(workflow)
	if lead then
		system ..= "\n\n" .. lead
	end
	if host.permission_resume and saved_system then
		system = saved_system
	end
	talk.on_answer = function()
		save_or_warn(system, talk, log_path)
	end
	local state = { restarting = false }
	attach_permission_hooks(system, talk, state)
	if not host.interactive then
		return main_noninteractive(system, talk, table.concat(host.args, " "), state)
	end
	return main_interactive(system, talk, state)
end

return M
