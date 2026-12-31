-- table/record ops without dumping raw data: load(path, parser?) (read-only, cached by file revision; auto-parses json/jsonl/csv/tsv), summary(rows, n?), filter(rows, fn_or_match), map(rows, fn_or_keys), reduce(rows, fn, init), group_by(rows, key), count_by(rows, key?), sort_by(rows, key?, desc?), unique(rows, key?), stats(rows, key?)
--!strict

local M = {}

local val_type, to_string = type, tostring
local tbl_create, tbl_sort = table.create, table.sort
local json_null = json.null

local check = ext("_check")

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

local function require_key(fname: string, rows: { any }, key: any)
	if key == nil or type(key) == "function" or #rows == 0 then
		return
	end
	for _, row in rows do
		if type(row) == "table" and row[key] ~= nil then
			return
		end
	end
	local first = rows[1]
	if type(first) ~= "table" then
		error(("data.%s: rows must be tables to have the key %q; row 1 is a %s"):format(fname, tostring(key), type(first)), 0)
	end
	local names: { string } = {}
	for name in first do
		table.insert(names, tostring(name))
	end
	table.sort(names)
	error(("data.%s: no row has the key %q; row 1 has %s"):format(fname, tostring(key),
		if #names > 0 then table.concat(names, ", ", 1, math.min(#names, 20)) else "none"), 0)
end

local function is_missing(value: any): boolean
	return value == nil or value == json_null or value ~= value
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

type ColumnStat = { non_empty: number, types: { [string]: boolean } }

local function summary_collect_columns(
	rows: { any }
): ({ [string]: ColumnStat }, { string }, { [number]: ColumnStat }, number)
	local col_map: { [string]: ColumnStat } = {}
	local col_names: { string } = {}
	local pos_map: { [number]: ColumnStat } = {}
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
	return col_map, col_names, pos_map, max_pos
end

function M.summary(rows: { any }, n: number?): any
	check("data.summary", rows, 1, "rows", "table")
	check("data.summary", n, 2, "n", "number", true)
	if n ~= nil and (n < 0 or n % 1 ~= 0) then
		error(("data.summary: argument 2 (n) must be a non-negative integer, not %s"):format(tostring(n)), 0)
	end
	local sample_count = math.min(if n == nil then 3 else n, #rows)
	local sample: { any } = {}
	for i = 1, sample_count do
		sample[i] = rows[i]
	end

	local col_map, col_names, pos_map, max_pos = summary_collect_columns(rows)
	local columns: { { name: string | number, non_empty: number, types: { string } } } = {}
	local function append_column(name: string | number, info: ColumnStat)
		local kinds: { string } = {}
		for t in info.types do
			table.insert(kinds, t)
		end
		table.sort(kinds)
		table.insert(columns, { name = name, non_empty = info.non_empty, types = kinds })
	end
	for _, name in col_names do
		append_column(name, col_map[name])
	end
	for j = 1, max_pos do
		append_column(j, pos_map[j] or { non_empty = 0, types = {} })
	end

	return setmetatable({
		count = #rows,
		columns = columns,
		sample = sample,
	}, summary_mt)
end

function M.filter(rows: { any }, pred: any): { any }
	check("data.filter", rows, 1, "rows", "table")
	local ptype = type(pred)
	if ptype ~= "function" and ptype ~= "table" then
		error(("data.filter: argument 2 (pred) must be a function or table, not %s"):format(ptype), 0)
	end
	if ptype == "table" then
		for key in pred do
			require_key("filter", rows, key)
		end
	end
	local out: { any } = {}
	local out_count = 0
	if ptype == "function" then
		for i = 1, #rows do
			local row = rows[i]
			if pred(row, i) then
				out_count += 1
				out[out_count] = row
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
					out_count += 1
					out[out_count] = row
				end
			end
		end
	end
	return out
end

function M.map(rows: { any }, fn: any): { any }
	check("data.map", rows, 1, "rows", "table")
	local ftype = type(fn)
	if ftype ~= "function" and ftype ~= "string" and ftype ~= "number" and ftype ~= "table" then
		error(("data.map: argument 2 (fn) must be a function, string, number or table, not %s"):format(ftype), 0)
	end
	if ftype == "table" then
		for _, key in fn do
			require_key("map", rows, key)
		end
	elseif ftype ~= "function" then
		require_key("map", rows, fn)
	end
	local row_count = #rows
	local out: { any } = table.create(row_count)
	if ftype == "function" then
		for i = 1, row_count do
			local v = fn(rows[i], i)
			out[i] = if v == nil then json.null else v
		end
	elseif ftype == "string" or ftype == "number" then
		for i = 1, row_count do
			local row = rows[i]
			local v = if type(row) == "table" then row[fn] else nil
			out[i] = if v == nil then json.null else v
		end
	else
		for i = 1, row_count do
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
	check("data.reduce", rows, 1, "rows", "table")
	check("data.reduce", fn, 2, "fn", "function")
	local acc = init
	for i = 1, #rows do
		acc = fn(acc, rows[i], i)
	end
	return acc
end

local map_mt = table.freeze({ __map = true })

function M.group_by(rows: { any }, key: any): { [any]: { any } }
	check("data.group_by", rows, 1, "rows", "table")
	local extract = make_extractor("group_by", key, false)
	require_key("group_by", rows, key)
	local groups: { [any]: { any } } = {}
	local row_count = #rows
	local key_type = val_type(key)
	if key_type == "string" or key_type == "number" or key_type == "boolean" then
		for i = 1, row_count do
			local row = rows[i]
			local k = if val_type(row) == "table" then row[key] else nil
			if k ~= nil and k ~= json_null and k == k then
				local bucket = groups[k]
				if not bucket then
					bucket = { row }
					groups[k] = bucket
				else
					bucket[#bucket + 1] = row
				end
			end
		end
	else
		for i = 1, row_count do
			local row = rows[i]
			local k = extract(row, i)
			if k ~= nil and k ~= json_null and k == k then
				local bucket = groups[k]
				if not bucket then
					bucket = { row }
					groups[k] = bucket
				else
					bucket[#bucket + 1] = row
				end
			end
		end
	end
	return setmetatable(groups, map_mt)
end

function M.count_by(rows: { any }, key: any?): { [any]: number }
	check("data.count_by", rows, 1, "rows", "table")
	local extract = make_extractor("count_by", key, true)
	require_key("count_by", rows, key)
	local counts: { [any]: number } = {}
	for i = 1, #rows do
		local k = extract(rows[i], i)
		if k ~= nil and k ~= json_null and k == k then
			counts[k] = (counts[k] or 0) + 1
		end
	end
	return setmetatable(counts, map_mt)
end

local function less_than(a: any, b: any): boolean
	local ta, tb = val_type(a), val_type(b)
	if ta == tb then
		if ta == "number" or ta == "string" then
			return a < b
		end
		if ta == "boolean" then
			return not a and b
		end
		return to_string(a) < to_string(b)
	end
	return ta < tb
end

type SortEntry = { row: any, key: any, index: number }

local function decorate_sort_rows(rows: { any }, key: any?): { SortEntry }
	local extract = make_extractor("sort_by", key, true)
	require_key("sort_by", rows, key)
	local row_count = #rows
	local decorated: { SortEntry } = tbl_create(row_count) :: { SortEntry }
	local key_type = val_type(key)
	if key_type == "string" or key_type == "number" or key_type == "boolean" then
		for i = 1, row_count do
			local row = rows[i]
			local k = if val_type(row) == "table" then row[key] else nil
			if k == json_null or k ~= k then
				k = nil
			end
			decorated[i] = { row = row, key = k, index = i }
		end
	elseif key == nil then
		for i = 1, row_count do
			local row = rows[i]
			local k = if row == json_null or row ~= row then nil else row
			decorated[i] = { row = row, key = k, index = i }
		end
	else
		for i = 1, row_count do
			local row = rows[i]
			local k = extract(row, i)
			if k == json_null or k ~= k then
				k = nil
			end
			decorated[i] = { row = row, key = k, index = i }
		end
	end
	return decorated
end

function M.sort_by(rows: { any }, key: any?, desc: boolean?): { any }
	check("data.sort_by", rows, 1, "rows", "table")
	check("data.sort_by", desc, 3, "desc", "boolean", true)
	local reverse = desc == true
	local row_count = #rows
	local decorated = decorate_sort_rows(rows, key)
	if reverse then
		tbl_sort(decorated, function(a: SortEntry, b: SortEntry)
			local ak, bk = a.key, b.key
			if ak == bk then
				return a.index < b.index
			end
			if ak == nil then
				return false
			end
			if bk == nil then
				return true
			end
			local ta, tb = val_type(ak), val_type(bk)
			if ta == tb and (ta == "number" or ta == "string") then
				return bk < ak
			end
			return less_than(bk, ak)
		end)
	else
		tbl_sort(decorated, function(a: SortEntry, b: SortEntry)
			local ak, bk = a.key, b.key
			if ak == bk then
				return a.index < b.index
			end
			if ak == nil then
				return false
			end
			if bk == nil then
				return true
			end
			local ta, tb = val_type(ak), val_type(bk)
			if ta == tb and (ta == "number" or ta == "string") then
				return ak < bk
			end
			return less_than(ak, bk)
		end)
	end
	local out: { any } = tbl_create(row_count)
	for i = 1, row_count do
		out[i] = decorated[i].row
	end
	return out
end

function M.unique(rows: { any }, key: any?): { any }
	check("data.unique", rows, 1, "rows", "table")
	local extract = make_extractor("unique", key, true)
	require_key("unique", rows, key)
	local seen: { [any]: boolean } = {}
	local seen_nil = false
	local out: { any } = {}
	local out_count = 0
	for i = 1, #rows do
		local row = rows[i]
		local k = extract(row, i)
		if is_missing(k) then
			if not seen_nil then
				seen_nil = true
				out_count += 1
				out[out_count] = row
			end
		elseif not seen[k] then
			seen[k] = true
			out_count += 1
			out[out_count] = row
		end
	end
	return out
end

function M.stats(rows: { any }, key: any?): { count: number, sum: number, min: number?, max: number?, mean: number? }
	check("data.stats", rows, 1, "rows", "table")
	local extract = make_extractor("stats", key, true)
	require_key("stats", rows, key)
	local count, sum = 0, 0
	local min_v: number?, max_v: number? = nil, nil
	for i = 1, #rows do
		local v = extract(rows[i], i)
		if not is_missing(v) and v ~= "" then
			local n = if type(v) == "number" then v
				elseif type(v) == "string" and not string.find(v, "[xX]") then tonumber(v)
				else nil
			if n == nil or n ~= n or n == math.huge or n == -math.huge then
				error(("data.stats: row %d holds %s, not a finite number; filter it out or give a key function")
					:format(i, if type(v) == "string" then ("%q"):format(v) else format_value(v)), 0)
			end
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

local load_file = ext("_files").loader("data")

local function parse_jsonl(text: string): { any }
	local out: { any } = {}
	local line_no = 0
	for line in (text .. "\n"):gmatch("([^\n]*)\n") do
		line_no += 1
		local trimmed = line:gsub("\r$", ""):match("^%s*(.-)%s*$") :: string
		if trimmed ~= "" then
			local value, err: string? = json.decode(trimmed)
			if value == nil and err then
				error(("data.load: invalid JSON on line %d: %s"):format(line_no, err), 0)
			end
			table.insert(out, value)
		end
	end
	return out
end

function M.load(path: string, parser: ((string) -> any)?): any
	check("data.load", path, 1, "path", "string")
	check("data.load", parser, 2, "parser", "function", true)
	return (load_file(path, path, parser, function(text: string)
		if parser then
			return (parser(text))
		end
		local ext_name = path:lower():match("%.([^./\\]+)$")
		if ext_name == "json" then
			local value, err = json.decode(text)
			if value == nil and err then
				error("data.load: " .. err, 0)
			end
			return value
		elseif ext_name == "jsonl" or ext_name == "ndjson" then
			return parse_jsonl(text)
		elseif ext_name == "csv" or ext_name == "tsv" then
			return (ext("csv").parse(text, if ext_name == "tsv" then { delimiter = "\t" } else nil))
		end
		error(("data.load: unknown extension for %q; pass a parser function"):format(path), 0)
	end))
end

return M
