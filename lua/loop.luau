--!strict

type Part = { type: string, text: string?, data: string?, mime_type: string? }
type Step = {
	type: string,
	content: { Part }?,
	id: string?,
	name: string?,
	arguments: any,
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
type Function = { name: string, usage: string, run: (...any) -> ...any, lead: boolean? }
type Schema = { type: string?, properties: { [string]: any }?, required: { string }? }
type Tool = {
	name: string,
	description: string | () -> string,
	parameters: Schema?,
	run: ({ [string]: any }) -> (string, boolean?, { Part }?),
}
type Skill = { name: string, description: string, dir: string, path: string, hidden: boolean, source: string? }

local M = {}

M.model = host.model
M.max_replies = 200
M.finish_retries = 2
M.before_turn = nil :: ((string) -> string?)?
M.before_finish = nil :: ((Reply, string) -> string?)?
M.finish_feedback = "Your last reply was not shown to the user: a check this project runs on a final reply "
	.. "sent it back, saying:\n\n%s\n\nDeal with that, then write your final reply again in full, since the user "
	.. "has seen none of the last one."
M.compact_at = 150000
M.output_limit = 30000
M.call_seconds = 600
M.request_seconds = 900
M.max_output_tokens = nil :: number?
M.effort = host.effort :: string?
M.repeat_reminders = { 3, 5, 8 }

type Repeats = { counts: { [string]: number }, worst: { call: string, count: number }? }
type Count = { model: string, replies: number, input: number, cached: number, output: number }
local live: {
	usage: { Count },
	spills: number,
	subs: number,
	turns: number,
	ext_cache: { [string]: { source: string, value: any } },
	wrappers: { [Function]: (...any) -> ...any },
	repeats: Repeats,
	printed: { string }?,
	agent: { name: string, run: number, copy: boolean }?,
	seen: { [string]: string },
	wrote: { string },
	shared_since: number?,
	images: { Part }?,
} = {
	usage = {},
	spills = 0,
	subs = 0,
	turns = 0,
	ext_cache = {},
	wrappers = {},
	repeats = { counts = {}, worst = nil },
	printed = nil,
	agent = nil,
	seen = {},
	wrote = {},
	shared_since = nil,
	images = nil,
}
setmetatable(live.wrappers, { __mode = "k" })

local function progress(text: string)
	if not host.quiet then
		local agent = live.agent
		if agent then
			local head = ("[%s] "):format(agent.name)
			text = head .. text:gsub("^%s+", ""):gsub("\n", "\n" .. head)
		end
		host.log(M.printable(text))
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
	local where: string = if path and host.write(path, text) then "; the whole output is in " .. path else ""
	return head .. (head:sub(-1) == "\n" and "" or "\n")
		.. ("[... %d bytes omitted%s ...]\n"):format(#text - #head - #tail, where) .. tail
end

M.printable = host.printable :: (string) -> string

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

local function as_json(value: any): string?
	local ok, text = pcall(json.encode, value == nil and json.null or value)
	return ok and text or nil
end

local function digest(text: string): string
	if #text <= 256 then
		return text
	end
	local data, hash, tail = buffer.fromstring(text), 0, #text - #text % 4
	for at = 0, tail - 4, 4 do
		hash = (hash * 65599 + buffer.readu32(data, at)) % 4294967291
	end
	for at = tail, #text - 1 do
		hash = (hash * 65599 + buffer.readu8(data, at)) % 4294967291
	end
	return ("%d:%d"):format(#text, hash)
end

local function counted(fn: Function): (...any) -> ...any
	return function(...)
		local results = table.pack(fn.run(...))
		local result = results[1]
		local text: string? = nil
		if result ~= "[exit 0]" then
			text = if type(result) == "string" then result else as_json(result)
		end
		if not text then
			return table.unpack(results, 1, results.n)
		end
		local args = {}
		for i = 1, select("#", ...) do
			local value = (select(i, ...))
			args[i] = as_json(value) or tostring(value)
		end
		local call = ("%s(%s)"):format(fn.name, table.concat(args, ", "))
		local key = digest(call) .. "\0" .. digest(text)
		local repeats = live.repeats
		local count = (repeats.counts[key] or 0) + 1
		repeats.counts[key] = count
		if not repeats.worst or count > repeats.worst.count then
			repeats.worst = { call = call, count = count }
		end
		return table.unpack(results, 1, results.n)
	end
end

local function capture_print(...: any)
	local parts = table.pack(...)
	for i = 1, parts.n do
		parts[i] = tostring(parts[i])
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
	setmetatable(view, table.freeze({
		__index = function(_, key: any): any
			if name == "host" and private_host_keys[key] then
				return nil
			end
			local mine = if own and type(key) == "string" then own[key] else nil
			if mine ~= nil then
				return mine
			end
			return real[key]
		end,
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

local stat_before_read: ((string) -> (string, { type: string, mtime: number, revision: string, target: string? }?))? = nil

local function host_view_parts(real: { [any]: any }, fresh_globals: () -> any, trace: boolean): { [string]: any }
	local parts: { [string]: any } = {
		log = function(text: any, ...: any)
			if not trace and type(text) == "string" and live.agent then
				local head = ("[%s] "):format(live.agent.name)
				text = head .. text:gsub("^%s+", ""):gsub("\n", "\n" .. head)
			end
			return real.log(if type(text) == "string" then M.printable(text) else text, ...)
		end,
		input = function(prompt: any, ...: any)
			return real.input(if type(prompt) == "string" then M.printable(prompt) else prompt, ...)
		end,
		load = function(source: any, name: any, env: any, ...: any)
			return real.load(source, name, if env == nil then fresh_globals() else env, ...)
		end,
		read = function(path: any, ...: any)
			if trace and type(path) == "string" then
				progress("  read " .. M.printable(path))
			end
			local key: string?, stat: { revision: string }? = nil, nil
			if type(path) == "string" and stat_before_read then
				key, stat = stat_before_read(path)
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
		parts.sh = function(command: any, ...: any)
			if not host.quiet then
				local shown = sh_headline(command)
				if shown then
					progress("  sh " .. shown)
				end
			end
			return real.sh(command, ...)
		end
		parts.write = function(path: any, ...: any)
			if type(path) == "string" then
				progress("  write " .. M.printable(path))
			end
			return real.write(path, ...)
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
	return parts
end

local views: { [any]: any } = {}
local host_views: { [boolean]: any } = {}

local function offered(fn: Function): boolean
	return not (fn.lead and live.agent)
end

local function make_lookup(trace: boolean): (any, string) -> any
	local function resolve(env: any, name: string): any
		for _, fn in M.functions do
			if fn.name == name and offered(fn) then
				local wrapper = live.wrappers[fn] or counted(fn)
				live.wrappers[fn] = wrapper
				return wrapper
			end
		end
		if name == "print" then
			return capture_print
		elseif name == "pairs" then
			return function(value: any): ...any
				if is_view[value] then
					return getmetatable(value).__iter(value)
				end
				return pairs(value)
			end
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
			local view = host_views[trace]
			if not view then
				view = read_only(name, value, host_view_parts(value, function(): any
					return setmetatable({}, { __index = resolve })
				end, trace))
				host_views[trace] = view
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

local lookup = make_lookup(true)
local builtin_lookup = make_lookup(false)

function M.ext(name: string): any
	if type(name) ~= "string" or not name:match("^[%w_%-]+$") then
		error("an extension name is letters, digits, _ and -", 0)
	end
	local own: string?, err: string? = host.read(ext_dir .. name .. ".luau")
	local built_in: string? = if own then nil else host.extensions[name]
	local source = own or built_in
	if not source then
		error("no extension " .. name .. ": " .. tostring(err), 0)
	end
	local cached = live.ext_cache[name]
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
	live.ext_cache[name] = { source = source, built_in = is_built_in, value = value }
	return value
end

local function extension_index(): { string }
	local lines, own = {}, {}
	local function add(name: string, source: string, mark: string)
		if name:sub(1, 1) ~= "_" then
			table.insert(lines, ("- %s%s: %s"):format(name, mark, source:match("^%-%-%s*([^\n]*)") or "(no description)"))
		end
	end
	for _, file in host.list(ext_dir) or {} do
		local name = file:match("^([%w_%-]+)%.luau$")
		if name then
			own[name] = true
			add(name, host.read(ext_dir .. file) or "", "")
		end
	end
	local names = {}
	local keyed = { exa = host.endpoints.exa, web = host.endpoints.exa }
	for name in host.extensions do
		if keyed[name] ~= false then
			table.insert(names, name)
		end
	end
	table.sort(names)
	for _, name in names do
		if not own[name] then
			add(name, host.extensions[name], " (built in)")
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
			})
		end
	end
	for _, dir in M.skill_dirs do
		for _, entry in host.list(dir) or {} do
			local dir_name: string? = entry:match("^(.+)/$")
			if dir_name then
				local path = dir .. dir_name .. "/SKILL.md"
				local text: string? = host.read(path)
				if text then
					add(text, dir_name, dir .. dir_name .. "/", path, nil)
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

local function cut(text: string, limit: number): string
	text = text:gsub("%s+", " ")
	local length = utf8.len(text)
	if length and length > limit then
		text = text:sub(1, utf8.offset(text, limit + 1) - 1) .. " ..."
	elseif not length and #text > limit then
		text = text:sub(1, limit) .. " ..."
	end
	return text
end

local function skill_line(skill: Skill): string
	local description = skill.description ~= "" and cut(skill.description, M.skill_description_limit)
		or "(no description)"
	return ("- %s%s: %s"):format(skill.name, skill.source and " (built in)" or "", description)
end

M.skill_files_shown = 30

local function skill_files(dir: string): { string }
	local files = {}
	local function walk(path: string, depth: number)
		for _, entry in host.list(path) or {} do
			if #files >= M.skill_files_shown then
				return
			end
			if entry:sub(-1) == "/" then
				if depth < 3 then
					walk(path .. entry, depth + 1)
				end
			elseif path .. entry ~= dir .. "SKILL.md" then
				table.insert(files, path .. entry)
			end
		end
	end
	walk(dir, 1)
	return files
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

function M.skill(name: string?): string
	local skills = M.skills()
	if #skills == 0 then
		return "There are no skills. A skill is a directory with a SKILL.md, looked for in "
			.. table.concat(M.skill_dirs, ", ") .. "."
	end
	local found = if name then match_skills(skills, name) else {}
	if #found == 1 then
		local skill = found[1]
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
	elseif #found > 1 then
		local lines = { ("Several skills have a name like %q; load one by its exact name:"):format(name) }
		for _, skill in found do
			table.insert(lines, skill_line(skill) .. " (" .. skill.path .. ")")
		end
		return table.concat(lines, "\n")
	end

	local listed = listed_skills()
	local lines = { if name then ("No skill is named %q."):format(name) else "The skills:" }
	if #listed == 0 then
		return if name then lines[1] else "No skill is listed."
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

function M.tree(paths: { string }, limit: number): string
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

	local lines: { string } = {}
	local function walk(dir: Dir, indent: string)
		for i, name in dir.names do
			if #lines == limit then
				table.insert(lines, ("... and %d more"):format(#dir.names - i + 1))
				return
			end
			local sub = dir.dirs[name]
			local line = indent .. (M.printable(name):gsub("%s+", " "))
			if not sub then
				table.insert(lines, line)
			elseif open[sub] then
				table.insert(lines, line .. "/")
				walk(sub, indent .. "  ")
			elseif sub.files > 0 then
				table.insert(lines, ("%s/ (%d %s)"):format(line, sub.files, sub.files == 1 and "file" or "files"))
			else
				table.insert(lines, line .. "/")
			end
		end
	end
	walk(root, "")
	return table.concat(lines, "\n")
end

local function git_files(): { string }?
	local result = host.sh('git ls-files -z --cached --others --exclude-standard 2>/dev/null >"$TMPDIR/hx-files"',
		{ timeout = 10 })
	local text: string? = result.code == 0 and host.read((host.env("TMPDIR") or "") .. "/hx-files") or nil
	local files = {}
	for _, path in (text or ""):split("\0") do
		if path ~= "" then
			table.insert(files, path)
		end
	end
	return #files > 0 and files or nil
end

function M.layout(): string?
	if M.layout_lines < 1 then
		return nil
	end
	local files = git_files()
	if files then
		return ("# Project layout\n\nThe project's files as this session starts, %d in all, as git lists them: tracked, or new and not "
			.. "ignored. A directory with a count is not opened here.\n%s"):format(#files, M.tree(files, M.layout_lines))
	end
	local entries: { string }? = host.list(".")
	if not entries or #entries == 0 then
		return nil
	end
	return "# Project layout\n\nThe project directory as this session starts, its own entries only, since git lists no files here.\n"
		.. M.tree(entries, M.layout_lines)
end

local function or_raise<T>(value: T?, err: string?): T
	if not value then
		error(err, 0)
	end
	return value
end

local function tracked(path: string): (string, { type: string, mtime: number, revision: string, target: string? }?)
	local pending = M.ext("path").join(host.cwd or "/", path):split("/")
	local resolved, hops = "", 0
	while #pending > 0 do
		local part = table.remove(pending, 1) :: string
		if part == ".." then
			resolved = resolved:match("^(.*)/[^/]*$") or ""
		elseif part ~= "" and part ~= "." then
			local stat = host.stat(resolved .. "/" .. part)
			if stat and stat.type == "link" and stat.target and hops < M.link_hops then
				hops += 1
				local target = stat.target:split("/")
				if stat.target:sub(1, 1) == "/" then
					resolved = ""
				end
				pending = table.move(pending, 1, #pending, #target + 1, target)
			else
				resolved ..= "/" .. part
			end
		end
	end
	local whole = if resolved == "" then "/" else resolved
	return whole, host.stat(whole)
end
stat_before_read = tracked

local function file_clock(): number
	local marker = ("%s/hx-clock%s"):format(host.env("TMPDIR") or "/tmp", if live.agent then "-" .. live.agent.name else "")
	local stat = host.write(marker, "") and host.stat(marker)
	return if stat then stat.mtime else os.time() + 1
end

local function saw(path: string)
	local key, stat = tracked(path)
	if stat then
		live.seen[key] = stat.revision
	end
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

local image_kinds = {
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
		name = "bash",
		usage = "bash(command, timeout?) -> text: runs a bash command in the project directory, a new shell each "
			.. "time, and returns stdout and stderr together, then [exit N], for you to read. Output you will use "
			.. "as data comes from host.sh, below. The command is killed after timeout "
			.. "seconds (default 120). A process left in the background must send its output to a file, and is "
			.. "killed when this session ends, daemons included: nothing you start outlives it.",
		run = function(command: any, timeout: any): string
			check("bash", command, 1, "command", "string")
			check("bash", timeout, 2, "timeout", "number", true)
			progress("  bash " .. headline(command))
			local result = host.sh(command, { timeout = timeout })
			local status
			if result.timed_out then
				status = "timed out and was killed"
			elseif result.signal then
				status = "killed by signal " .. result.signal
			else
				status = "exit " .. result.code
			end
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

local at_work: (writers_only: boolean?) -> { string }

if host.file_permission and not host.judged then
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
				return "cannot request access: " .. tostring(detail)
			end
			return ("requested --%s %s; the user will be prompted after this call. If approved, hx restarts with "
				.. "that grant; otherwise the request was declined."):format(access, tostring(detail))
		end,
	})
end

if host.judged then
	table.insert(M.functions, {
		name = "submit",
		lead = true,
		usage = "submit(note?) -> text: hands the project as it stands to the judge, with a note on what you "
			.. "changed and what you expect. The judge builds and measures it beside the champion, the best version "
			.. "so far, with a kit you cannot see, and returns its verdict. Only verdicts count. One submission at a "
			.. "time: with no note, it submits nothing and waits for a verdict still owed.",
		run = function(note: any): string
			check("submit", note, 1, "note", "string", true)
			if note then
				local busy = at_work(host.judge_pinned)
				if #busy > 0 then
					error(("submit: agents are still at work in the project (%s). Wait for them with agents() or "
						.. "stop them before submitting, so that %s"):format(table.concat(busy, ", "),
						if host.judge_pinned
							then "their half-made edits stay out of the submission. Agents given copy = true work "
								.. "apart and may go on."
							else "their edits and CPU use do not affect the judge."), 0)
				end
				progress("  submit " .. headline(note))
			end
			local lines, pending = host.judge(note and json.encode({ note = note:sub(1, 4000) }) or nil)
			local verdicts = {}
			for _, line in lines do
				local verdict = json.decode(line)
				progress("  " .. M.printable(verdict:match("^[^\n]*")))
				table.insert(verdicts, verdict)
			end
			if pending > 0 then
				table.insert(verdicts, ("The judge is still measuring %d submission%s, longer than one lua call allows. "
					.. "Call submit() with no note to wait for the verdict."):format(pending, pending == 1 and "" or "s"))
			elseif #verdicts == 0 then
				table.insert(verdicts, "No verdict is owed.")
			end
			return table.concat(verdicts, "\n\n")
		end,
	})
end

local scratch = setmetatable({}, { __index = lookup })

local function show(value: any): string
	local meta = getmetatable(value)
	if type(meta) == "table" and meta.__tostring then
		return tostring(value)
	end
	local text = if type(value) == "table" then as_json(value) else nil
	return text or tostring(value)
end

local function lua_description(): string
	local lines = {
		"Run Luau code in the project directory. This is how you act: the code calls the functions below. The "
			.. "result is what the code prints and then what it returns; a function's value shows only when you "
			.. "print or return it, and a returned table shows as JSON unless it has a text form of its own, as "
			.. "search results do. Globals (assigned without local) persist between calls: keep loaded files, parsed "
			.. "tables and helpers in globals instead of re-reading or re-parsing them. A result "
			.. "longer than " .. M.output_limit .. " bytes keeps its start and end, and the whole of it goes to a "
			.. "file the result names. A call is stopped after " .. M.call_seconds .. " seconds.",
		"",
	}
	for _, fn in M.functions do
		if offered(fn) then
			table.insert(lines, "- " .. fn.usage)
		end
	end
	table.insert(lines, "- host.sh(command, {split?, input?, timeout?, cwd?, env?}) -> {out, err, code}: runs a "
		.. "command for its output as data, with nothing of hx's added, whole up to 16 MiB; send more to a file and "
		.. "host.read it. With split = true, out is stdout alone and err is stderr, so a warning cannot spoil what "
		.. "you parse; otherwise out is both together and there is no err. Parse out in your code, with "
		.. "json.decode or string patterns, not in a python or jq pipeline. "
		.. "command is a bash string, or a list {program, arg, ...} whose words reach the program as they are, with "
		.. "no quoting; input is text for its stdin; cwd is the directory it runs in; env is {NAME = value} to set, "
		.. "false to take one away.")
	table.insert(lines, "- host.walk(dir, {glob?, depth?}) -> {path}: every path under dir, sorted, .git left out, "
		.. "directories ending in /; glob as \"**/*.luau\". host.stat(path) -> {type, size, mtime, mode, revision}, or nil.")
	table.insert(lines, "- host.read(path) -> text, host.write(path, text), host.list(dir), host.env(name) -> text "
		.. "or nil, json.encode(value, {indent?}), json.decode(text): the other plain primitives, for working on "
		.. "data. `for name in host do` lists every primitive.")
	table.insert(lines, "")
	table.insert(lines, "Do the work in Luau: parsing, counting, deciding and building text and files belong in "
		.. "your code, with string patterns, string.pack and string.unpack for binary data, ext(\"bytes\") for hex, "
		.. "base64, sha256 and hmac, ext(\"text\") to replace literal "
		.. "text without pattern traps, ext(\"path\") for paths, ext(\"csv\") for CSV/TSV, ext(\"data\") for "
		.. "inspecting and transforming tables, ext(\"http\") for HTTP as data, and os.date. "
		.. "Commands run programs: the build, tests, git, rg, curl, and tools that turn data into data, such as bc "
		.. "for exact arithmetic on "
		.. "large integers. Join them in Luau: json.decode(host.sh({\"curl\", \"-sfL\", url}, {split = true}).out), or "
		.. "host.sh({\"bc\"}, {input = expression}).out. "
		.. "Write a script in another language only for a library the job needs that neither Luau nor the "
		.. "system's tools have, and pass it its data through input or a file.")
	table.insert(lines, "")
	table.insert(lines, "A function that fails raises an error, which stops the code there: what ran before it "
		.. "has happened, and what it printed is shown with the error. Put text with quotes, backslashes or "
		.. "several lines in long brackets, [==[like this]==], which need no escaping; a newline right after the "
		.. "opening bracket is dropped.")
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
			scratch.print = capture_print
			local chunk: (() -> ...any)?, err: string? = host.load(args.code, "=lua", scratch)
			if not chunk then
				return "error: " .. tostring(err), true
			end
			local outer, outer_images = live.printed, live.images
			live.printed, live.images = lines, images
			local ok, results = host.timed(M.call_seconds, function()
				return table.pack(chunk())
			end)
			live.printed, live.images = outer, outer_images
			if not ok then
				table.insert(lines, "error: " .. tostring(results))
			else
				for i = 1, results.n do
					table.insert(lines, show(results[i]))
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

local function run_tool(call: Step): (string, boolean, { Part }?)
	local tool = find_tool(call.name)
	if not tool then
		local problem = "error: there is no tool named " .. tostring(call.name)
		for _, fn in M.functions do
			if fn.name == call.name and find_tool("lua") then
				problem ..= (": %s is a function, for code sent to the lua tool to call, as in %s")
					:format(fn.name, fn.usage:match("^[^>]*%)") or fn.name .. "(...)")
			end
		end
		return problem, true
	end
	local args = call.arguments
	if type(args) ~= "table" then
		return "error: the tool input is not an object", true
	end
	if tool.name ~= "lua" then
		progress("  " .. tool.name)
	end
	local problem = argument_problem(tool, args)
	if problem then
		return "error: " .. problem, true
	end
	local ok, result, failed, images = pcall(tool.run, args)
	if ok then
		return result, failed == true, images
	end
	return "error: " .. tostring(result), true
end

M.xhigh = { ["gemini-4-neon"] = true, ["gemini-4-hydrogen"] = true }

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

local function count_usage(reply: Reply, model: string)
	local counts: Usage = reply.usage or {}
	local usage = count_of(model)
	usage.replies += 1
	usage.input += counts.total_input_tokens or 0
	usage.cached += counts.total_cached_tokens or 0
	usage.output += (counts.total_output_tokens or 0) + (counts.total_thought_tokens or 0)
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
			type = "function",
			name = tool.name,
			description = if type(tool.description) == "function" then tool.description() else tool.description,
			parameters = tool.parameters,
		})
	end
	return specs
end

local function non_empty(value: any): string?
	if type(value) == "string" then
		return if value ~= "" then value else nil
	elseif type(value) == "number" or type(value) == "boolean" then
		return tostring(value)
	end
	return nil
end

local function detail_of(fault: any): string?
	if type(fault) == "table" then
		return non_empty(fault.message) or non_empty(fault.code)
	end
	return non_empty(fault)
end

local function error_message(text: any): string
	if type(text) == "string" then
		local decoded = json.decode(text)
		if type(decoded) == "table" then
			local first = if type(decoded.errors) == "table" then decoded.errors[1] else nil
			local detail = detail_of(decoded.error) or detail_of(first) or non_empty(decoded.message)
			if detail then
				return detail
			end
		end
	end
	return tostring(text):sub(1, 500)
end

local function read_reply(text: string): Reply
	local answer, err = json.decode(text)
	if type(answer) ~= "table" or type(answer.steps) ~= "table" then
		error("the model endpoint sent a reply this loop cannot read: " .. (err or text:sub(1, 300)), 0)
	end
	local status = if answer.status == "requires_continuation" then "incomplete" else answer.status
	if status ~= "completed" and status ~= "requires_action" and status ~= "incomplete" then
		local first = if type(answer.errors) == "table" then answer.errors[1] else nil
		local detail = detail_of(first) or detail_of(answer.error) or non_empty(answer.message)
		error(("the model request failed (%s): %s"):format(tostring(status), detail or "unknown error"), 0)
	end
	local token = answer.continuation_token
	return {
		steps = answer.steps,
		status = status,
		usage = type(answer.usage) == "table" and answer.usage or nil,
		continuation = if answer.status == "requires_continuation" and type(token) == "string" and token ~= ""
			then token
			else nil,
	}
end

local function post(body: string, model: string): Reply
	local attempts = 5
	for attempt = 1, attempts do
		local status, text, retry_after = host.post("session", body, { timeout = M.request_seconds })
		if status == 200 then
			local reply = read_reply(text)
			count_usage(reply, model)
			if reply.continuation or has_content(reply) then
				return reply
			end
			status, text = "empty reply", "the model sent a reply with nothing in it"
		end
		local transient = type(status) ~= "number" or status == 408 or status == 409 or status == 429 or status >= 500
		if not transient or attempt == attempts then
			error(("the model request failed (%s): %s"):format(tostring(status or "no response"), error_message(text)), 0)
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
		total_input_tokens = (sum.total_input_tokens or 0) + (more.total_input_tokens or 0),
		total_cached_tokens = (sum.total_cached_tokens or 0) + (more.total_cached_tokens or 0),
		total_output_tokens = (sum.total_output_tokens or 0) + (more.total_output_tokens or 0),
		total_thought_tokens = (sum.total_thought_tokens or 0) + (more.total_thought_tokens or 0),
	}
	reply.status, reply.continuation = segment.status, segment.continuation
end

function M.request(system: string, steps: { Step }, model: string?): Reply
	local name = model or M.model
	local level = if M.effort == "xhigh" and not M.xhigh[name] then "high" else M.effort
	local config = if level or M.max_output_tokens
		then { thinking_level = level, max_output_tokens = M.max_output_tokens }
		else nil
	local request: { [string]: any } = {
		model = name,
		store = false,
		system_instruction = system,
		generation_config = config,
		input = steps,
		tools = tool_specs(),
	}
	local reply = post(json.encode(request), name)
	local usage: Usage = reply.usage or {}
	usage.initial_input_tokens = usage.initial_input_tokens or usage.total_input_tokens
	reply.usage = usage
	for _ = 2, most_segments do
		local token = reply.continuation
		if not token then
			break
		end
		request.continuation_token = token
		continued(reply, post(json.encode(request), name))
	end
	if reply.continuation then
		reply.status, reply.continuation = "incomplete", nil
	end
	return reply
end

local started_on = os.date("%Y-%m-%d")

local kit_rules: string? = nil

local function judged_paths(): string
	if kit_rules then
		return kit_rules
	end
	local asked, lines = pcall(host.judge, json.encode({ rules = true }))
	local rules = if asked and #lines == 1 then json.decode(lines[1]) else nil
	if type(rules) ~= "table" then
		return ""
	end
	local function listed(patterns: { string }): string
		local shown = {}
		for _, pattern in patterns do
			table.insert(shown, "`" .. pattern .. "`")
		end
		return table.concat(shown, ", ")
	end
	local limits = {}
	if type(rules.allow) == "table" then
		table.insert(limits, "only paths that match " .. listed(rules.allow))
	end
	if type(rules.deny) == "table" then
		table.insert(limits, "no path that matches " .. listed(rules.deny))
	end
	local text = if #limits == 0
		then ""
		else " A submission may change " .. table.concat(limits, ", and ") .. "; a pattern without a slash matches "
			.. "a name at any depth, and ** spans directories. Every file in the project counts, ones git ignores "
			.. "too, so keep build and test output in $TMPDIR, or delete it before you submit."
	kit_rules = text
	return text
end

function M.system_prompt(): string
	local ripgrep = host.sh("command -v rg", { timeout = 10 }).code == 0
	local parts = {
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
			.. "\n- Use read(), not bash() with cat, sed, head or tail, to inspect source and prose files; its offset "
			.. "and limit read a range of lines or go on through a large file. Read a file before you edit it, unless "
			.. "you wrote or edited it yourself in this session."
			.. "\n- For data files (CSV, JSON, JSONL, logs, large tables), do not dump or page them into context with "
			.. "read(). Load with ext(\"data\").load(path) or ext(\"csv\").load(path) (which cache by file revision "
			.. "and reload automatically after any write), or host.read(path) into a global (without `local`, "
			.. "reloading if the file is modified), inspect the shape with ext(\"data\").summary, and filter, "
			.. "aggregate or transform in Luau — printing only the summary or computed result."
			.. "\n- To search, call ext(\"search\"): grep(pattern, {dir?, glob?, fixed?, ignore_case?, limit?}) "
			.. "returns the matches as data and shows them as path:line: text, and files(glob?) lists the files git "
			.. "does not ignore. pattern is a regex, not a Luau pattern: a literal dot is \\., or pass fixed = true "
			.. "to search for the text as it is."
			.. (ripgrep and " For what they do not cover, ripgrep is installed: use rg through bash rather than plain "
				.. "grep. It is faster, and it skips what .gitignore names." or "")
			.. "\n- When a call fails, read the error and change the approach or the arguments. Repeat a call "
			.. "unchanged only after a failure that passes by itself, such as a timeout or a busy service.",
		"# For the next reader\n\n"
			.. "Write code, tests and docs for someone who will not see this session, its prior versions or its "
			.. "rejected attempts. Keep them focused on how the system works now, and put change history and "
			.. "rationale in commit messages or pull request descriptions. Make names, invariants, file layout and "
			.. "error messages clear on their own so a future reader or agent can act safely without outside context. "
			.. "Before finishing, re-read your changes as that reader and cut anything that makes sense only to "
			.. "someone who watched you edit, such as comments or tests saying deleted code is gone.",
		"# Verification\n\n"
			.. "Check your work against something that can fail: the project's tests or build, the command the task "
			.. "names, or a check you write when there is none. Run it before the change where the starting state "
			.. "matters, run it after, and keep fixing until it passes. Say which checks you could not run.",
		"# Extending the harness\n\n"
			.. "You run on the loop built into hx; .hx/loop.luau, if the project has one, starts "
			.. "from it and changes parts. Your code can read the built-in source as host.default_loop. Extensions "
			.. "are Luau modules in .hx/ext/NAME.luau: the first line is a `--` comment saying what the module does, "
			.. "and it returns "
			.. "a table of functions. Call one from your code as ext(\"NAME\").fn(...); write it with write(). Extensions stay with "
			.. "the project, so write one when you notice a chore you will meet again, and keep it as small as the chore. "
			.. "A procedure you will follow again, rather than code, is a skill: .hx/skills/NAME/SKILL.md, with front "
			.. "matter giving its name and a description of when to use it."
			.. (host.skills.hx and " skill(\"hx\") says which of these a need calls for and how each is written "
				.. "and tried, and covers the loop, sub-agents and scripts: load it before you add to the harness." or ""),
		"# Output\n\n"
			.. "While you work, write at most a line beside a tool call, and only when it tells the user something "
			.. "the call does not, unless a skill or workflow you follow asks for more, such as a plan. When the task is done, finish with a short report: what you changed, what you "
			.. "checked, what is left.",
	}
	if host.judged then
		table.insert(parts, "# Judged session\n\nThis session is judged. A judge outside your wall measures the project with a kit "
			.. "you cannot read: it builds it, runs it beside the champion, the best version so far, in pairs, and "
			.. "keeps a change only when it is better by more than a margin and holds up again on fresh runs. "
			.. "Your own measurements guide you; only submit() decides. Work one idea at a time: make the change, "
			.. "check with your own tests that it still works, then submit it. After a win, commit it with git so "
			.. "you can come back to it; after any other verdict, put the project back to the last win before the "
			.. "next idea, unless you mean to build on this one. Work that was never submitted does not count, so do "
			.. "not finish without a verdict on your best change. Keep going while you have ideas with a real chance, "
			.. "then report each verdict and what the champion holds."
			.. judged_paths()
			.. (if host.judge_pinned
				then " The judge has CPUs of its own, so agents given copy = true can try ideas while you submit and "
					.. "while it measures; their patches still go to it one at a time."
				else ""))
	end
	local extensions = extension_index()
	if #extensions > 0 then
		table.insert(parts, "# Extensions\n\n" .. table.concat(extensions, "\n"))
	end
	local skills = skill_index()
	if skills then
		table.insert(parts, skills)
	end
	local layout = M.layout()
	if layout then
		table.insert(parts, layout)
	end
	local notes = host.read(".hx/prompt.md")
	if notes and notes ~= "" then
		table.insert(parts, "# Notes from the project owner\n\n" .. notes)
	end
	return table.concat(parts, "\n\n")
end

local Conversation = {}
Conversation.__index = Conversation
M.Conversation = Conversation
type ConversationFields = {
	steps: { Step },
	model: string?,
	on_answer: ((Conversation) -> ())?,
	permission: ((boolean) -> boolean?)?,
	replies: number?,
}
type Conversation = typeof(setmetatable({} :: ConversationFields, Conversation))
type State = "idle" | "ready" | "owing"

function Conversation.new(model: string?): Conversation
	return setmetatable({ steps = {}, model = model, on_answer = nil }, Conversation)
end

local function owed(steps: { Step }): { Step }
	local answered: { [string]: boolean } = {}
	local calls = {}
	for i = #steps, 1, -1 do
		local step = steps[i]
		if type(step) ~= "table" then
			continue
		elseif step.type == "user_input" then
			break
		elseif step.type == "function_result" then
			if type(step.call_id) == "string" and step.call_id ~= "" then
				answered[step.call_id] = true
			end
		elseif step.type == "function_call" then
			if type(step.id) ~= "string" or step.id == "" or not answered[step.id] then
				table.insert(calls, 1, step)
			end
		end
	end
	return calls
end

function Conversation.state(self: Conversation): State
	local last = self.steps[#self.steps]
	if not last then
		return "idle"
	elseif #owed(self.steps) > 0 then
		return "owing"
	end
	return if last.type == "user_input" or last.type == "function_result" then "ready" else "idle"
end

local function expect(self: Conversation, operation: string, ...: State)
	local now = self:state()
	for _, allowed in { ... } do
		if now == allowed then
			return
		end
	end
	error(("conversation: cannot %s while %s"):format(operation, now), 3)
end

function Conversation.say(self: Conversation, text: string)
	expect(self, "say", "idle", "ready")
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
	expect(self, "reply", "ready")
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

local function trim_media(steps: { Step })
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
		return
	end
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
				updated[j] = {
					type = "text",
					text = ("[earlier %s omitted to stay within the request size limit]"):format(part.type),
				}
			end
		end
	end
end

function Conversation.answer(self: Conversation, run: (Step) -> (string, boolean?, { Part }?))
	expect(self, "answer", "owing")
	local results: { Step } = {}
	local added_media = false
	for _, call in owed(self.steps) do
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
	if added_media then
		trim_media(self.steps)
	end
	if self.on_answer then
		self.on_answer(self)
	end
end

function Conversation.abandon(self: Conversation, reason: string)
	if self:state() == "owing" then
		self:answer(function()
			return "error: " .. reason, true
		end)
	end
end

function Conversation.restart(self: Conversation, text: string, tail: { Step }?)
	expect(self, "restart", "idle", "ready")
	table.clear(self.steps)
	self:say(text)
	if tail then
		table.move(tail, 1, #tail, 2, self.steps)
	end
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

function Conversation.problem(self: Conversation): string?
	local open: { [string]: boolean } = {}
	local unanswered = 0
	local answering = false
	for i, step in self.steps do
		if type(step) ~= "table" then
			return ("step %d is not a step"):format(i)
		elseif i == 1 and step.type ~= "user_input" then
			return "step 1 is the model's, where the user should speak"
		elseif step.type == "function_call" then
			if answering then
				return ("step %d leaves a tool call unanswered"):format(i)
			end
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
			answering = unanswered > 0
		elseif step.type == "user_input" and unanswered > 0 then
			return ("step %d leaves a tool call unanswered"):format(i)
		elseif answering then
			return ("step %d leaves a tool call unanswered"):format(i)
		end
	end
	return nil
end

local function ask(system: string, talk: Conversation): Reply
	local problem = talk:state() ~= "ready" and "it is " .. talk:state() .. ", not ready" or talk:problem()
	if problem then
		error("this conversation cannot be sent: " .. problem, 0)
	end
	return M.request(system, talk.steps, talk.model)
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
	"## Learned",
	"- facts about this project that were costly to find out: commands, conventions, traps",
	"## Done",
	"- what is finished and checked",
	"## Current work",
	"- what was in progress just now",
	"## Next step",
	"- the single next action",
	"",
	"Keep exact file paths, commands, error text, identifiers and numbers. Keep the user's corrections and "
		.. "instructions. If the conversation starts with an earlier checkpoint, merge it: keep what is still "
		.. "true, drop what is not, and do not copy it over unchanged.",
}, "\n")

M.resume_prompt = "Earlier turns were replaced by the checkpoint above, written by you. Treat it as established "
	.. "and continue the work from it directly, without restating or acknowledging it."
M.resume_kept_prompt = "Earlier turns were replaced by the checkpoint above, written by you; the newest turns follow "
	.. "it as they were. Treat the checkpoint as established and continue the work from the last turn, without "
	.. "restating or acknowledging it."
M.compact_keep = 0.3
M.globals_listed = 40
M.link_hops = 40

function M.resume_text(kept: boolean?): string
	local prompt = if kept then M.resume_kept_prompt else M.resume_prompt
	local names = {}
	for name in pairs(scratch :: { [any]: any }) do
		if type(name) == "string" and name ~= "print" then
			table.insert(names, name)
		end
	end
	if #names == 0 then
		return prompt
	end
	table.sort(names)
	local listed = table.move(names, 1, math.min(#names, M.globals_listed), 1, {})
	local more = if #names > #listed then (" and %d more"):format(#names - #listed) else ""
	return ("%s The globals your Luau code set before the checkpoint are still set: %s%s. The checkpoint may not "
		.. "say what is in them, so look at one before you rely on it."):format(prompt,
		table.concat(listed, ", "), more)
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
	local ok, reply = pcall(ask, system, asking)
	if not ok then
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

function M.repeat_reminder(call: string, count: number, first: boolean): string
	if #call > 500 then
		call = call:sub(1, 500) .. ("... (%d more bytes)"):format(#call - 500)
	end
	if first then
		return ("%s has now returned the same result %d times. If it is something you are waiting on rather than "
			.. "something your own work changes, stop now and report what you found, without looking further. "
			.. "Otherwise change what you do, not what you check, before you run it again."):format(call, count)
	end
	return ("%s has returned the same result %d times in this task, so asking again is not making progress. Do not "
		.. "call it again, and do not change what it checks to make it give another answer. Unless you know an "
		.. "action that will change the result, finish now and say what you found."):format(call, count)
end

local function show_text(reply: Reply)
	local text = text_of(reply.steps)
	if text == "" then
		return
	elseif live.agent then
		progress(text)
	else
		print(host.tty and M.printable(text) or text)
	end
end

function M.agents_reminder(names: { string }): string
	return ("Your agents are still at work: %s. What they are doing ends half done when this session does. Wait for "
		.. "their reports with agents(), check the work, then finish. If you mean to stop without them, say so in "
		.. "your answer."):format(table.concat(names, ", "))
end

local function turn(system: string, talk: Conversation)
	local reminded = 0
	local waited = false
	local max_replies = M.max_replies
	local retries = M.finish_retries
	local before_finish = if live.turns == 1 and not live.agent then M.before_finish else nil
	local spent = talk.replies or 0
	talk.replies = nil
	for count = spent + 1, max_replies do
		talk.replies = count
		local reply = ask(system, talk)
		local cut_off = reply.status == "incomplete"
		local calls = talk:reply(reply.steps)
		if #calls > 0 then
			show_text(reply)
			local permission = talk.permission
			if permission then
				permission(false)
			end
			talk:answer(function(call)
				if cut_off then
					return "error: this call was cut off by the output limit and did not run. Send it again, smaller.", true
				end
				return run_tool(call)
			end)
			if permission and permission(true) then
				return
			end
			local worst, due = live.repeats.worst, nil
			for i, at in M.repeat_reminders do
				if worst and worst.count >= at and at > reminded then
					due = i
				end
			end
			if due and worst then
				reminded = M.repeat_reminders[due]
				talk:say(M.repeat_reminder(worst.call, worst.count, due == 1))
			end
			if reply.usage and (reply.usage.initial_input_tokens or 0) > M.compact_at then
				M.compact(system, talk)
			end
		elseif cut_off then
			show_text(reply)
			talk:say("Your reply was cut off by the output limit. Continue.")
		else
			local busy = if live.turns == 1 and not live.agent and not waited then at_work() else {}
			if #busy > 0 then
				if not before_finish then
					show_text(reply)
				end
				waited = true
				talk:say(M.agents_reminder(busy))
				continue
			end
			local feedback = if before_finish then before_finish(reply, text_of(reply.steps)) else nil
			if feedback ~= nil and (type(feedback) ~= "string" or feedback == "") then
				error(("before_finish must return nil or the text to send back, not %s"):format(
					if feedback == "" then "an empty string" else "a " .. type(feedback)), 0)
			end
			if feedback == nil then
				talk.replies = nil
				show_text(reply)
				return
			end
			if retries <= 0 or count == max_replies then
				error("before_finish rejected the reply and no retries remain: " .. M.printable(feedback), 0)
			end
			retries -= 1
			talk:say(M.finish_feedback:format(feedback))
		end
	end
	talk.replies = nil
	talk:say(("You have used all %d replies this task allows. Do not call any more tools. Write your final "
		.. "report now: what you changed, what you checked, what is left."):format(max_replies))
	local reply = ask(system, talk)
	show_text(reply)
	if #talk:reply(reply.steps) > 0 then
		talk:abandon("the reply limit was reached")
	end
	error(("stopped after %d model replies without a final answer"):format(max_replies), 0)
end

local started_at, started_ns = host.wall_time()
local log_path = (".hx/log/%s-t%dn%09dx%s.json"):format(os.date("%Y%m%d-%H%M%S", started_at), started_at, started_ns,
	(host.env("TMPDIR") :: string? or ""):match("([%w]+)/*$") or "0")
local function save(system: string, steps: { Step }, path: string, force: boolean?, replies: number?): (boolean?, string?)
	if not (live.agent and live.agent.copy) and (force or host.list(".hx")) then
		if not host.read(".hx/log/.gitignore") then
			host.write(".hx/log/.gitignore", "*\n")
		end
		return host.write(path, json.encode({
			system = system,
			steps = steps,
			seen = if force then live.seen else nil,
			replies = if force then replies else nil,
		}))
	end
	return nil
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
	local outer = live.repeats
	local path: string? = if live.turns > 0 then sub_log(talk) else nil
	if path and not talk.on_answer then
		talk.on_answer = function()
			save(system, talk.steps, path)
		end
	end
	live.repeats = { counts = {}, worst = nil }
	live.turns += 1
	local ok, err = pcall(turn, system, talk)
	live.turns -= 1
	live.repeats = outer
	if path then
		save(system, talk.steps, path)
	end
	if not ok then
		error(err, 0)
	end
end

M.agent_model = nil :: string?
M.workflow_agents = { rpi = "gemini-4-hydrogen" }
M.agent_limit = 8
M.agent_wait = 270
M.agent_seconds = 1800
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

type Agent = {
	name: string,
	talk: Conversation,
	state: "idle" | "waiting" | "working",
	task: string,
	copy: boolean,
	dir: string?,
	base: string?,
	forced: { string }?,
	runs: number,
	id: number?,
	started: number,
	report: string?,
	stopping: boolean,
	seen: { [string]: string },
}
local fleet: {
	agents: { Agent },
	waiting: { Agent },
	base: string?,
	system: string?,
	copy_system: string?,
} = { agents = {}, waiting = {}, base = nil, system = nil, copy_system = nil }

function at_work(writers_only: boolean?): { string }
	local names = {}
	for _, agent in fleet.agents do
		if agent.state ~= "idle" and not (writers_only and agent.copy) then
			table.insert(names, agent.name)
		end
	end
	return names
end

local function agent_model(): string
	if M.agent_model then
		return M.agent_model
	end
	local workflow = M.workflow and trim(M.workflow) or nil
	if workflow and workflow ~= "" then
		if M.workflow_agents[workflow] then
			return M.workflow_agents[workflow]
		end
		local key = skill_key(workflow)
		if key ~= "" then
			local matched: string? = nil
			local count = 0
			for name, model in M.workflow_agents do
				if skill_key(name) == key then
					matched = model
					count += 1
				end
			end
			if count == 1 and matched then
				return matched
			end
		end
	end
	return M.model
end

local function agent_named(name: string): Agent
	for _, agent in fleet.agents do
		if agent.name == name then
			return agent
		end
	end
	local agent: Agent = {
		name = name,
		talk = Conversation.new(),
		state = "idle",
		task = "",
		copy = false,
		dir = nil,
		base = nil,
		forced = nil,
		runs = 0,
		id = nil,
		started = 0,
		report = nil,
		stopping = false,
		seen = {},
	}
	sub_log(agent.talk)
	table.insert(fleet.agents, agent)
	return agent
end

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
	fleet.base = fleet.base or M.system_prompt()
	local base = if copy then copy_base(fleet.base) else fleet.base
	return base .. "\n\n" .. (if copy then M.agent_copy_prompt else M.agent_prompt)
		.. (if host.judged then " The judge is the lead's to submit to, not yours: you submit nothing." else "")
end

local function quoted(text: string): string
	return "'" .. text:gsub("'", "'\\''") .. "'"
end

local function git_in(agent: Agent, args: { string }, input: string?): { out: string, err: string, code: number }
	local command = { "git", "-c", "core.autocrlf=false", "-c", "core.fileMode=true", "-c", "core.symlinks=true", "-c",
		"core.checkStat=minimal", "-c", "core.trustctime=false", "-c", "core.compression=0" }
	table.move(args, 1, #args, #command + 1, command)
	return host.sh(command, {
		cwd = agent.dir,
		input = input,
		env = {
			GIT_DIR = host.copies .. "/git",
			GIT_WORK_TREE = agent.dir,
			GIT_INDEX_FILE = ("%s/%s.index"):format(host.copies, agent.name),
			GIT_CONFIG_NOSYSTEM = 1,
		},
		timeout = 600,
		split = true,
	})
end

local function copy_git(agent: Agent, ...: string): string
	local result = git_in(agent, { ... })
	if result.code ~= 0 then
		error(("git %s: %s"):format((...), trim(result.err)), 0)
	end
	return result.out
end

local function copy_tree(agent: Agent): string
	local dir = agent.dir :: string
	copy_git(agent, "add", "--all", "--", ".", ":!.hx")
	if agent.forced then
		local present = {}
		for _, path in agent.forced do
			local st = host.stat(dir .. "/" .. path)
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

local function make_copy(agent: Agent)
	local dir = ("%s/%s-%d"):format(host.copies, agent.name, agent.runs)
	agent.dir = dir
	local function entries(from: string, skip: { [string]: boolean }): string
		local paths = {}
		for _, name in host.list(from) or {} do
			local bare = name:gsub("/$", "")
			if not skip[bare] then
				table.insert(paths, quoted(from .. "/" .. bare))
			end
		end
		return table.concat(paths, " ")
	end
	local top = entries(host.cwd, { [".git"] = true, [".hx"] = true })
	local own = if host.list(host.cwd .. "/.hx") then entries(host.cwd .. "/.hx", { log = true }) else nil
	local made = host.sh(("copy() { cp -a --reflink=auto -- \"$@\" 2>/dev/null || cp -a -- \"$@\"; }; "
		.. "mkdir -p %s && { [ -d %s/git ] || git init --quiet --bare %s/git; } && { [ -z %s ] || copy %s %s/; } && "
		.. "%s find %s -mindepth 2 -name .git -prune -exec rm -rf {} + && git init --quiet %s && : > %s.since")
		:format(quoted(dir), quoted(host.copies), quoted(host.copies), quoted(top), top, quoted(dir),
			if own then ("mkdir %s/.hx && { [ -z %s ] || copy %s %s/.hx/; } &&"):format(quoted(dir), quoted(own), own,
				quoted(dir)) else "", quoted(dir), quoted(dir), quoted(dir)), { timeout = 600 })
	if made.code ~= 0 then
		error(trim(made.out), 0)
	end
	local listed = host.sh({ "git", "ls-files", "-z", "--cached", "--ignored", "--exclude-standard" },
		{ cwd = host.cwd, timeout = 60, split = true })
	local forced, tracked_ignored = {}, if listed.code == 0 then listed.out :: string else ""
	for path in tracked_ignored:gmatch("[^%z]+") do
		if host.stat(dir .. "/" .. path) then
			table.insert(forced, path)
		end
	end
	agent.forced = if #forced > 0 then forced else nil
	local seed, index = host.copies .. "/seed.index", ("%s/%s.index"):format(host.copies, agent.name)
	host.sh({ "cp", "-f", seed, index })
	local stale = git_in(agent, { "ls-files", "-z", "--cached", "--ignored", "--exclude-standard" })
	if stale.code == 0 and stale.out ~= "" then
		local result = git_in(agent, { "update-index", "--force-remove", "-z", "--stdin" }, stale.out)
		if result.code ~= 0 then
			error("git update-index: " .. trim(result.err), 0)
		end
	end
	agent.base = copy_tree(agent)
	host.sh({ "cp", "-f", index, seed })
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

local function some(names: { string }): string
	return table.concat(names, ", ", 1, math.min(#names, M.agent_wrote_listed))
		.. (if #names > M.agent_wrote_listed then (" and %d more"):format(#names - M.agent_wrote_listed) else "")
end

local function left_out(agent: Agent, patched: { string }): { string }
	local dir = agent.dir :: string
	local found = host.sh({ "find", ".", "-cnewer", dir .. ".since", "(", "-type", "f", "-o", "-type", "l", ")",
		"-print0" }, { cwd = dir, timeout = 600, split = true })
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

local function take_patch(agent: Agent): string
	local dir = agent.dir :: string
	local final = copy_tree(agent)
	local files = {}
	for path in copy_git(agent, "diff", "--name-only", "--no-renames", "-z", agent.base :: string, final):gmatch("[^%z]+") do
		table.insert(files, path)
	end
	local lines = { "[it changed nothing in its copy that a patch carries]" }
	if #files > 0 then
		local patch = dir .. ".patch"
		copy_git(agent, "diff", "--binary", "--full-index", "--no-color", "--no-ext-diff", "--no-textconv",
			"--src-prefix=a/", "--dst-prefix=b/", "--output=" .. patch, agent.base :: string, final)
		lines[1] = ("[its change, as a patch to %s: %s; git apply %s takes it into the project]"):format(some(files),
			patch, patch)
	end
	local left = left_out(agent, files)
	if #left > 0 then
		table.insert(lines, ("[left out of the patch, since git ignores them or they are hx's own: %s]"):format(
			some(left)))
	end
	host.sh(("chmod -R u+w %s 2>/dev/null; rm -rf %s %s.since"):format(quoted(dir), quoted(dir), quoted(dir)))
	agent.dir, agent.base, agent.forced = nil, nil, nil
	return table.concat(lines, "\n")
end

local function work(agent: Agent, system: string): string
	local began = os.clock()
	live.agent = { name = agent.name, run = agent.runs, copy = agent.copy }
	live.usage = {}
	live.seen = if agent.copy then moved(agent.seen, "", host.cwd) else agent.seen
	live.wrote, live.shared_since = {}, if agent.copy then nil else file_clock()
	agent.talk.model = agent_model()
	agent.talk:say(agent.task)
	local ok, err = host.timed(M.agent_seconds, M.turn, system, agent.talk)
	if not ok then
		local was_owing = agent.talk:state() == "owing"
		agent.talk:abandon("the turn ended: " .. tostring(err))
		if not was_owing then
			save(system, agent.talk.steps, sub_log(agent.talk))
		end
	end
	return json.encode({
		steps = agent.talk.steps,
		usage = live.usage,
		wrote = live.wrote,
		seen = live.seen,
		seconds = os.clock() - began,
		error = if ok then nil else tostring(err),
	})
end

local function start(agent: Agent): boolean
	if agent.copy then
		local made, why = pcall(make_copy, agent)
		if not made then
			agent.state = "idle"
			agent.report = ("[agent %s: not started, since its copy of the project could not be made: %s]"):format(
				agent.name, tostring(why))
			return false
		end
		fleet.copy_system = fleet.copy_system or agent_system(true)
		agent.id = host.spawn({ cwd = agent.dir }, work, agent, fleet.copy_system)
	else
		fleet.system = fleet.system or agent_system(false)
		agent.id = host.spawn(work, agent, fleet.system)
	end
	agent.state = "working"
	agent.started = os.clock()
	progress(("  agent %s: %s"):format(agent.name, headline(agent.task)))
	return true
end

M.agent_wrote_listed = 20

local function trail(agent: Agent, files: { string }, change: string?): string
	local lines = {}
	if change then
		table.insert(lines, change)
	elseif #files > 0 then
		local listed = table.move(files, 1, math.min(#files, M.agent_wrote_listed), 1, {})
		local more = if #files > #listed then (" and %d more"):format(#files - #listed) else ""
		table.insert(lines, ("[wrote, with write and edit: %s%s]"):format(table.concat(listed, ", "), more))
	end
	local log = sub_logs[agent.talk]
	if log and host.stat(log) then
		table.insert(lines, ("[its conversation: %s]"):format(log))
	end
	return if #lines > 0 then table.concat(lines, "\n") .. "\n" else ""
end

local function finish(agent: Agent, returned: boolean, text: string)
	agent.state, agent.id = "idle", nil
	local change: string?, copied = nil, agent.dir
	if agent.copy then
		local taken, patch = pcall(take_patch, agent)
		change = if taken then patch
			else ("[its copy could not be read: %s; it is still in %s]"):format(tostring(patch), tostring(agent.dir))
	end
	local touched = if agent.copy then "" else ", and may have changed files"
	local done: {
		steps: { Step },
		usage: { Count },
		wrote: { string }?,
		seen: any,
		seconds: number,
		error: string?,
	}? = nil
	if returned then
		local decoded: any = json.decode(text)
		if type(decoded) == "table" and type(decoded.steps) == "table" then
			done = decoded
		end
	end
	local stopping = agent.stopping
	agent.stopping = false
	if not done and stopping and text == "terminated" then
		agent.report = ("[agent %s: stopped as you asked, after %.0f s. It has the conversation it had before this "
			.. "task%s.]\n%s"):format(agent.name, os.clock() - agent.started, touched, trail(agent, {}, change))
			:gsub("\n$", "")
		return
	end
	if not done then
		agent.report = ("[agent %s: stopped after %.0f s (%s). It has the conversation it had before this task%s.]\n%s")
			:format(agent.name, os.clock() - agent.started, if returned then "its result could not be read" else text,
				touched, trail(agent, {}, change)):gsub("\n$", "")
		return
	end
	if agent.copy and fleet.copy_system then
		save(fleet.copy_system, done.steps, sub_log(agent.talk))
	end
	agent.talk.steps = done.steps
	local seen = if type(done.seen) == "table" then done.seen else {}
	agent.seen = if copied then moved(seen, copied, "") else seen
	for _, count in done.usage do
		local mine = count_of(count.model)
		mine.replies += count.replies
		mine.input += count.input
		mine.cached += count.cached
		mine.output += count.output
	end
	local said = #done.steps
	while said > 0 and done.steps[said].type ~= "user_input" and done.steps[said].type ~= "function_result" do
		said -= 1
	end
	local words = text_of(table.move(done.steps, said + 1, #done.steps, 1, {}))
	local how, failure = ("done in %.0f s"):format(done.seconds), done.error
	if failure == "timeout" then
		how = ("stopped at the %.0f s one run may take"):format(M.agent_seconds)
	elseif failure then
		how = ("failed after %.0f s: %s"):format(done.seconds, failure)
	end
	agent.report = ("[agent %s: %s]\n%s%s"):format(agent.name, how, trail(agent, done.wrote or {}, change),
		if words ~= "" then words else "(it said nothing)")
end

local function checked_tasks(tasks: any): { { name: string, task: string?, stop: boolean?, copy: boolean? } }
	check("agents", tasks, 1, "tasks", "table", true)
	if not tasks then
		return {}
	end
	if type(tasks.name) == "string" and (type(tasks.task) == "string" or tasks.stop == true) then
		tasks = { tasks }
	elseif #tasks == 0 and next(tasks) ~= nil then
		error('agents: tasks is a list, as in agents({ { name = "parser", task = "..." } })', 0)
	end
	local sends, seen = {}, {}
	for i, item in ipairs(tasks) do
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
		if not name:match("^[%w_%-]+$") or #name > 40 then
			error(("agents: task %d: a name is up to 40 letters, digits, _ and -, not %q"):format(i, name), 0)
		end
		if task and task:match("^%s*$") then
			error(("agents: the task for %s is empty"):format(name), 0)
		end
		if seen[name] then
			error(("agents: %s is given two tasks in one call; an agent takes one at a time"):format(name), 0)
		end
		seen[name] = true
		local busy = false
		for _, agent in fleet.agents do
			busy = busy or agent.name == name and agent.state ~= "idle"
			if agent.name == name and agent.runs > 0 and item.copy ~= nil and item.copy ~= agent.copy then
				error(("agents: %s works %s, as its first task set; an agent keeps that, so give the other way of "
					.. "working to a new name"):format(name, if agent.copy then "in a copy" else "in the project"), 0)
			end
		end
		if busy and not stop then
			error(("agents: %s is still at work on its last task. Wait for its report, with agents() and no "
				.. "tasks, before you send it more, or stop it with { name = %q, stop = true }."):format(name, name), 0)
		elseif stop and not busy then
			error(("agents: %s is not at work, so there is nothing to stop"):format(name), 0)
		end
		table.insert(sends, { name = name, task = task, stop = stop, copy = item.copy })
	end
	return sends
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
		if live.agent then
			error("agents: an agent has no agents of its own", 0)
		end
		local sends = checked_tasks(tasks)
		if not host.judge_pinned and host.judge_owed() > 0 then
			for _, send in sends do
				if send.task then
					error("agents: the judge still owes a verdict. Call submit() with no note to collect it before "
						.. "starting agents.", 0)
				end
			end
		end
		for _, send in sends do
			live.shared_since = live.shared_since or file_clock()
			local agent = agent_named(send.name)
			local waiting = table.find(fleet.waiting, agent)
			if send.task then
				agent.task, agent.state, agent.report = send.task, "waiting", nil
				agent.copy = if agent.runs == 0 then send.copy == true else agent.copy
				agent.runs += 1
				table.insert(fleet.waiting, agent)
			elseif waiting then
				table.remove(fleet.waiting, waiting)
				agent.state = "idle"
				agent.report = ("[agent %s: stopped as you asked, before it began]"):format(agent.name)
			elseif agent.id then
				agent.stopping = host.stop(agent.id)
			end
		end

		local function take_in(id: number, returned: boolean, text: string)
			for _, agent in fleet.agents do
				if agent.id == id then
					finish(agent, returned, text)
				end
			end
		end
		local until_time = os.clock() + M.agent_wait
		while true do
			while true do
				local id: number?, returned: boolean, text: string = host.wait(0)
				if not id then
					break
				end
				take_in(id, returned, text)
			end
			local working = #at_work() - #fleet.waiting
			while #fleet.waiting > 0 and working < math.max(M.agent_limit, 1) do
				if start(table.remove(fleet.waiting, 1) :: Agent) then
					working += 1
				end
			end
			local left = until_time - os.clock()
			if working == 0 or left <= 0 then
				break
			end
			local id: number?, returned: boolean, text: string = host.wait(left)
			if not id then
				break
			end
			take_in(id, returned, text)
		end

		local lines: { string } = {}
		local busy = 0
		for _, agent in fleet.agents do
			if agent.report then
				table.insert(lines, agent.report)
				agent.report = nil
			elseif agent.state == "working" then
				busy += 1
				table.insert(lines, ("[agent %s: still at work, %.0f s so far]"):format(agent.name, os.clock() - agent.started))
			elseif agent.state == "waiting" then
				busy += 1
				table.insert(lines, ("[agent %s: waiting for one of the %d places at work]"):format(agent.name,
					math.max(M.agent_limit, 1)))
			end
		end
		if busy > 0 then
			table.insert(lines, "agents() with no tasks waits for the agents still at work.")
		elseif #lines == 0 then
			local names = {}
			for _, agent in fleet.agents do
				table.insert(names, agent.name)
			end
			return if #names > 0
				then "No agent is at work, and you have every report. Your agents so far: " .. table.concat(names, ", ") .. "."
				else "You have no agents yet: give agents a list of tasks."
		end
		return table.concat(lines, "\n\n")
	end,
})

M.workflow = host.workflow :: string?

function M.lead_prompt(): string?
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
		local skill = found[1]
		return ("# Workflow\n\nThis session follows the %s workflow, whatever the task: its instructions are below, already "
			.. "loaded, and they are yours to follow from the first step.\n\n%s"):format(skill.name, M.skill(skill.name))
	elseif #found > 1 then
		error(("the workflow %s matches several skills; name one exactly"):format(name), 0)
	end
	error(("the workflow %s needs a skill of that name, and there is none"):format(name), 0)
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
	for _, name in host.list(".hx/log") or {} do
		if name:match("%.json$") and not name:match("%-sub%-%d+%.json$") then
			local epoch, fraction = name:match("^%d+%-%d+%-t(%d+)n(%d+)x%w+%.json$")
			local seconds, nanos = tonumber(epoch), tonumber(fraction)
			if not seconds or not nanos then
				local stat = host.stat(".hx/log/" .. name)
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
	local ok, saved = pcall(json.decode, or_raise(host.read(path)))
	if not ok or type(saved) ~= "table" or type(saved.steps) ~= "table" then
		error(("--resume: %s is not a conversation hx saved"):format(path), 0)
	end
	talk.steps = saved.steps
	if host.permission_resume and type(saved.seen) == "table" then
		for path, revision in saved.seen do
			if type(path) == "string" and type(revision) == "string" then
				live.seen[path] = revision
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

function M.main(): number
	local base = M.system_prompt()
	fleet.base = base
	local system = base
	local lead = M.lead_prompt()
	if lead then
		system ..= "\n\n" .. lead
	end
	local talk = Conversation.new()
	talk.on_answer = function()
		save(system, talk.steps, log_path)
	end
	local task = table.concat(host.args, " ")
	if host.resume then
		local saved_system = M.resumed(talk, host.resume)
		if host.permission_resume and saved_system then
			system = saved_system
		end
	end

	local restarting = false
	if host.file_permission and not host.judged then
		talk.permission = function(answered: boolean): boolean?
			if not answered then
				host.file_permission("watch")
			else
				local granted = host.file_permission("ask", log_path)
				if granted then
					local saved, why = save(system, talk.steps, log_path, true, talk.replies)
					if not saved then
						host.log(M.printable("hx: cannot save the conversation for restart: " .. tostring(why)))
					else
						restarting = host.file_permission("commit") == true
					end
				elseif granted == false then
					talk:say("The user declined the access request. Do not ask again for that path; report the denial and stop.")
				end
			end
			return restarting
		end
	end

	if not host.interactive then
		local ok, err
		if host.permission_resume and talk:state() == "ready" then
			talk:say("hx restarted with the access the user approved: " .. host.permission_resume
				.. ". The denied call was not replayed. Continue the task.")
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
		if not restarting then
			talk.replies = nil
			save(system, talk.steps, log_path)
			report()
		end
		if not ok then
			error(err, 0)
		end
		return 0
	end
	local function run_turn(fn: (...any) -> (), ...: any)
		local ok, err = host.try(fn, system, talk, ...)
		if not ok then
			if err == "terminated" then
				save(system, talk.steps, log_path)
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
		if not restarting then
			talk.replies = nil
			save(system, talk.steps, log_path)
		end
	end

	progress(("hx: %s in %s. Ctrl-C stops a turn, Ctrl-D leaves."):format(M.model, host.cwd))
	if host.permission_resume and talk:state() == "ready" then
		talk:say("hx restarted with the access the user approved: " .. host.permission_resume
			.. ". The denied call was not replayed. Continue the task.")
		run_turn(M.turn)
	end
	while not restarting do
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
	if not restarting then
		report()
	end
	return 0
end

return M
