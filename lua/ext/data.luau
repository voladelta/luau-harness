-- table/record ops without dumping raw data: load(path, parser?) (read-only, cached by file revision; auto-parses json/jsonl/csv/tsv), summary(rows, n?), filter(rows, fn_or_match), map(rows, fn_or_keys), reduce(rows, fn, init), group_by(rows, key), count_by(rows, key?), sort_by(rows, key?, desc?), unique(rows, key?), stats(rows, key?)
--!strict

local M = {}

local function check(fname: string, value: unknown, position: number, name: string, kind: string, optional: boolean?)
	if type(value) == kind or value == nil and optional then
		return
	end
	error(("data.%s: argument %d (%s) must be a %s, not %s"):format(fname, position, name, kind, type(value)), 0)
end

local function make_extractor(fname: string, key: any, optional: boolean?): (any, number) -> any
	if key == nil then
		if optional then
			return function(row: any, _i: number): any
				return row
			end
		end
		error(("data.%s: argument 2 (key) must be a string or function, not nil"):format(fname), 0)
	end
	if type(key) == "function" then
		return key
	end
	if type(key) == "string" or type(key) == "number" or type(key) == "boolean" then
		return function(row: any, _i: number): any
			return if type(row) == "table" then row[key] else nil
		end
	end
	error(("data.%s: argument 2 (key) must be a string or function, not %s"):format(fname, type(key)), 0)
end

local function is_missing(value: any): boolean
	return value == nil or value == json.null or value ~= value
end

local function is_record(value: any): boolean
	if type(value) ~= "table" then
		return false
	end
	for k in value do
		if type(k) ~= "number" or k < 1 or k % 1 ~= 0 then
			return true
		end
	end
	return false
end

local function clip_line(text: string, limit: number): string
	if #text <= limit then
		return text
	end
	return text:sub(1, limit) .. "..."
end

local function format_value(value: any): string
	if type(value) == "table" then
		local ok, encoded = pcall(json.encode, value)
		if ok then
			return clip_line(encoded, 300)
		end
	end
	return clip_line(tostring(value), 300)
end

local summary_mt = {
	__tostring = function(self: any): string
		local count: number = self.count
		local columns: { { name: string | number, non_empty: number, types: { string } } } = self.columns
		local sample: { any } = self.sample
		if count == 0 then
			return "0 rows"
		end
		local lines: { string } = {}
		if #columns > 0 then
			table.insert(lines, ("%d %s, %d %s:"):format(
				count, count == 1 and "row" or "rows",
				#columns, #columns == 1 and "column" or "columns"))
			for _, col in columns do
				local kinds = if #col.types > 0 then table.concat(col.types, "|") else "empty"
				local label = if type(col.name) == "number" then ("[%d]"):format(col.name) else col.name
				table.insert(lines, ("  %s: %s (%d/%d)"):format(label, kinds, col.non_empty, count))
			end
		else
			table.insert(lines, ("%d %s"):format(count, count == 1 and "item" or "items"))
		end
		if #sample > 0 then
			table.insert(lines, ("sample (%d):"):format(#sample))
			for i, item in sample do
				table.insert(lines, ("  %d: %s"):format(i, format_value(item)))
			end
		end
		return table.concat(lines, "\n")
	end,
}

function M.summary(rows: { any }, n: number?): any
	check("summary", rows, 1, "rows", "table")
	check("summary", n, 2, "n", "number", true)
	if n ~= nil and (n < 0 or n % 1 ~= 0) then
		error(("data.summary: argument 2 (n) must be a non-negative integer, not %s"):format(tostring(n)), 0)
	end
	local sample_count = math.min(if n == nil then 3 else n, #rows)
	local sample: { any } = {}
	for i = 1, sample_count do
		sample[i] = rows[i]
	end

	local col_map: { [string]: { non_empty: number, types: { [string]: boolean } } } = {}
	local col_names: { string } = {}
	local pos_map: { [number]: { non_empty: number, types: { [string]: boolean } } } = {}
	local max_pos = 0
	for i = 1, #rows do
		local row = rows[i]
		if is_record(row) then
			for k, v in row do
				if type(k) == "string" then
					local info = col_map[k]
					if not info then
						info = { non_empty = 0, types = {} }
						col_map[k] = info
						table.insert(col_names, k)
					end
					if not is_missing(v) and v ~= "" then
						info.non_empty += 1
						info.types[type(v)] = true
					end
				end
			end
		elseif type(row) == "table" then
			local len = #row
			if len > max_pos then
				max_pos = len
			end
			for j = 1, len do
				local info = pos_map[j]
				if not info then
					info = { non_empty = 0, types = {} }
					pos_map[j] = info
				end
				local v = row[j]
				if not is_missing(v) and v ~= "" then
					info.non_empty += 1
					info.types[type(v)] = true
				end
			end
		end
	end
	table.sort(col_names)

	local columns: { { name: string | number, non_empty: number, types: { string } } } = {}
	for _, name in col_names do
		local info = col_map[name]
		local kinds: { string } = {}
		for t in info.types do
			table.insert(kinds, t)
		end
		table.sort(kinds)
		table.insert(columns, { name = name, non_empty = info.non_empty, types = kinds })
	end
	for j = 1, max_pos do
		local info = pos_map[j] or { non_empty = 0, types = {} }
		local kinds: { string } = {}
		for t in info.types do
			table.insert(kinds, t)
		end
		table.sort(kinds)
		table.insert(columns, { name = j, non_empty = info.non_empty, types = kinds })
	end

	return setmetatable({
		count = #rows,
		columns = columns,
		sample = sample,
	}, summary_mt)
end

function M.filter(rows: { any }, pred: any): { any }
	check("filter", rows, 1, "rows", "table")
	local ptype = type(pred)
	if ptype ~= "function" and ptype ~= "table" then
		error(("data.filter: argument 2 (pred) must be a function or table, not %s"):format(ptype), 0)
	end
	local out: { any } = {}
	if ptype == "function" then
		for i = 1, #rows do
			local row = rows[i]
			if pred(row, i) then
				table.insert(out, row)
			end
		end
	else
		for i = 1, #rows do
			local row = rows[i]
			if type(row) == "table" then
				local ok = true
				for k, v in pred do
					if row[k] ~= v then
						ok = false
						break
					end
				end
				if ok then
					table.insert(out, row)
				end
			end
		end
	end
	return out
end

function M.map(rows: { any }, fn: any): { any }
	check("map", rows, 1, "rows", "table")
	local ftype = type(fn)
	if ftype ~= "function" and ftype ~= "string" and ftype ~= "number" and ftype ~= "table" then
		error(("data.map: argument 2 (fn) must be a function, string, number or table, not %s"):format(ftype), 0)
	end
	local out: { any } = {}
	if ftype == "function" then
		for i = 1, #rows do
			local v = fn(rows[i], i)
			out[i] = if v == nil then json.null else v
		end
	elseif ftype == "string" or ftype == "number" then
		for i = 1, #rows do
			local row = rows[i]
			local v = if type(row) == "table" then row[fn] else nil
			out[i] = if v == nil then json.null else v
		end
	else
		for i = 1, #rows do
			local row = rows[i]
			local projected: { [any]: any } = {}
			if type(row) == "table" then
				for _, k in fn do
					projected[k] = row[k]
				end
			end
			out[i] = projected
		end
	end
	return out
end

function M.reduce(rows: { any }, fn: (any, any, number) -> any, init: any): any
	check("reduce", rows, 1, "rows", "table")
	check("reduce", fn, 2, "fn", "function")
	local acc = init
	for i = 1, #rows do
		acc = fn(acc, rows[i], i)
	end
	return acc
end

local map_mt = table.freeze({ __map = true })

function M.group_by(rows: { any }, key: any): { [any]: { any } }
	check("group_by", rows, 1, "rows", "table")
	local extract = make_extractor("group_by", key, false)
	local groups: { [any]: { any } } = {}
	for i = 1, #rows do
		local row = rows[i]
		local k = extract(row, i)
		if not is_missing(k) then
			local bucket = groups[k]
			if not bucket then
				bucket = {}
				groups[k] = bucket
			end
			table.insert(bucket, row)
		end
	end
	return setmetatable(groups, map_mt)
end

function M.count_by(rows: { any }, key: any?): { [any]: number }
	check("count_by", rows, 1, "rows", "table")
	local extract = make_extractor("count_by", key, true)
	local counts: { [any]: number } = {}
	for i = 1, #rows do
		local k = extract(rows[i], i)
		if not is_missing(k) then
			counts[k] = (counts[k] or 0) + 1
		end
	end
	return setmetatable(counts, map_mt)
end

local function less_than(a: any, b: any): boolean
	local ta, tb = type(a), type(b)
	if ta == tb then
		if ta == "number" or ta == "string" then
			return a < b
		end
		if ta == "boolean" then
			return not a and b
		end
		return tostring(a) < tostring(b)
	end
	return ta < tb
end

function M.sort_by(rows: { any }, key: any?, desc: boolean?): { any }
	check("sort_by", rows, 1, "rows", "table")
	check("sort_by", desc, 3, "desc", "boolean", true)
	local extract = make_extractor("sort_by", key, true)
	local reverse = desc == true
	local decorated: { { row: any, key: any, index: number } } = {}
	for i = 1, #rows do
		local row = rows[i]
		local k = extract(row, i)
		decorated[i] = { row = row, key = if is_missing(k) then nil else k, index = i }
	end
	table.sort(decorated, function(a, b)
		if a.key == b.key then
			return a.index < b.index
		end
		if a.key == nil then
			return false
		end
		if b.key == nil then
			return true
		end
		if reverse then
			return less_than(b.key, a.key)
		end
		return less_than(a.key, b.key)
	end)
	local out: { any } = {}
	for i = 1, #decorated do
		out[i] = decorated[i].row
	end
	return out
end

function M.unique(rows: { any }, key: any?): { any }
	check("unique", rows, 1, "rows", "table")
	local extract = make_extractor("unique", key, true)
	local seen: { [any]: boolean } = {}
	local seen_nil = false
	local out: { any } = {}
	for i = 1, #rows do
		local row = rows[i]
		local k = extract(row, i)
		if is_missing(k) then
			if not seen_nil then
				seen_nil = true
				table.insert(out, row)
			end
		elseif not seen[k] then
			seen[k] = true
			table.insert(out, row)
		end
	end
	return out
end

function M.stats(rows: { any }, key: any?): { count: number, sum: number, min: number?, max: number?, mean: number? }
	check("stats", rows, 1, "rows", "table")
	local extract = make_extractor("stats", key, true)
	local count, sum = 0, 0
	local min_v: number?, max_v: number? = nil, nil
	for i = 1, #rows do
		local v = extract(rows[i], i)
		local n: number? = nil
		if type(v) == "number" then
			n = v
		elseif type(v) == "string" and v ~= "" and not v:find("[xX]") then
			n = tonumber(v)
		end
		if n ~= nil and n == n and n ~= math.huge and n ~= -math.huge then
			count += 1
			sum += n
			if min_v == nil or n < min_v then
				min_v = n
			end
			if max_v == nil or n > max_v then
				max_v = n
			end
		end
	end
	return {
		count = count,
		sum = sum,
		min = min_v,
		max = max_v,
		mean = if count > 0 then sum / count else nil,
	}
end

local load_cache: { [string]: { revision: string, parser: any, value: any } } = {}

local function file_revision(path: string): string?
	local pending = ext("path").join(host.cwd or "/", path):split("/")
	local resolved, hops = "", 0
	while #pending > 0 do
		local part = table.remove(pending, 1) :: string
		if part == ".." then
			resolved = resolved:match("^(.*)/[^/]*$") or ""
		elseif part ~= "" and part ~= "." then
			local stat = host.stat(resolved .. "/" .. part)
			if stat and stat.type == "link" and stat.target then
				if hops >= 40 then
					return nil
				end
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
	local stat = host.stat(whole)
	if stat and stat.type == "file" and stat.revision then
		return whole .. "\0" .. stat.revision
	end
	return nil
end

local function parse_jsonl(text: string): { any }
	local out: { any } = {}
	local line_no = 0
	for line in (text .. "\n"):gmatch("([^\n]*)\n") do
		line_no += 1
		local trimmed = line:gsub("\r$", ""):match("^%s*(.-)%s*$") :: string
		if trimmed ~= "" then
			local value, err = json.decode(trimmed)
			if value == nil and err then
				error(("data.load: invalid JSON on line %d: %s"):format(line_no, err), 0)
			end
			table.insert(out, value)
		end
	end
	return out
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

function M.load(path: string, parser: ((string) -> any)?): any
	check("load", path, 1, "path", "string")
	check("load", parser, 2, "parser", "function", true)
	local before = file_revision(path)
	if before then
		local cached = load_cache[path]
		if cached and cached.revision == before and cached.parser == parser then
			return cached.value
		end
	end
	local text, err = host.read(path)
	if text == nil then
		error("data.load: " .. tostring(err), 0)
	end
	local value: any
	if parser then
		value = parser(text)
	else
		local ext_name = path:lower():match("%.([^./\\]+)$")
		if ext_name == "json" then
			local decoded, jerr = json.decode(text)
			if decoded == nil and jerr then
				error("data.load: " .. jerr, 0)
			end
			value = decoded
		elseif ext_name == "jsonl" or ext_name == "ndjson" then
			value = parse_jsonl(text)
		elseif ext_name == "csv" then
			value = ext("csv").parse(text)
		elseif ext_name == "tsv" then
			value = ext("csv").parse(text, { delimiter = "\t" })
		else
			error(("data.load: unknown extension for %q; pass a parser function"):format(path), 0)
		end
	end
	local after = file_revision(path)
	if before and after and before == after then
		freeze_tree(value, {})
		load_cache[path] = { revision = after, parser = parser, value = value }
	else
		load_cache[path] = nil
	end
	return value
end

return M
