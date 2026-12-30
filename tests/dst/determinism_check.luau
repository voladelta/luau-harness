--!strict

local M = {}

local function strip_strings(source: string): string
	local out: { string } = {}
	local i = 1
	local n = #source
	while i <= n do
		local c = source:sub(i, i)
		if c == '"' or c == "'" then
			local quote = c
			i += 1
			while i <= n do
				local ch = source:sub(i, i)
				if ch == "\\" then
					i += 2
				elseif ch == quote then
					i += 1
					break
				else
					i += 1
				end
			end
			table.insert(out, '""')
		elseif c == "[" then
			local eq = source:match("^%[(=*)%[", i)
			if eq then
				local close = "]" .. eq .. "]"
				local _, stop = source:find(close, i + #eq + 2, true)
				if stop then
					local newlines = select(2, source:sub(i, stop):gsub("\n", "\n"))
					table.insert(out, string.rep("\n", newlines))
					i = stop + 1
				else
					break
				end
			else
				table.insert(out, c)
				i += 1
			end
		elseif c == "-" and source:sub(i, i + 1) == "--" then
			local nl = source:find("\n", i, true)
			if nl then
				i = nl
			else
				break
			end
		else
			table.insert(out, c)
			i += 1
		end
	end
	return table.concat(out)
end

local forbidden_patterns: { { pattern: string, label: string } } = {
	{ pattern = "%f[%w_]math%.randomseed%f[^%w_]", label = "math.randomseed resets RNG state" },
	{ pattern = "%f[%w_]tick%s*%(", label = "tick() reads wall clock directly" },
	{ pattern = "%f[%w_]io%.%w+", label = "io.* bypasses host seam" },
	{ pattern = "%f[%w_]debug%.%w+", label = "debug.* is nondeterministic" },
}

local function is_allowed_next(line: string): boolean
	if line:find("next%b()%s*[=~]=%s*nil") then
		return true
	end
	if line:find("type%(%(next%b()%)%)") then
		return true
	end
	if line:find("key%s*=%s*next%(real,%s*key%)") then
		return true
	end
	return false
end

function M.check_source(name: string, source: string): { string }
	local violations: { string } = {}
	local cleaned = strip_strings(source)
	local line_no = 0
	for line in (cleaned .. "\n"):gmatch("([^\n]*)\n") do
		line_no += 1
		for _, rule in forbidden_patterns do
			if line:find(rule.pattern) then
				table.insert(violations, ("%s:%d: %s"):format(name, line_no, rule.label))
			end
		end
		if line:find("%f[%w_]next%s*%(") and not is_allowed_next(line) then
			table.insert(violations, ("%s:%d: bare next() depends on hash order"):format(name, line_no))
		end
	end
	return violations
end

function M.run(sources: { loop: string, extensions: { [string]: string }, initializers: { [string]: string }? })
	local all: { string } = {}
	for _, msg in M.check_source("lua/loop.luau", sources.loop) do
		table.insert(all, msg)
	end
	local names: { string } = {}
	for name in sources.extensions do
		table.insert(names, name)
	end
	table.sort(names)
	for _, name in names do
		for _, msg in M.check_source("lua/ext/" .. name .. ".luau", sources.extensions[name]) do
			table.insert(all, msg)
		end
	end
	if sources.initializers then
		local init_names: { string } = {}
		for name in sources.initializers do
			table.insert(init_names, name)
		end
		table.sort(init_names)
		for _, name in init_names do
			for _, msg in M.check_source("lua/skills/" .. name .. "/init.luau", sources.initializers[name]) do
				table.insert(all, msg)
			end
		end
	end
	if #all > 0 then
		error("determinism check failed:\n" .. table.concat(all, "\n"), 0)
	end
end

return M
