-- Staged worker inputs and bounded text results
--!strict

local workspace = {}
local executeBits = tonumber("111", 8) :: number

function workspace.validate(list: { string }, expected: { string }?)
	assert(type(list) == "table", "expected a list of relative paths")
	local n = 0
	for i, path in list do
		assert(type(i) == "number" and i % 1 == 0 and i >= 1 and i <= #list, "expected a list of relative paths")
		assert(type(path) == "string" and path ~= "" and not path:find("%z")
			and path:sub(1, 1) ~= "/" and not path:find("//", 1, true) and not path:find("/$"),
			"invalid workspace path" .. (if type(path) == "string" then ": " .. path else ""))
		for _, part in path:split("/") do
			assert(part ~= "" and part ~= "." and part ~= "..", "invalid workspace path: " .. path)
		end
		assert(not expected or expected[i] == path, "agent paths already set")
		n += 1
	end
	assert(n == #list, "expected a dense list of relative paths")
	assert(not expected or #expected == n, "agent paths already set")
end

local function run(command: { string })
	local result = host.sh(command)
	if result.code ~= 0 then
		error(command[1] .. " failed: " .. result.out, 0)
	end
end

function workspace.remove(dir: string): (boolean, string?)
	host.sh({ "chmod", "-R", "u+rwX", "--", dir })
	local result = host.sh({ "rm", "-rf", "--", dir })
	if result.code == 0 then
		return true, nil
	end
	return false, result.out
end

local function stage(dir: string, paths: { string })
	local remaining = 64 * 1024 * 1024
	local seen: { [string]: boolean } = {}
	local function copy(path: string)
		if seen[path] then
			return
		end
		seen[path] = true
		local stat = assert(host.stat(path))
		local to = dir .. "/" .. path
		if stat.type == "dir" then
			local entries = assert(host.list(path))
			if #entries == 0 then
				run({ "mkdir", "-p", "--", to })
			end
			for _, entry in entries do
				copy(path .. "/" .. entry:gsub("/$", ""))
			end
		else
			assert(stat.type == "file", "expected a regular file: " .. path)
			local data = assert(host.read(path, { beneath = true, max_bytes = remaining }))
			remaining -= #data
			assert(host.write(to, data))
			if bit32.btest(tonumber(stat.mode, 8) :: number, executeBits) then
				run({ "chmod", "u+x", "--", to })
			end
		end
	end
	for _, path in paths do
		local current = ""
		for _, part in path:split("/") do
			current ..= (if current == "" then "" else "/") .. part
			assert(assert(host.stat(current)).type ~= "link", "workspace link: " .. current)
		end
		copy(path)
	end
end

function workspace.spawn(dir: string, paths: { string }, fn: (...any) -> string, ...: any): number
	assert(host.sandboxed, "workspace requires the sandbox")
	run({ "mkdir", "-m", "700", "--", dir })
	local ok, result = pcall(function(...: any): number
		stage(dir, paths)
		return host.spawn({ cwd = dir, inherit_grants = false }, fn, ...)
	end, ...)
	if not ok then
		local removed, why = workspace.remove(dir)
		local message = tostring(result)
		if not removed then
			message ..= "\ncleanup: " .. tostring(why)
		end
		error(message, 0)
	end
	return result
end

function workspace.collect(paths: { string }): { [string]: string }
	local out: { [string]: string } = {}
	local seen: { [string]: boolean } = {}
	local remaining = 8 * 1024 * 1024
	for _, path in paths do
		if seen[path] then
			continue
		end
		seen[path] = true
		local text = assert(host.read(path, { beneath = true, max_bytes = remaining }))
		assert(utf8.len(text), "invalid UTF-8 artifact: " .. path)
		remaining -= #text
		out[path] = text
	end
	return out
end

return workspace
