--!strict

local real_host = host
local real_json = json

export type Rng = {
	seed: number,
	state: number,
	u32: (Rng) -> number,
	float: (Rng) -> number,
	int: (Rng, number, number) -> number,
	chance: (Rng, number) -> boolean,
	pick: <T>(Rng, { T }) -> T,
}

export type PostReply = {
	latency_ticks: number?,
	status: number?,
	text: string?,
	retry_after: number?,
	err: string?,
	hang: boolean?,
}

export type ShReply = {
	latency_ticks: number?,
	out: string?,
	err: string?,
	code: number?,
	signal: number?,
	timed_out: boolean?,
	omitted: number?,
	err_omitted: number?,
	on_done: (() -> ())?,
}

export type TraceEvent = {
	tick: number,
	proc: number,
	kind: string,
	detail: string,
}

export type Sources = {
	loop: string,
	extensions: { [string]: string },
	skills: { [string]: string },
	initializers: { [string]: string },
}

type FileNode = {
	kind: "file",
	visible: string,
	durable: string?,
	mode: string,
	mtime: number,
	rev: number,
}
type DirNode = {
	kind: "dir",
	mode: string,
	mtime: number,
	rev: number,
}
type LinkNode = {
	kind: "link",
	target: string,
	mode: string,
	mtime: number,
	rev: number,
}
type VfsNode = FileNode | DirNode | LinkNode

type WaitState =
	{ kind: "runnable" }
	| { kind: "sleep", wake_tick: number }
	| { kind: "io", wake_tick: number, timeout_tick: number?, payload: any }
	| { kind: "wait_children", deadline_tick: number?, filter: { [number]: any }? }
	| { kind: "done", returned: boolean, text: string }

type Process = {
	id: number,
	parent: number?,
	co: thread,
	cwd: string,
	tmpdir: string,
	write_roots: { string }?,
	is_child: boolean,
	deadline_tick: number?,
	tries: number,
	signal: string?,
	wait: WaitState,
	children: { number },
}

export type SimConfig = {
	seed: number,
	max_ticks: number?,
	provider: string?,
	model: string?,
	effort: string?,
	chat_priority: string?,
	quiet: boolean?,
	sandboxed: boolean?,
	args: { string }?,
	sources: Sources,
	on_post: ((Process, string, string, { [string]: any }?, Rng) -> PostReply)?,
	on_sh: ((Process, any, { [string]: any }?, Rng) -> ShReply?)?,
	on_tick: ((any) -> ())?,
}

local M = {}

function M.make_reply(
	steps: { any },
	status: string,
	input_tokens: number,
	output_tokens: number,
	cached_ratio: number?
): string
	return real_json.encode({
		status = status,
		steps = steps,
		usage = {
			total_input_tokens = input_tokens,
			total_cached_tokens = math.floor(input_tokens * (cached_ratio or 0.5)),
			total_output_tokens = output_tokens,
		},
	})
end

function M.assert_conversation_valid(talk: any, seed: number, label: string)
	local problem = talk:problem()
	if problem ~= nil then
		error(("seed=%d [%s]: invalid conversation: %s"):format(seed, label, tostring(problem)), 0)
	end
	local open_calls: { [string]: boolean } = {}
	for i, step in talk.steps do
		if step.type == "function_call" then
			assert(
				type(step.id) == "string" and step.id ~= "",
				("seed=%d [%s]: missing call id at %d"):format(seed, label, i)
			)
			open_calls[step.id] = true
		elseif step.type == "function_result" then
			assert(
				type(step.call_id) == "string" and open_calls[step.call_id],
				("seed=%d [%s]: unmatched result %s at %d"):format(seed, label, tostring(step.call_id), i)
			)
			open_calls[step.call_id] = nil
		end
	end
	for id in open_calls do
		error(("seed=%d [%s]: unanswered tool call %s"):format(seed, label, id), 0)
	end
end

local function new_rng(seed: number): Rng
	local s = bit32.band(math.floor(seed), 0xffffffff)
	if s == 0 then
		s = 0x9e3779b9
	end
	local rng = { seed = seed, state = s } :: any
	function rng.u32(self: Rng): number
		local x = self.state
		x = bit32.bxor(x, bit32.lshift(x, 13))
		x = bit32.bxor(x, bit32.rshift(x, 17))
		x = bit32.bxor(x, bit32.lshift(x, 5))
		self.state = bit32.band(x, 0xffffffff)
		return self.state
	end
	function rng.float(self: Rng): number
		return self:u32() / 4294967296
	end
	function rng.int(self: Rng, lo: number, hi: number): number
		assert(hi >= lo, "rng.int: hi < lo")
		return lo + (self:u32() % (hi - lo + 1))
	end
	function rng.chance(self: Rng, p: number): boolean
		return self:float() < p
	end
	function rng.pick<T>(self: Rng, list: { T }): T
		assert(#list > 0, "rng.pick: empty list")
		return list[self:int(1, #list)]
	end
	return rng
end

M.new_rng = new_rng

local function fnv1a_step(h: number, text: string): number
	for i = 1, #text do
		h = bit32.bxor(h, string.byte(text, i))
		local lo = bit32.band(h, 0xffff)
		local hi = bit32.rshift(h, 16)
		local prod_lo = lo * 0x0193
		local prod_hi = hi * 0x0193 + lo * 0x0100 + bit32.rshift(prod_lo, 16)
		h = bit32.bor(bit32.band(prod_lo, 0xffff), bit32.lshift(bit32.band(prod_hi, 0xffff), 16))
	end
	return h
end

local function normalize_path(cwd: string, raw: string): string
	local joined = if raw:sub(1, 1) == "/" then raw else cwd .. "/" .. raw
	local parts: { string } = {}
	for part in joined:gmatch("[^/]+") do
		if part == ".." then
			if #parts > 0 then
				table.remove(parts)
			end
		elseif part ~= "." and part ~= "" then
			table.insert(parts, part)
		end
	end
	return "/" .. table.concat(parts, "/")
end

local function parent_dir(path: string): string
	if path == "/" then
		return "/"
	end
	local p = path:match("^(.*)/[^/]+$")
	return if p and p ~= "" then p else "/"
end

local function is_beneath(path: string, root: string): boolean
	if root == "/" then
		return true
	end
	return path == root or path:sub(1, #root + 1) == root .. "/"
end

local function format_utc(fmt: string, epoch: number): string
	local days = math.floor(epoch / 86400)
	local rem = epoch - days * 86400
	local hour = math.floor(rem / 3600)
	rem -= hour * 3600
	local min = math.floor(rem / 60)
	local sec = math.floor(rem - min * 60)
	local z = days + 719468
	local era = math.floor(z / 146097)
	local doe = z - era * 146097
	local yoe = math.floor((doe - math.floor(doe / 1460) + math.floor(doe / 36524) - math.floor(doe / 146096)) / 365)
	local y = yoe + era * 400
	local doy = doe - (365 * yoe + math.floor(yoe / 4) - math.floor(yoe / 100))
	local mp = math.floor((5 * doy + 2) / 153)
	local d = doy - math.floor((153 * mp + 2) / 5) + 1
	local m = mp + (if mp < 10 then 3 else -9)
	if m <= 2 then
		y += 1
	end
	if fmt == "%Y-%m-%d" then
		return ("%04d-%02d-%02d"):format(y, m, d)
	elseif fmt == "%Y%m%d-%H%M%S" then
		return ("%04d%02d%02d-%02d%02d%02d"):format(y, m, d, hour, min, sec)
	end
	return ("%04d-%02d-%02dT%02d:%02d:%02dZ"):format(y, m, d, hour, min, sec)
end

local function glob_to_pattern(glob: string): string
	local out: { string } = { "^" }
	local i = 1
	while i <= #glob do
		if glob:sub(i, i + 2) == "**/" then
			table.insert(out, ".*")
			i += 3
		elseif glob:sub(i, i + 1) == "**" then
			table.insert(out, ".*")
			i += 2
		else
			local c = glob:sub(i, i)
			if c == "*" then
				table.insert(out, "[^/]*")
			elseif c == "?" then
				table.insert(out, "[^/]")
			elseif c:match("[%^%$%(%)%%%.%[%]%+%-%?]") then
				table.insert(out, "%" .. c)
			else
				table.insert(out, c)
			end
			i += 1
		end
	end
	table.insert(out, "$")
	return table.concat(out)
end

local function reject_unknown_options(fname: string, opts: { [string]: any }?, names: { string })
	assert(opts == nil or type(opts) == "table", fname .. ": table expected")
	for name in opts or {} do
		if not table.find(names, name) then
			error(("%s: unknown option %q; it takes %s"):format(fname, tostring(name), table.concat(names, ", ")), 0)
		end
	end
end

local SH_OPTIONS = {
	"timeout", "input", "cwd", "env", "read", "write", "inert", "hangup", "split", "network",
}

function M.new(config: SimConfig)
	local rng = new_rng(config.seed)
	local tick_secs = 0.01
	local max_ticks = config.max_ticks or 2000000
	local wall_base = 1767000000
	local project = "/sim/project"
	local copies = "/sim/copies"
	local tmpdir = "/sim/tmp"
	local home = "/sim/home"
	local sandboxed = if config.sandboxed == nil then true else config.sandboxed

	local tick = 0
	local rev_seq = 0
	local next_proc_id = 0
	local procs: { [number]: Process } = {}
	local proc_order: { number } = {}
	local current_proc: Process = nil :: any
	local trace: { TraceEvent } = {}
	local logs: { string } = {}
	local nodes: { [string]: VfsNode } = {}
	local denied_read: { [string]: boolean } = {}
	local denied_write: { [string]: boolean } = {}
	local max_concurrent_children = 0
	local total_spawns = 0

	local function now_secs(): number
		return tick * tick_secs
	end

	local function now_wall(): (number, number)
		local total = wall_base + now_secs()
		local sec = math.floor(total)
		local ns = math.floor((total - sec) * 1e9 + 0.5)
		if ns >= 1000000000 then
			sec += 1
			ns -= 1000000000
		end
		return sec, ns
	end

	local function now_mtime(): number
		return wall_base + now_secs()
	end

	local function record(kind: string, detail: string)
		local pid = if current_proc then current_proc.id else 0
		table.insert(trace, { tick = tick, proc = pid, kind = kind, detail = detail })
	end

	local function touch_dir(path: string)
		local norm = normalize_path("/", path)
		local node = nodes[norm]
		if node and node.kind == "dir" then
			rev_seq += 1
			node.rev = rev_seq
			node.mtime = now_mtime()
		end
	end

	local function ensure_dir(path: string, mode: string?)
		local norm = normalize_path("/", path)
		local cur = ""
		for part in norm:gmatch("[^/]+") do
			cur ..= "/" .. part
			if not nodes[cur] then
				rev_seq += 1
				nodes[cur] = { kind = "dir", mode = mode or "0755", mtime = now_mtime(), rev = rev_seq }
			end
		end
		if not nodes["/"] then
			rev_seq += 1
			nodes["/"] = { kind = "dir", mode = "0755", mtime = now_mtime(), rev = rev_seq }
		end
	end

	ensure_dir(project)
	ensure_dir(copies)
	ensure_dir(tmpdir)
	ensure_dir(home)

	local function resolve_path(path: string): string
		local cwd = if current_proc then current_proc.cwd else project
		return normalize_path(cwd, path)
	end

	local function vfs_write(path: string, data: string, durable: boolean?): (boolean, string?)
		local norm = resolve_path(path)
		if denied_write[norm] then
			return false, norm .. ": Permission denied"
		end
		ensure_dir(parent_dir(norm))
		local existing = nodes[norm]
		if existing and existing.kind == "dir" then
			return false, norm .. ": Is a directory"
		end
		rev_seq += 1
		local prev_durable = if existing and existing.kind == "file" then existing.durable else nil
		local prev_mode = if existing and existing.kind == "file" then existing.mode else "0644"
		nodes[norm] = {
			kind = "file",
			visible = data,
			durable = if durable then data else prev_durable,
			mode = prev_mode,
			mtime = now_mtime(),
			rev = rev_seq,
		}
		if not existing then
			touch_dir(parent_dir(norm))
		end
		record("write", norm .. " (" .. tostring(#data) .. "B)")
		return true, nil
	end

	local function vfs_sync(path: string?)
		if path then
			local norm = resolve_path(path)
			local node = nodes[norm]
			if node and node.kind == "file" then
				node.durable = node.visible
			end
			return
		end
		local keys: { string } = {}
		for k in nodes do
			table.insert(keys, k)
		end
		table.sort(keys)
		for _, k in keys do
			local node = nodes[k]
			if node.kind == "file" then
				node.durable = node.visible
			end
		end
		record("sync", "all")
	end

	local function vfs_crash()
		local keys: { string } = {}
		for k in nodes do
			table.insert(keys, k)
		end
		table.sort(keys)
		local lost = 0
		for _, k in keys do
			local node = nodes[k]
			if node.kind == "file" then
				if node.durable == nil then
					nodes[k] = nil
					touch_dir(parent_dir(k))
					lost += 1
				elseif node.visible ~= node.durable then
					rev_seq += 1
					node.visible = node.durable
					node.rev = rev_seq
					lost += 1
				end
			end
		end
		record("crash", "lost=" .. tostring(lost))
	end

	local function vfs_symlink(path: string, target: string): (boolean, string?)
		local norm = resolve_path(path)
		ensure_dir(parent_dir(norm))
		rev_seq += 1
		nodes[norm] = {
			kind = "link",
			target = target,
			mode = "0777",
			mtime = now_mtime(),
			rev = rev_seq,
		}
		touch_dir(parent_dir(norm))
		record("symlink", norm .. " -> " .. target)
		return true, nil
	end

	local function resolve_links(norm: string): (string?, string?)
		local cur = norm
		for _ = 1, 40 do
			local parts = cur:split("/")
			local built = ""
			local followed = false
			for i = 2, #parts do
				local part = parts[i]
				if part ~= "" then
					local candidate = built .. "/" .. part
					local n = nodes[candidate]
					if n and n.kind == "link" then
						local base = if built == "" then "/" else built
						local target = normalize_path(base, n.target)
						if i < #parts then
							local rest = table.concat(parts, "/", i + 1)
							cur = normalize_path(target, rest)
						else
							cur = target
						end
						followed = true
						break
					end
					built = candidate
				end
			end
			if not followed then
				return cur, nil
			end
		end
		return nil, norm .. ": Too many levels of symbolic links"
	end

	local function vfs_read(path: string, opts: { [string]: any }?): (string?, string?)
		local norm = resolve_path(path)
		local target, lerr = resolve_links(norm)
		if not target then
			return nil, lerr
		end
		if denied_read[norm] or denied_read[target] then
			return nil, norm .. ": Permission denied"
		end
		if opts and opts.beneath then
			local cwd = if current_proc then current_proc.cwd else project
			if not is_beneath(norm, cwd) or not is_beneath(target, cwd) then
				return nil, norm .. ": outside cwd"
			end
		end
		local node = nodes[target]
		if not node then
			return nil, norm .. ": No such file or directory"
		end
		if node.kind ~= "file" then
			return nil, norm .. ": Is a directory"
		end
		if opts and type(opts.max_bytes) == "number" and #node.visible > opts.max_bytes then
			return nil, norm .. ": exceeds max_bytes"
		end
		return node.visible, nil
	end

	local function vfs_stat(path: string): ({ [string]: any }?, string?)
		local norm = resolve_path(path)
		local node = nodes[norm]
		if not node then
			return nil, norm .. ": No such file or directory"
		end
		return {
			type = node.kind,
			size = if node.kind == "file" then #node.visible else 0,
			mtime = node.mtime,
			mode = node.mode,
			target = if node.kind == "link" then node.target else nil,
			revision = ("%s:%d"):format(norm, node.rev),
		}, nil
	end

	local function vfs_list(dir: string): ({ string }?, string?)
		local norm = resolve_path(dir)
		local node = nodes[norm]
		if not node then
			return nil, norm .. ": No such file or directory"
		end
		if node.kind ~= "dir" then
			return nil, norm .. ": Not a directory"
		end
		local prefix = if norm == "/" then "/" else norm .. "/"
		local out: { string } = {}
		for k, child in nodes do
			if k ~= norm and k:sub(1, #prefix) == prefix then
				local rest = k:sub(#prefix + 1)
				if not rest:find("/", 1, true) then
					table.insert(out, if child.kind == "dir" then rest .. "/" else rest)
				end
			end
		end
		table.sort(out)
		return out, nil
	end

	local function vfs_walk(dir: string, opts: { [string]: any }?): ({ string }?, string?)
		local norm = resolve_path(dir)
		local node = nodes[norm]
		if not node or node.kind ~= "dir" then
			return nil, norm .. ": Not a directory"
		end
		local max_depth = if opts and type(opts.depth) == "number" then opts.depth else nil
		local pat = if opts and type(opts.glob) == "string" then glob_to_pattern(opts.glob) else nil
		local prefix = if norm == "/" then "/" else norm .. "/"
		local out: { string } = {}
		for k, child in nodes do
			if child.kind == "file" and k:sub(1, #prefix) == prefix then
				local rel = k:sub(#prefix + 1)
				if not rel:find("^%.git/") and not rel:find("/%.git/") then
					local depth = select(2, rel:gsub("/", "/"))
					if (not max_depth or depth <= max_depth) and (not pat or rel:match(pat)) then
						table.insert(out, rel)
					end
				end
			end
		end
		table.sort(out)
		return out, nil
	end

	local function vfs_remove(path: string)
		local norm = resolve_path(path)
		local prefix = norm .. "/"
		local doomed: { string } = {}
		for k in nodes do
			if k == norm or k:sub(1, #prefix) == prefix then
				table.insert(doomed, k)
			end
		end
		for _, k in doomed do
			nodes[k] = nil
		end
		if #doomed > 0 then
			touch_dir(parent_dir(norm))
		end
	end

	local function vfs_rename(src: string, dst: string): boolean
		local from = resolve_path(src)
		local to = resolve_path(dst)
		local node = nodes[from]
		if not node then
			return false
		end
		ensure_dir(parent_dir(to))
		if node.kind == "file" then
			node.durable = node.visible
			rev_seq += 1
			node.rev = rev_seq
			node.mtime = now_mtime()
			nodes[to] = node
			nodes[from] = nil
			touch_dir(parent_dir(from))
			touch_dir(parent_dir(to))
			return true
		end
		return false
	end

	local function vfs_chmod(path: string, mode_spec: string)
		local norm = resolve_path(path)
		local node = nodes[norm]
		if node and mode_spec == "u+x" then
			node.mode = "0755"
		end
	end

	local function vfs_copy_tree(src: string, dst: string)
		local from = resolve_path(src)
		local to = resolve_path(dst)
		local src_node = nodes[from]
		if not src_node then
			return
		end
		if src_node.kind == "file" then
			vfs_write(to, src_node.visible, true)
			return
		end
		ensure_dir(to)
		local prefix = if from == "/" then "/" else from .. "/"
		local keys: { string } = {}
		for k in nodes do
			if k ~= from and k:sub(1, #prefix) == prefix then
				table.insert(keys, k)
			end
		end
		table.sort(keys)
		for _, k in keys do
			local rel = k:sub(#prefix + 1)
			local target = to .. "/" .. rel
			local n = nodes[k]
			if n.kind == "dir" then
				ensure_dir(target, n.mode)
			elseif n.kind == "file" then
				vfs_write(target, n.visible, true)
			end
		end
	end

	local function ticks_for(seconds: number): number
		if seconds <= 0 then
			return 0
		end
		return math.max(1, math.ceil(seconds / tick_secs))
	end

	local function check_proc_interrupts(proc: Process?)
		if not proc then
			return
		end
		if proc.signal then
			error(proc.signal, 0)
		end
		if proc.deadline_tick and tick >= proc.deadline_tick then
			error("timeout", 0)
		end
	end

	local function count_active_children(parent_id: number): number
		local parent = procs[parent_id]
		if not parent then
			return 0
		end
		local active = 0
		for _, cid in parent.children do
			local c = procs[cid]
			if c and c.wait.kind ~= "done" then
				active += 1
			end
		end
		return active
	end

	local function wake_parent(child: Process)
		if not child.parent then
			return
		end
		local parent = procs[child.parent]
		if not parent or parent.wait.kind ~= "wait_children" then
			return
		end
		local filter = parent.wait.filter
		if not filter or filter[child.id] ~= nil then
			parent.wait = { kind = "runnable" } :: WaitState
		end
	end

	local sim_host: { [string]: any } = {}
	local base_env: { [string]: any } = {}

	local function make_sim_math(): { [string]: any }
		local m: { [string]: any } = {}
		for k, v in math :: any do
			m[k] = v
		end
		m.random = function(a: number?, b: number?): number
			if a == nil then
				return rng:float()
			elseif b == nil then
				return rng:int(1, math.floor(a))
			else
				return rng:int(math.floor(a), math.floor(b))
			end
		end
		m.randomseed = function()
			error("math.randomseed is forbidden inside DST", 0)
		end
		return m
	end

	local function make_sim_os(): { [string]: any }
		return {
			clock = function(): number
				return now_secs()
			end,
			time = function(): number
				local sec = now_wall()
				return sec
			end,
			date = function(fmt: string?, epoch: number?): string
				local t = if epoch ~= nil then epoch else (now_wall())
				return format_utc(fmt or "%Y-%m-%d", t)
			end,
		}
	end

	local sim_math = make_sim_math()
	local sim_os = make_sim_os()

	local function sim_print(...: any)
	end

	local function build_base_env(): { [string]: any }
		local env: { [string]: any } = {
			assert = assert,
			bit32 = bit32,
			buffer = buffer,
			coroutine = coroutine,
			error = error,
			getmetatable = getmetatable,
			host = sim_host,
			ipairs = ipairs,
			json = real_json,
			math = sim_math,
			next = next,
			os = sim_os,
			pairs = pairs,
			pcall = pcall,
			print = sim_print,
			rawequal = rawequal,
			rawget = rawget,
			rawlen = rawlen,
			rawset = rawset,
			select = select,
			setmetatable = setmetatable,
			string = string,
			table = table,
			tonumber = tonumber,
			tostring = tostring,
			type = type,
			typeof = typeof,
			unpack = unpack,
			utf8 = utf8,
			xpcall = xpcall,
		}
		env._G = env
		return env
	end

	base_env = build_base_env()

	local function run_builtin_sh(command: any): ShReply?
		if type(command) == "string" then
			local cmd: string = command
			if cmd == "command -v rg" then
				return { out = "", code = 1, latency_ticks = 0 }
			end
			if cmd:find("git ls%-files") then
				return { out = "", code = 1, latency_ticks = 0 }
			end
			return nil
		end
		if type(command) ~= "table" or #command == 0 then
			return nil
		end
		local prog = command[1]
		if prog == "mkdir" then
			local target = command[#command]
			ensure_dir(resolve_path(target))
			return { out = "", code = 0, latency_ticks = 1 }
		elseif prog == "rm" then
			local target = command[#command]
			vfs_remove(target)
			return { out = "", code = 0, latency_ticks = 1 }
		elseif prog == "chmod" then
			local target = command[#command]
			if command[2] == "u+x" then
				vfs_chmod(target, "u+x")
			end
			return { out = "", code = 0, latency_ticks = 0 }
		elseif prog == "mv" then
			local src, dst = command[#command - 1], command[#command]
			local ok = vfs_rename(src, dst)
			return { out = if ok then "" else "mv failed", code = if ok then 0 else 1, latency_ticks = 1 }
		elseif prog == "cp" then
			local src, dst = command[#command - 1], command[#command]
			local data, err = vfs_read(src)
			if not data then
				return { out = tostring(err), code = 1, latency_ticks = 1 }
			end
			local ok, werr = vfs_write(dst, data, true)
			return { out = if ok then "" else tostring(werr), code = if ok then 0 else 1, latency_ticks = 1 }
		end
		return nil
	end

	sim_host.args = config.args or {}
	sim_host.cwd = project
	sim_host.provider = config.provider or "gemini"
	sim_host.model = config.model or "gemini-4-helium"
	sim_host.effort = config.effort or "high"
	sim_host.chat_priority = config.chat_priority or "default"
	sim_host.sandboxed = sandboxed
	sim_host.quiet = if config.quiet ~= nil then config.quiet else true
	sim_host.tty = false
	sim_host.interactive = false
	sim_host.model_explicit = true
	sim_host.copies = copies
	sim_host.workflow = nil
	sim_host.resume = nil
	sim_host.default_loop = config.sources.loop
	sim_host.endpoints = { session = true }
	sim_host.extensions = config.sources.extensions
	sim_host.skills = config.sources.skills
	sim_host.initializers = config.sources.initializers

	sim_host.wall_time = function(): (number, number)
		return now_wall()
	end

	sim_host.env = function(name: string): string?
		local proc = current_proc
		if name == "TMPDIR" then
			return if proc then proc.tmpdir else tmpdir
		elseif name == "HOME" then
			return home
		end
		return nil
	end

	sim_host.log = function(text: string)
		table.insert(logs, text)
	end

	sim_host.input = function(): string?
		return nil
	end

	sim_host.printable = function(text: string): string
		return real_host.printable(text)
	end

	sim_host.clip = function(text: string, limit: number): (string, string?)
		return real_host.clip(text, limit)
	end

	sim_host.load = function(source: string, name: string?, env: { [any]: any }?): ((...any) -> ...any)?
		local chunk, err = real_host.load(source, name, if env == nil then base_env else env)
		if not chunk then
			return nil, err
		end
		return chunk
	end

	sim_host.read = function(path: string, opts: { [string]: any }?): (string?, string?)
		reject_unknown_options("host.read", opts, { "beneath", "max_bytes" })
		check_proc_interrupts(current_proc)
		return vfs_read(path, opts)
	end

	sim_host.write = function(path: string, data: string, opts: { [string]: any }?): (boolean?, string?)
		reject_unknown_options("host.write", opts, { "create_only", "expected_revision" })
		check_proc_interrupts(current_proc)
		local norm = resolve_path(path)
		if current_proc.write_roots ~= nil then
			local allowed = false
			for _, root in current_proc.write_roots do
				if is_beneath(norm, root) then
					allowed = true
					break
				end
			end
			if not allowed then
				return nil, norm .. ": Permission denied"
			end
		end
		if opts ~= nil then
			local existing = nodes[norm]
			if opts.create_only == true and existing then
				return nil, norm .. ": File exists"
			end
			if type(opts.expected_revision) == "string" then
				local cur_rev = if existing then ("%s:%d"):format(norm, existing.rev) else nil
				if cur_rev ~= opts.expected_revision then
					return nil, norm .. ": revision mismatch"
				end
			end
		end
		local ok, err = vfs_write(path, data, false)
		if not ok then
			return nil, err
		end
		return true, nil
	end

	sim_host.stat = function(path: string): ({ [string]: any }?, string?)
		return vfs_stat(path)
	end

	sim_host.list = function(dir: string): ({ string }?, string?)
		return vfs_list(dir)
	end

	sim_host.walk = function(dir: string, opts: { [string]: any }?): ({ string }?, string?)
		reject_unknown_options("host.walk", opts, { "glob", "depth" })
		return vfs_walk(dir, opts)
	end

	sim_host.sleep = function(seconds: number)
		local proc = current_proc
		check_proc_interrupts(proc)
		local target = tick + ticks_for(seconds)
		if proc.deadline_tick and proc.deadline_tick < target then
			target = proc.deadline_tick
		end
		record("sleep", ("%.3fs"):format(seconds))
		proc.wait = { kind = "sleep", wake_tick = target } :: WaitState
		coroutine.yield()
		check_proc_interrupts(proc)
	end

	sim_host.post = function(endpoint: string, body: string, opts: { [string]: any }?): (any, any, any)
		reject_unknown_options("host.post", opts, { "timeout", "model", "boundary" })
		local proc = current_proc
		check_proc_interrupts(proc)
		local reply: PostReply = if config.on_post
			then config.on_post(proc, endpoint, body, opts, rng)
			else { status = 500, text = "no simulated endpoint handler", latency_ticks = 1 }
		local latency = reply.latency_ticks or 1
		local req_timeout = if opts and type(opts.timeout) == "number" then opts.timeout else 600
		local timeout_tick = tick + ticks_for(req_timeout)
		local wake = if reply.hang then timeout_tick else tick + math.max(1, latency)
		if wake > timeout_tick then
			wake = timeout_tick
		end
		if proc.deadline_tick and proc.deadline_tick < wake then
			wake = proc.deadline_tick
		end
		record("post", endpoint .. " lat=" .. tostring(latency))
		proc.wait = { kind = "io", wake_tick = wake, timeout_tick = timeout_tick, payload = reply }
		coroutine.yield()
		check_proc_interrupts(proc)
		if reply.hang or tick >= timeout_tick then
			return nil, "Operation timed out"
		end
		if reply.err then
			return nil, reply.err
		end
		if reply.retry_after and reply.retry_after > 0 then
			return reply.status, reply.text or "", reply.retry_after
		end
		return reply.status, reply.text or ""
	end

	sim_host.sh = function(command: any, opts: { [string]: any }?): { [string]: any }
		reject_unknown_options("host.sh", opts, SH_OPTIONS)
		local proc = current_proc
		check_proc_interrupts(proc)
		local reply: ShReply? = nil
		if config.on_sh then
			reply = config.on_sh(proc, command, opts, rng)
		end
		if not reply then
			reply = run_builtin_sh(command)
		end
		local sh_reply: ShReply = reply or { out = "simulated command unsupported", code = 1, latency_ticks = 1 }
		local latency = sh_reply.latency_ticks or 0
		local timed_out = sh_reply.timed_out or false
		local code = sh_reply.code or 0
		local started_tick = tick
		if latency > 0 then
			local wake = tick + latency
			local timeout_tick: number? = nil
			if opts and type(opts.timeout) == "number" then
				timeout_tick = tick + ticks_for(opts.timeout)
				if wake > timeout_tick then
					wake = timeout_tick
				end
			end
			if proc.deadline_tick and proc.deadline_tick < wake then
				wake = proc.deadline_tick
			end
			proc.wait = { kind = "io", wake_tick = wake, timeout_tick = timeout_tick, payload = sh_reply } :: WaitState
			coroutine.yield()
			if sh_reply.on_done then
				sh_reply.on_done()
			end
			check_proc_interrupts(proc)
			if timeout_tick and tick >= timeout_tick and sh_reply.timed_out == nil then
				timed_out = true
				code = 124
			end
		elseif sh_reply.on_done then
			sh_reply.on_done()
		end
		return {
			out = sh_reply.out or "",
			err = sh_reply.err or "",
			code = code,
			signal = sh_reply.signal,
			timed_out = timed_out,
			seconds = (tick - started_tick) * tick_secs,
			omitted = sh_reply.omitted,
			err_omitted = sh_reply.err_omitted,
		}
	end

	sim_host.try = function(fn: (...any) -> ...any, ...: any): (boolean, ...any)
		local proc = current_proc
		proc.tries += 1
		local results = table.pack(pcall(fn, ...))
		proc.tries -= 1
		if proc.signal then
			local sig = proc.signal
			if proc.tries == 0 then
				proc.signal = nil
			end
			return false, sig
		end
		local ok_flag: boolean = results[1]
		return ok_flag, table.unpack(results, 2, results.n)
	end

	sim_host.timed = function(seconds: number, fn: (...any) -> ...any, ...: any): (boolean, ...any)
		local proc = current_proc
		local prev_deadline = proc.deadline_tick
		local limit_tick = tick + ticks_for(seconds)
		proc.deadline_tick = if prev_deadline then math.min(prev_deadline, limit_tick) else limit_tick
		proc.tries += 1
		local results: { [number]: any, n: number }
		if proc.signal then
			results = table.pack(false, proc.signal)
		elseif tick >= (proc.deadline_tick :: number) then
			results = table.pack(false, "timeout")
		else
			results = table.pack(pcall(fn, ...))
		end
		proc.tries -= 1
		proc.deadline_tick = prev_deadline
		if proc.signal then
			local sig = proc.signal
			if proc.tries == 0 then
				proc.signal = nil
			end
			return false, sig
		end
		local ok_flag: boolean = results[1]
		return ok_flag, table.unpack(results, 2, results.n)
	end

	sim_host.spawn = function(first: any, ...: any): number
		local parent = current_proc
		check_proc_interrupts(parent)
		assert(not parent.is_child, "host.spawn: a spawned child cannot spawn")
		assert(#parent.children < 64, "host.spawn: child limit reached")
		local opts: { [string]: any }? = nil
		local fn: (...any) -> any
		local args: { [number]: any, n: number }
		if type(first) == "table" then
			opts = first
			local rest = table.pack(...)
			fn = rest[1]
			args = table.pack(table.unpack(rest, 2, rest.n))
		else
			fn = first
			args = table.pack(...)
		end
		assert(type(fn) == "function", "host.spawn: expected function")
		local child_cwd = parent.cwd
		local child_tmp = parent.tmpdir
		local child_write_roots: { string }? = parent.write_roots
		if opts then
			reject_unknown_options("host.spawn", opts, { "cwd", "inherit_grants", "read_only", "write" })
			if opts.inherit_grants ~= nil then
				assert(type(opts.inherit_grants) == "boolean", "host.spawn: inherit_grants must be a boolean")
			end
			if opts.inherit_grants == false and not sandboxed then
				error("host.spawn: dropping grants requires the sandbox", 0)
			end
			local has_cwd = opts.cwd ~= nil
			local read_only = false
			if opts.read_only ~= nil then
				assert(type(opts.read_only) == "boolean", "host.spawn: read_only must be a boolean")
				read_only = opts.read_only
			end
			local has_write = opts.write ~= nil
			local modes = (if has_cwd then 1 else 0) + (if read_only then 1 else 0) + (if has_write then 1 else 0)
			assert(modes <= 1, "host.spawn: cwd, read_only and write are mutually exclusive")
			if has_cwd then
				assert(type(opts.cwd) == "string", "host.spawn: cwd must be a directory path")
				local norm_cwd = resolve_path(opts.cwd)
				local st = nodes[norm_cwd]
				assert(st and st.kind == "dir", "host.spawn: cwd is not a directory")
				assert(not is_beneath(norm_cwd, project) and not is_beneath(project, norm_cwd),
					"host.spawn: cwd must be outside the project")
				child_cwd = norm_cwd
				child_tmp = tmpdir .. "/spawn-" .. tostring(next_proc_id + 1)
				ensure_dir(child_tmp)
			elseif read_only then
				assert(sandboxed, "host.spawn: read_only requires the sandbox")
				child_tmp = tmpdir .. "/spawn-" .. tostring(next_proc_id + 1)
				ensure_dir(child_tmp)
				child_write_roots = { child_tmp }
			elseif has_write then
				assert(sandboxed, "host.spawn: write requires the sandbox")
				assert(type(opts.write) == "table", "host.spawn: write must be a list of paths")
				local n = #opts.write
				assert(n >= 1, "host.spawn: write must be a nonempty list of paths")
				local count = 0
				for _ in pairs(opts.write) do
					count += 1
				end
				assert(count == n, "host.spawn: write must be a dense list of paths")
				child_tmp = tmpdir .. "/spawn-" .. tostring(next_proc_id + 1)
				ensure_dir(child_tmp)
				local roots: { string } = { child_tmp }
				for i = 1, n do
					local raw = opts.write[i]
					assert(type(raw) == "string" and raw ~= "", "host.spawn: write entry must be a nonempty path string")
					local resolved: string = resolve_path(raw)
					assert(nodes[resolved] ~= nil, "host.spawn: write path missing: " .. raw)
					assert(is_beneath(resolved, project), "host.spawn: write path must stay inside the project")
					local rel: string = if resolved == project then "" else resolved:sub(#project + 2)
					for _, part in string.split(rel, "/") do
						assert(part ~= ".git", "host.spawn: write cannot grant access to .git")
					end
					table.insert(roots, resolved)
				end
				child_write_roots = roots
			elseif opts.inherit_grants == false then
				error("host.spawn: inherit_grants = false requires cwd, read_only or write", 0)
			end
		end
		next_proc_id += 1
		total_spawns += 1
		local cid = next_proc_id
		local co = coroutine.create(function()
			local ok, res = pcall(fn, table.unpack(args, 1, args.n))
			local child = procs[cid]
			local done_returned = false
			local done_text = ""
			if child.signal then
				done_returned, done_text = false, child.signal
			elseif ok then
				done_returned, done_text = true, if res == nil then "" else tostring(res)
			else
				done_returned, done_text = false, tostring(res)
			end
			child.wait = { kind = "done", returned = done_returned, text = done_text } :: WaitState
			record("exit", ("child=%d ok=%s"):format(cid, tostring(done_returned)))
			wake_parent(child)
		end)
		local child: Process = {
			id = cid,
			parent = parent.id,
			co = co,
			cwd = child_cwd,
			tmpdir = child_tmp,
			write_roots = child_write_roots,
			is_child = true,
			deadline_tick = nil,
			tries = 1,
			signal = nil,
			wait = { kind = "runnable" },
			children = {},
		}
		procs[cid] = child
		table.insert(proc_order, cid)
		table.insert(parent.children, cid)
		local active = count_active_children(parent.id)
		if active > max_concurrent_children then
			max_concurrent_children = active
		end
		record("spawn", ("child=%d cwd=%s"):format(cid, child_cwd))
		return cid
	end

	sim_host.wait = function(seconds: number?, filter: { [number]: any }?): (number?, any, any)
		local parent = current_proc
		local deadline: number? = nil
		if seconds ~= nil then
			deadline = tick + ticks_for(seconds)
		end
		if parent.deadline_tick then
			deadline = if deadline then math.min(deadline, parent.deadline_tick) else parent.deadline_tick
		end
		while true do
			check_proc_interrupts(parent)
			local pending = 0
			for idx, cid in parent.children do
				if not filter or filter[cid] ~= nil then
					local child = procs[cid]
					if child.wait.kind == "done" then
						table.remove(parent.children, idx)
						record("reap", ("child=%d ok=%s"):format(cid, tostring(child.wait.returned)))
						return cid, child.wait.returned, child.wait.text
					end
					pending += 1
				end
			end
			if pending == 0 or (deadline ~= nil and tick >= deadline) then
				return nil, pending
			end
			parent.wait = { kind = "wait_children", deadline_tick = deadline, filter = filter } :: WaitState
			coroutine.yield()
		end
	end

	sim_host.stop = function(id: number): boolean
		local parent = current_proc
		for _, cid in parent.children do
			if cid == id then
				local child = procs[cid]
				if child.wait.kind ~= "done" then
					child.signal = "terminated"
					child.wait = { kind = "runnable" } :: WaitState
					record("stop", "child=" .. tostring(id))
					return true
				end
				return false
			end
		end
		return false
	end

	local sim = {
		rng = rng,
		host = sim_host,
		env = base_env,
		trace = trace,
		logs = logs,
		vfs = {
			read = vfs_read,
			write = vfs_write,
			sync = vfs_sync,
			crash = vfs_crash,
			stat = vfs_stat,
			list = vfs_list,
			remove = vfs_remove,
			symlink = vfs_symlink,
			chmod = vfs_chmod,
			copy_tree = vfs_copy_tree,
			ensure_dir = ensure_dir,
			deny_read = function(path: string, deny: boolean)
				denied_read[normalize_path(project, path)] = if deny then true else nil
			end,
			deny_write = function(path: string, deny: boolean)
				denied_write[normalize_path(project, path)] = if deny then true else nil
			end,
		},
	}

	function sim.now(): number
		return now_secs()
	end

	function sim.tick(): number
		return tick
	end

	function sim.stats(): { max_concurrent_children: number, total_spawns: number, active_children: number }
		local active = 0
		for _, pid in proc_order do
			local p = procs[pid]
			if p.is_child and p.wait.kind ~= "done" then
				active += 1
			end
		end
		return {
			max_concurrent_children = max_concurrent_children,
			total_spawns = total_spawns,
			active_children = active,
		}
	end

	function sim.load_loop(): any
		local chunk: (() -> any)?, err = sim_host.load(config.sources.loop, "=loop", base_env)
		if not chunk then
			error(tostring(err), 0)
		end
		return chunk()
	end

	function sim.run(entry: () -> any): (boolean, any)
		next_proc_id += 1
		local root_id = next_proc_id
		local entry_ok = false
		local entry_res: any = nil
		local co = coroutine.create(function()
			local ok, res = pcall(entry)
			entry_ok, entry_res = ok, res
			procs[root_id].wait = { kind = "done", returned = ok, text = tostring(res) }
		end)
		local root: Process = {
			id = root_id,
			parent = nil,
			co = co,
			cwd = project,
			tmpdir = tmpdir,
			write_roots = nil,
			is_child = false,
			deadline_tick = nil,
			tries = 0,
			signal = nil,
			wait = { kind = "runnable" },
			children = {},
		}
		procs[root_id] = root
		table.insert(proc_order, root_id)

		while root.wait.kind ~= "done" do
			assert(tick <= max_ticks, ("DST exceeded max_ticks (%d); possible livelock"):format(max_ticks))
			local ran_any = false
			for _, pid in proc_order do
				local proc = procs[pid]
				local w = proc.wait
				if (w.kind == "sleep" or w.kind == "io") and tick >= w.wake_tick then
					proc.wait = { kind = "runnable" } :: WaitState
				elseif w.kind == "wait_children" and w.deadline_tick ~= nil and tick >= w.deadline_tick then
					proc.wait = { kind = "runnable" } :: WaitState
				end
				if proc.wait.kind == "runnable" then
					ran_any = true
					current_proc = proc
					sim_host.cwd = proc.cwd
					local ok, err = coroutine.resume(proc.co)
					if not ok then
						proc.wait = { kind = "done", returned = false, text = tostring(err) } :: WaitState
						if proc.id == root_id then
							entry_ok, entry_res = false, err
						else
							wake_parent(proc)
						end
					end
				end
			end
			local on_tick = config.on_tick
			if on_tick then
				on_tick(sim)
			end
			if root.wait.kind == "done" then
				break
			end
			if not ran_any then
				local next_wake: number? = nil
				for _, pid in proc_order do
					local w = procs[pid].wait
					local target: number? = nil
					if w.kind == "sleep" or w.kind == "io" then
						target = w.wake_tick
					elseif w.kind == "wait_children" then
						target = w.deadline_tick
					end
					if target ~= nil and (next_wake == nil or target < next_wake) then
						next_wake = target
					end
				end
				assert(next_wake ~= nil, "DST deadlock: root waiting with no scheduled wake events")
				tick = math.max(tick + 1, next_wake)
			end
		end
		return entry_ok, entry_res
	end

	function sim.hash(): string
		local h = 0x811c9dc5
		for _, ev in trace do
			h = fnv1a_step(h, ("%d:%d:%s:%s\n"):format(ev.tick, ev.proc, ev.kind, ev.detail))
		end
		local paths: { string } = {}
		for k in nodes do
			table.insert(paths, k)
		end
		table.sort(paths)
		for _, k in paths do
			local node = nodes[k]
			if node.kind == "file" then
				h = fnv1a_step(h, ("F:%s:%s:%s\n"):format(k, node.visible, node.durable or ""))
			elseif node.kind == "dir" then
				h = fnv1a_step(h, ("D:%s\n"):format(k))
			end
		end
		return ("%08x"):format(h)
	end

	function sim.dump(limit: number?): string
		local n = #trace
		local from = math.max(1, n - (limit or 40) + 1)
		local lines: { string } = {}
		for i = from, n do
			local ev = trace[i]
			table.insert(lines, ("t=%06d p=%d %-6s %s"):format(ev.tick, ev.proc, ev.kind, ev.detail))
		end
		return table.concat(lines, "\n")
	end

	return sim
end

return M
