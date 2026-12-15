-- CSV/TSV as data: load(path, {headers?, delimiter?, numbers?}) -> {table}, headers (read-only, cached by file revision); parse(text, opts?) -> {table}, headers; encode(rows, {headers?, delimiter?}) -> text
--!strict

local M = {}

local function check(fname: string, value: unknown, position: number, name: string, kind: string, optional: boolean?)
	if type(value) == kind or value == nil and optional then
		return
	end
	error(("csv.%s: argument %d (%s) must be a %s, not %s"):format(fname, position, name, kind, type(value)), 0)
end

local function check_delimiter(fname: string, value: unknown): string
	if value == nil then
		return ","
	end
	if type(value) ~= "string" then
		error(("csv.%s: delimiter must be a string, not %s"):format(fname, type(value)), 0)
	end
	if #value ~= 1 or value == '"' or value == "\r" or value == "\n" then
		error(("csv.%s: delimiter must be a single byte other than quote or newline"):format(fname), 0)
	end
	return value
end

local function escape_pattern(s: string): string
	return (s:gsub("[%^%$%(%)%%%.%[%]%*%+%-%?]", "%%%0"))
end

local function coerce(value: string): string | number
	if value == "" or value:find("[xX]") then
		return value
	end
	local n = tonumber(value)
	if n ~= nil and n == n and n ~= math.huge and n ~= -math.huge then
		return n
	end
	return value
end

local function parse_rows(text: string, delimiter: string): { { string } }
	if text:sub(1, 3) == "\239\187\191" then
		text = text:sub(4)
	end
	local len = #text
	if len == 0 then
		return {}
	end
	local delim_byte = delimiter:byte(1)
	local stop_pattern = "[" .. escape_pattern(delimiter) .. "\r\n]"
	local rows: { { string } } = {}
	local pos = 1

	while pos <= len do
		local row: { string } = {}
		while true do
			local b = text:byte(pos)
			if b == 34 then
				pos += 1
				local parts: { string } = {}
				local start = pos
				while true do
					local q = text:find('"', pos, true)
					if not q then
						error("csv.parse: unclosed quote", 0)
					end
					table.insert(parts, text:sub(start, q - 1))
					if text:byte(q + 1) == 34 then
						table.insert(parts, '"')
						pos = q + 2
						start = pos
					else
						pos = q + 1
						break
					end
				end
				table.insert(row, table.concat(parts))
				if pos <= len then
					local after = text:byte(pos)
					if after ~= delim_byte and after ~= 10 and after ~= 13 then
						error("csv.parse: unexpected character after closing quote", 0)
					end
				end
			else
				local stop = text:find(stop_pattern, pos)
				if stop then
					table.insert(row, text:sub(pos, stop - 1))
					pos = stop
				else
					table.insert(row, text:sub(pos))
					pos = len + 1
				end
			end

			if pos <= len and text:byte(pos) == delim_byte then
				pos += 1
			else
				if pos <= len then
					local nl = text:byte(pos)
					if nl == 13 and text:byte(pos + 1) == 10 then
						pos += 2
					elseif nl == 10 or nl == 13 then
						pos += 1
					end
				end
				break
			end
		end
		table.insert(rows, row)
	end

	return rows
end

function M.parse(text: string, opts: { headers: boolean?, delimiter: string?, numbers: boolean? }?): ({ any }, { string }?)
	check("parse", text, 1, "text", "string")
	check("parse", opts, 2, "opts", "table", true)
	local options = opts or {}
	if options.headers ~= nil and type(options.headers) ~= "boolean" then
		error(("csv.parse: headers must be a boolean, not %s"):format(type(options.headers)), 0)
	end
	if options.numbers ~= nil and type(options.numbers) ~= "boolean" then
		error(("csv.parse: numbers must be a boolean, not %s"):format(type(options.numbers)), 0)
	end
	local delimiter = check_delimiter("parse", options.delimiter)
	local use_headers = if options.headers == nil then true else options.headers
	local use_numbers = options.numbers == true

	local raw = parse_rows(text, delimiter)
	if not use_headers then
		if not use_numbers then
			return raw, nil
		end
		local out: { { string | number } } = {}
		for _, r in raw do
			local converted: { string | number } = {}
			for i, cell in r do
				converted[i] = coerce(cell)
			end
			table.insert(out, converted)
		end
		return out, nil
	end

	if #raw == 0 then
		return {}, {}
	end

	local headers = raw[1]
	local seen_headers: { [string]: boolean } = {}
	for _, name in headers do
		if seen_headers[name] then
			error(("csv.parse: duplicate header %q (use headers = false to parse by position)"):format(name), 0)
		end
		seen_headers[name] = true
	end
	local records: { { [string]: string | number } } = {}
	for i = 2, #raw do
		local r = raw[i]
		if #r > #headers then
			error(("csv.parse: row %d has %d fields, expected at most %d (use headers = false to parse by position)"):format(i, #r, #headers), 0)
		end
		local rec: { [string]: string | number } = {}
		for j = 1, #headers do
			local cell = r[j] or ""
			rec[headers[j]] = if use_numbers then coerce(cell) else cell
		end
		table.insert(records, rec)
	end
	return records, headers
end

local function is_sequence(t: { [any]: any }): boolean
	local count = 0
	for k in t do
		if type(k) ~= "number" or k < 1 or k % 1 ~= 0 then
			return false
		end
		count += 1
	end
	return count == #t
end

local function format_cell(value: any, delimiter: string, quote_pattern: string): string
	if value == nil then
		return ""
	end
	local s = tostring(value)
	if s:find(quote_pattern) then
		return '"' .. (s:gsub('"', '""')) .. '"'
	end
	return s
end

local function encode_row(cells: { any }, count: number, delimiter: string, quote_pattern: string): string
	if count == 1 and (cells[1] == nil or tostring(cells[1]) == "") then
		return '""'
	end
	local out: { string } = {}
	for i = 1, count do
		out[i] = format_cell(cells[i], delimiter, quote_pattern)
	end
	return table.concat(out, delimiter)
end

function M.encode(rows: { any }, opts: { headers: (boolean | { string })?, delimiter: string? }?): string
	check("encode", rows, 1, "rows", "table")
	check("encode", opts, 2, "opts", "table", true)
	local options = opts or {}
	local delimiter = check_delimiter("encode", options.delimiter)
	local headers_opt = options.headers
	if headers_opt ~= nil and type(headers_opt) ~= "boolean" and type(headers_opt) ~= "table" then
		error(("csv.encode: headers must be a boolean or table, not %s"):format(type(headers_opt)), 0)
	end

	local quote_pattern = "[" .. escape_pattern(delimiter) .. '"\r\n]'
	if #rows == 0 then
		if type(headers_opt) == "table" and #headers_opt > 0 then
			return encode_row(headers_opt, #headers_opt, delimiter, quote_pattern) .. "\n"
		end
		return ""
	end

	local first = rows[1]
	if type(first) ~= "table" then
		error(("csv.encode: row 1 must be a table, not %s"):format(type(first)), 0)
	end

	local lines: { string } = {}
	if is_sequence(first) and #first > 0 then
		if type(headers_opt) == "table" then
			table.insert(lines, encode_row(headers_opt, #headers_opt, delimiter, quote_pattern))
		end
		for i, row in rows do
			if type(row) ~= "table" then
				error(("csv.encode: row %d must be a table, not %s"):format(i, type(row)), 0)
			end
			table.insert(lines, encode_row(row, #row, delimiter, quote_pattern))
		end
		return table.concat(lines, "\n") .. "\n"
	end

	local cols: { string }
	if type(headers_opt) == "table" then
		cols = headers_opt
	else
		local seen: { [string]: boolean } = {}
		cols = {}
		for i, row in rows do
			if type(row) ~= "table" then
				error(("csv.encode: row %d must be a table, not %s"):format(i, type(row)), 0)
			end
			for k in row do
				if type(k) == "string" and not seen[k] then
					seen[k] = true
					table.insert(cols, k)
				end
			end
		end
		table.sort(cols)
	end

	if headers_opt ~= false then
		table.insert(lines, encode_row(cols, #cols, delimiter, quote_pattern))
	end
	for i, row in rows do
		if type(row) ~= "table" then
			error(("csv.encode: row %d must be a table, not %s"):format(i, type(row)), 0)
		end
		local cells: { any } = {}
		for j = 1, #cols do
			cells[j] = row[cols[j]]
		end
		table.insert(lines, encode_row(cells, #cols, delimiter, quote_pattern))
	end
	return table.concat(lines, "\n") .. "\n"
end

local load_cache: { [string]: { revision: string, rows: { any }, headers: { string }? } } = {}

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

function M.load(path: string, opts: { headers: boolean?, delimiter: string?, numbers: boolean? }?): ({ any }, { string }?)
	check("load", path, 1, "path", "string")
	check("load", opts, 2, "opts", "table", true)
	local options = opts or {}
	if options.headers ~= nil and type(options.headers) ~= "boolean" then
		error(("csv.load: headers must be a boolean, not %s"):format(type(options.headers)), 0)
	end
	if options.numbers ~= nil and type(options.numbers) ~= "boolean" then
		error(("csv.load: numbers must be a boolean, not %s"):format(type(options.numbers)), 0)
	end
	local delimiter = check_delimiter("load", options.delimiter)
	local use_headers = if options.headers == nil then true else options.headers
	local use_numbers = options.numbers == true
	local key = ("%s\0%s\0%s\0%s"):format(path, tostring(use_headers), delimiter, tostring(use_numbers))
	local before = file_revision(path)
	if before then
		local cached = load_cache[key]
		if cached and cached.revision == before then
			return cached.rows, cached.headers
		end
	end
	local text, err = host.read(path)
	if text == nil then
		error("csv.load: " .. tostring(err), 0)
	end
	local rows, headers = M.parse(text, opts)
	local after = file_revision(path)
	if before and after and before == after then
		for _, row in rows do
			table.freeze(row)
		end
		table.freeze(rows)
		if headers then
			table.freeze(headers)
		end
		load_cache[key] = { revision = after, rows = rows, headers = headers }
	else
		load_cache[key] = nil
	end
	return rows, headers
end

return M
