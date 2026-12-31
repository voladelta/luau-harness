--!strict

local M = {}

function M.is_not_found(err: string?): boolean
	return type(err) == "string" and err:find("No such file or directory", 1, true) ~= nil
end

function M.optional<T>(value: T?, err: string?): T?
	if value == nil and not M.is_not_found(err) then
		error(tostring(err), 0)
	end
	return value
end

function M.resolve(absolute: string, limit: number?): (string, { type: string, mtime: number, revision: string, target: string? }?)
	local pending = absolute:split("/")
	local resolved, hops, index = "", 0, 1
	while index <= #pending do
		local part = pending[index]
		index += 1
		if part == ".." then
			resolved = resolved:match("^(.*)/[^/]*$") or ""
		elseif part ~= "" and part ~= "." then
			local stat = host.stat(resolved .. "/" .. part)
			if stat and stat.type == "link" and stat.target and (not limit or hops < limit) then
				if not limit and hops >= 40 then
					return absolute, nil
				end
				hops += 1
				local target = stat.target:split("/")
				if stat.target:sub(1, 1) == "/" then
					resolved = ""
				end
				pending = table.move(pending, index, #pending, #target + 1, target)
				index = 1
			else
				resolved ..= "/" .. part
			end
		end
	end
	local whole = if resolved == "" then "/" else resolved
	return whole, host.stat(whole)
end

local function revision(path: string): string?
	local whole, stat = M.resolve(ext("path").join(host.cwd or "/", path))
	if stat and stat.type == "file" and stat.revision then
		return whole .. "\0" .. stat.revision
	end
	return nil
end

local function freeze_tree(value: any, seen: { [any]: boolean })
	if type(value) ~= "table" or seen[value] then
		return
	end
	seen[value] = true
	if not table.isfrozen(value) then
		table.freeze(value)
	end
	for k, v in next, value do
		freeze_tree(k, seen)
		freeze_tree(v, seen)
	end
end

function M.loader(module: string)
	local cache: { [string]: { revision: string, parser: any, value: any, headers: any } } = {}
	return function(path: string, key: string, parser: any, parse: (string) -> (any, ...any))
		local before = revision(path)
		local cached = cache[key]
		if before and cached and cached.revision == before and cached.parser == parser then
			return cached.value, cached.headers
		end
		local text, err = host.read(path)
		if text == nil then
			error(module .. ".load: " .. tostring(err), 0)
		end
		local value, headers = parse(text)
		if before and before == revision(path) then
			freeze_tree(value, {})
			freeze_tree(headers, {})
			cache[key] = { revision = before, parser = parser, value = value, headers = headers }
		else
			cache[key] = nil
		end
		return value, headers
	end
end

return table.freeze(M)
