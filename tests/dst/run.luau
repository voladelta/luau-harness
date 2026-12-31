--!strict

local function load_mod(path: string): any
	local src, err = host.read(path)
	if not src then
		error("cannot read " .. path .. ": " .. tostring(err), 0)
	end
	local chunk: (() -> any)?, load_err = host.load(src, "=" .. path)
	if not chunk then
		error("cannot load " .. path .. ": " .. tostring(load_err), 0)
	end
	return chunk()
end

local function load_sources(source_dir: string?): {
	loop: string,
	extensions: { [string]: string },
	skills: { [string]: string },
	initializers: { [string]: string },
}
	if not source_dir then
		local exts: { [string]: string } = {}
		for k, v in host.extensions do
			exts[k] = v
		end
		local skills: { [string]: string } = {}
		for k, v in host.skills do
			skills[k] = v
		end
		local inits: { [string]: string } = {}
		for k, v in host.initializers do
			inits[k] = v
		end
		return {
			loop = host.default_loop,
			extensions = exts,
			skills = skills,
			initializers = inits,
		}
	end
	local loop_src = assert(host.read(source_dir .. "/loop.luau"))
	local exts: { [string]: string } = {}
	for _, entry in assert(host.list(source_dir .. "/ext")) do
		local name = entry:match("^(.+)%.luau$")
		if name then
			exts[name] = assert(host.read(source_dir .. "/ext/" .. entry))
		end
	end
	local skills: { [string]: string } = {}
	for k, v in host.skills do
		skills[k] = v
	end
	local inits: { [string]: string } = {}
	for k, v in host.initializers do
		inits[k] = v
	end
	local skill_entries = host.list(source_dir .. "/skills")
	if skill_entries then
		for _, entry in skill_entries do
			local name = entry:match("^(.+)/$")
			if name then
				local skill_md = host.read(source_dir .. "/skills/" .. name .. "/SKILL.md")
				if skill_md then
					skills[name] = skill_md
				end
				local init_src = host.read(source_dir .. "/skills/" .. name .. "/init.luau")
				if init_src then
					inits[name] = init_src
				end
			end
		end
	end
	return {
		loop = loop_src,
		extensions = exts,
		skills = skills,
		initializers = inits,
	}
end

local function parse_args(args: { string }): { seeds: number, single_seed: number?, suite: string?, source_dir: string? }
	local out: { seeds: number, single_seed: number?, suite: string?, source_dir: string? } = {
		seeds = 25,
		single_seed = nil,
		suite = nil,
		source_dir = nil,
	}
	local i = 1
	while i <= #args do
		local a = args[i]
		if a == "--seeds" and args[i + 1] then
			out.seeds = assert(tonumber(args[i + 1]), "invalid --seeds")
			i += 2
		elseif a == "--seed" and args[i + 1] then
			out.single_seed = assert(tonumber(args[i + 1]), "invalid --seed")
			i += 2
		elseif a == "--suite" and args[i + 1] then
			out.suite = args[i + 1]
			i += 2
		elseif a == "--source-dir" and args[i + 1] then
			out.source_dir = args[i + 1]
			i += 2
		else
			error("unknown argument: " .. tostring(a), 0)
		end
	end
	return out
end

local opts = parse_args(host.args)
local sources = load_sources(opts.source_dir)
local det = load_mod("tests/dst/determinism_check.luau")
local engine = load_mod("tests/dst/engine.luau")
local turn_context = load_mod("tests/dst/turn_context_dst.luau")
local agents = load_mod("tests/dst/agents_dst.luau")
local board = load_mod("tests/dst/board_dst.luau")
local climb = load_mod("tests/dst/climb_dst.luau")
local providers = load_mod("tests/dst/providers_dst.luau")
local workspace = load_mod("tests/dst/workspace_dst.luau")
local swarm = load_mod("tests/dst/swarm_dst.luau")
local fail_loud = load_mod("tests/dst/fail_loud_dst.luau")

local seeds: { number } = {}
if opts.single_seed then
	table.insert(seeds, opts.single_seed)
else
	for s = 1, opts.seeds do
		table.insert(seeds, s * 1009 + 42)
	end
end

local started = os.clock()
det.run(sources)
print("dst: determinism_check ok")

if not opts.suite or opts.suite == "turn_context" then
	local r = turn_context.run(engine, sources, seeds)
	print(("dst: turn_context ok (%d seeds, %d faults, %.1fs virtual)"):format(
		r.passed, r.total_faults, r.total_virtual_secs))
end

if not opts.suite or opts.suite == "agents" then
	local r = agents.run(engine, sources, seeds)
	print(("dst: agents ok (%d seeds, %d spawns, %d faults, %.1fs virtual)"):format(
		r.passed, r.total_spawns, r.total_faults, r.total_virtual_secs))
end

if not opts.suite or opts.suite == "climb" then
	local r = climb.run(engine, sources, seeds)
	print(("dst: climb ok (%d seeds, %d legs, %d evals, %d faults, %.1fs virtual)"):format(
		r.passed, r.total_legs, r.total_evals, r.total_faults, r.total_virtual_secs))
end

if not opts.suite or opts.suite == "board" then
	local r = board.run(engine, sources, seeds)
	print(("dst: board ok (%d seeds, %d posts, %d faults, %.1fs virtual)"):format(
		r.passed, r.total_posts, r.total_faults, r.total_virtual_secs))
end

if not opts.suite or opts.suite == "providers" then
	local r = providers.run(engine, sources, seeds)
	print(("dst: providers ok (%d seeds, %d requests, %d faults, %.1fs virtual)"):format(
		r.passed, r.total_requests, r.total_faults, r.total_virtual_secs))
end

if not opts.suite or opts.suite == "workspace" then
	local r = workspace.run(engine, sources, seeds)
	print(("dst: workspace ok (%d seeds, %d ops, %d faults, %.1fs virtual)"):format(
		r.passed, r.total_ops, r.total_faults, r.total_virtual_secs))
end

if not opts.suite or opts.suite == "swarm" then
	local r = swarm.run(engine, sources, seeds)
	print(("dst: swarm ok (%d seeds, %d turns)"):format(r.passed, r.total_turns))
end

if not opts.suite or opts.suite == "fail_loud" then
	local checks = fail_loud.run(engine, sources, seeds[1])
	print(("dst: fail_loud ok (%d checks)"):format(checks))
end

print(("dst: all passed in %.2fs real"):format(os.clock() - started))
