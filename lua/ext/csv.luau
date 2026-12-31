-- CSV/TSV as data: load(path, {headers?, delimiter?, numbers?}) -> {table}, headers (read-only, cached by file revision); parse(text, opts?) -> {table}, headers; encode(rows, {headers?, delimiter?}) -> text
--!strict

local M = {}

local str_byte, str_find, str_sub, str_gsub = string.byte, string.find, string.sub, string.gsub
local tbl_create, tbl_concat, tbl_sort, tbl_insert = table.create, table.concat, table.sort, table.insert
local val_type, to_number, to_string, math_huge = type, tonumber, tostring, math.huge

local check = ext("_check")
local check_options = ext("_options")
local json_null = json.null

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
	return (str_gsub(s, "[%^%$%(%)%%%.%[%]%*%+%-%?]", "%%%0"))
end

local function coerce(value: string): string | number
	local first = str_byte(value, 1)
	if not first or first > 57 then
		return value
	end
	local n = to_number(value)
	if n ~= nil and n == n and n ~= math_huge and n ~= -math_huge then
		if not str_find(value, "x", 1, true) and not str_find(value, "X", 1, true) then
			return n
		end
	end
	return value
end

type Options = { headers: boolean?, delimiter: string?, numbers: boolean? }

local function parse_options(fn: string, opts: Options?): (string, boolean, boolean)
	check("csv." .. fn, opts, 2, "opts", "table", true)
	check_options("csv." .. fn, opts, { headers = "any", delimiter = "any", numbers = "any" })
	local options: Options = opts or {}
	if options.headers ~= nil and val_type(options.headers) ~= "boolean" then
		error(("csv.%s: headers must be a boolean, not %s"):format(fn, val_type(options.headers)), 0)
	end
	if options.numbers ~= nil and val_type(options.numbers) ~= "boolean" then
		error(("csv.%s: numbers must be a boolean, not %s"):format(fn, val_type(options.numbers)), 0)
	end
	return check_delimiter(fn, options.delimiter), options.headers ~= false, options.numbers == true
end

local function read_quoted_cell(text: string, len: number, pos: number, delim_byte: number): (string, number)
	pos += 1
	local q = str_find(text, '"', pos, true)
	if not q then
		error("csv.parse: unclosed quote", 0)
	end
	local cell: string
	if str_byte(text, q + 1) ~= 34 then
		cell = str_sub(text, pos, q - 1)
		pos = q + 1
	else
		local parts: { string } = { str_sub(text, pos, q - 1), '"' }
		local part_count = 2
		pos = q + 2
		local start = pos
		while true do
			local next_q = str_find(text, '"', pos, true)
			if not next_q then
				error("csv.parse: unclosed quote", 0)
			end
			part_count += 1
			parts[part_count] = str_sub(text, start, next_q - 1)
			if str_byte(text, next_q + 1) == 34 then
				part_count += 1
				parts[part_count] = '"'
				pos = next_q + 2
				start = pos
			else
				pos = next_q + 1
				break
			end
		end
		cell = tbl_concat(parts)
	end
	if pos <= len then
		local after = str_byte(text, pos)
		if after ~= delim_byte and after ~= 10 and after ~= 13 then
			error("csv.parse: unexpected character after closing quote", 0)
		end
	end
	return cell, pos
end

local function parse_headerless(next_cell: () -> (string, boolean), has_more: () -> boolean, use_numbers: boolean): { { any } }
	local rows: { { any } } = {}
	local row_count = 0
	while has_more() do
		local row: { any } = {}
		local cell_count = 0
		while true do
			local cell, more = next_cell()
			cell_count += 1
			row[cell_count] = if use_numbers then coerce(cell) else cell
			if not more then
				break
			end
		end
		row_count += 1
		rows[row_count] = row
	end
	return rows
end

local function parse_with_headers(
	next_cell: () -> (string, boolean),
	has_more: () -> boolean,
	use_numbers: boolean
): ({ { [string]: string | number } }, { string })
	local headers: { string } = {}
	local header_count = 0
	while true do
		local cell, more = next_cell()
		header_count += 1
		headers[header_count] = cell
		if not more then
			break
		end
	end
	local seen_headers: { [string]: boolean } = {}
	for i = 1, header_count do
		local name = headers[i]
		if seen_headers[name] then
			error(("csv.parse: duplicate header %q (use headers = false to parse by position)"):format(name), 0)
		end
		seen_headers[name] = true
	end
	local records: { { [string]: string | number } } = {}
	local rec_count = 0
	local row_num = 1
	while has_more() do
		row_num += 1
		local rec: { [string]: string | number } = {}
		local col = 0
		while true do
			local cell, more = next_cell()
			col += 1
			if col <= header_count then
				rec[headers[col]] = if use_numbers then coerce(cell) else cell
			end
			if not more then
				break
			end
		end
		if col > header_count then
			error(("csv.parse: row %d has %d fields, expected at most %d (use headers = false to parse by position)"):format(row_num, col, header_count), 0)
		end
		for j = col + 1, header_count do
			rec[headers[j]] = ""
		end
		rec_count += 1
		records[rec_count] = rec
	end
	return records, headers
end

local function parse(text: string, delimiter: string, use_headers: boolean, use_numbers: boolean): ({ any }, { string }?)
	if str_sub(text, 1, 3) == "\239\187\191" then
		text = str_sub(text, 4)
	end
	local len = #text
	if len == 0 then
		if use_headers then
			return {}, {}
		end
		return {}, nil
	end

	local delim_byte = str_byte(delimiter, 1)
	local has_cr = str_find(text, "\r", 1, true) ~= nil
	local next_delim = str_find(text, delimiter, 1, true) or (len + 1)
	local next_lf = str_find(text, "\n", 1, true) or (len + 1)
	local next_cr = if has_cr then (str_find(text, "\r", 1, true) or (len + 1)) else (len + 1)
	local pos = 1

	local function has_more(): boolean
		return pos <= len
	end

	local function next_cell(): (string, boolean)
		local cell: string
		if str_byte(text, pos) == 34 then
			cell, pos = read_quoted_cell(text, len, pos, delim_byte)
		else
			if next_delim < pos then
				next_delim = str_find(text, delimiter, pos, true) or (len + 1)
			end
			if next_lf < pos then
				next_lf = str_find(text, "\n", pos, true) or (len + 1)
			end
			local stop = if next_delim < next_lf then next_delim else next_lf
			if has_cr then
				if next_cr < pos then
					next_cr = str_find(text, "\r", pos, true) or (len + 1)
				end
				if next_cr < stop then
					stop = next_cr
				end
			end
			cell = str_sub(text, pos, stop - 1)
			pos = stop
		end
		if pos <= len and str_byte(text, pos) == delim_byte then
			pos += 1
			return cell, true
		end
		if pos <= len then
			local nl = str_byte(text, pos)
			if nl == 13 and str_byte(text, pos + 1) == 10 then
				pos += 2
			elseif nl == 10 or nl == 13 then
				pos += 1
			end
		end
		return cell, false
	end

	if not use_headers then
		return parse_headerless(next_cell, has_more, use_numbers), nil
	end
	return parse_with_headers(next_cell, has_more, use_numbers)
end

function M.parse(text: string, opts: Options?): ({ any }, { string }?)
	check("csv.parse", text, 1, "text", "string")
	return parse(text, parse_options("parse", opts))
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

local function format_cell(value: any, quote_pattern: string, plain_scalar_safe: boolean): string
	if value == nil or value == json_null then
		return ""
	end
	local kind = val_type(value)
	if kind == "string" then
		if str_find(value, quote_pattern) then
			return '"' .. (str_gsub(value, '"', '""')) .. '"'
		end
		return value
	end
	if kind ~= "number" and kind ~= "boolean" then
		error(("csv.encode: a %s cannot be a cell; turn it into text first"):format(kind), 0)
	end
	local s = to_string(value)
	if plain_scalar_safe then
		return s
	end
	if str_find(s, quote_pattern) then
		return '"' .. (str_gsub(s, '"', '""')) .. '"'
	end
	return s
end

local function is_blank(value: any): boolean
	return value == nil or value == json_null or value == ""
end

local function encode_row(
	cells: { any },
	count: number,
	delimiter: string,
	quote_pattern: string,
	plain_scalar_safe: boolean,
	scratch: { string }
): string
	if count == 1 and is_blank(cells[1]) then
		return '""'
	end
	for i = 1, count do
		scratch[i] = format_cell(cells[i], quote_pattern, plain_scalar_safe)
	end
	return tbl_concat(scratch, delimiter, 1, count)
end

type EncodeOptions = { headers: (boolean | { string })?, delimiter: string? }

local function encode_record_columns(rows: { any }, row_count: number, headers_opt: (boolean | { string })?): { string }
	local seen: { [string]: boolean } = {}
	local cols: { string } = {}
	for i = 1, row_count do
		local row = rows[i]
		if val_type(row) ~= "table" then
			error(("csv.encode: row %d must be a table, not %s"):format(i, val_type(row)), 0)
		end
		for k in row do
			if val_type(k) ~= "string" then
				error(("csv.encode: row %d has the key %s; the keys of a record are column names"):format(i, to_string(k)), 0)
			end
			if not seen[k] then
				seen[k] = true
				tbl_insert(cols, k)
			end
		end
	end
	if val_type(headers_opt) == "table" then
		for _, name in headers_opt :: { string } do
			if not seen[name] then
				error(("csv.encode: no row has the column %q"):format(to_string(name)), 0)
			end
		end
		return headers_opt :: { string }
	end
	tbl_sort(cols)
	return cols
end

local function encode_records(
	rows: { any },
	row_count: number,
	headers_opt: (boolean | { string })?,
	delimiter: string,
	quote_pattern: string,
	plain_scalar_safe: boolean,
	scratch: { string }
): string
	local cols = encode_record_columns(rows, row_count, headers_opt)
	local lines: { string } = tbl_create(row_count + 1) :: { string }
	local line_count = 0
	local col_count = #cols
	if headers_opt ~= false then
		line_count += 1
		lines[line_count] = encode_row(cols, col_count, delimiter, quote_pattern, plain_scalar_safe, scratch)
	end
	if col_count == 1 then
		local col1 = cols[1]
		for i = 1, row_count do
			local row = rows[i]
			local v = row[col1]
			line_count += 1
			if is_blank(v) then
				lines[line_count] = '""'
			else
				lines[line_count] = format_cell(v, quote_pattern, plain_scalar_safe)
			end
		end
	else
		for i = 1, row_count do
			local row = rows[i]
			for j = 1, col_count do
				scratch[j] = format_cell(row[cols[j]], quote_pattern, plain_scalar_safe)
			end
			line_count += 1
			lines[line_count] = tbl_concat(scratch, delimiter, 1, col_count)
		end
	end
	return tbl_concat(lines, "\n") .. "\n"
end

function M.encode(rows: { any }, opts: EncodeOptions?): string
	check("csv.encode", rows, 1, "rows", "table")
	check("csv.encode", opts, 2, "opts", "table", true)
	check_options("csv.encode", opts, { headers = "any", delimiter = "any" })
	local options: EncodeOptions = opts or {}
	local delimiter = check_delimiter("encode", options.delimiter)
	local headers_opt = options.headers
	if headers_opt ~= nil and val_type(headers_opt) ~= "boolean" and val_type(headers_opt) ~= "table" then
		error(("csv.encode: headers must be a boolean or table, not %s"):format(val_type(headers_opt)), 0)
	end

	local quote_pattern = "[" .. escape_pattern(delimiter) .. '"\r\n]'
	local plain_scalar_safe = delimiter == "," or delimiter == "\t"
	local scratch: { string } = {}
	local row_count = #rows
	if row_count == 0 then
		if type(headers_opt) == "table" and #headers_opt > 0 then
			return encode_row(headers_opt, #headers_opt, delimiter, quote_pattern, plain_scalar_safe, scratch) .. "\n"
		end
		return ""
	end

	local first = rows[1]
	if val_type(first) ~= "table" then
		error(("csv.encode: row 1 must be a table, not %s"):format(val_type(first)), 0)
	end
	if is_sequence(first) and #first > 0 then
		local lines: { string } = tbl_create(row_count + 1) :: { string }
		local line_count = 0
		if type(headers_opt) == "table" then
			line_count += 1
			lines[line_count] = encode_row(headers_opt, #headers_opt, delimiter, quote_pattern, plain_scalar_safe, scratch)
		end
		for i = 1, row_count do
			local row = rows[i]
			if val_type(row) ~= "table" then
				error(("csv.encode: row %d must be a table, not %s"):format(i, val_type(row)), 0)
			end
			if not is_sequence(row) then
				error(("csv.encode: row %d must be a list without gaps, as row 1 is"):format(i), 0)
			end
			line_count += 1
			lines[line_count] = encode_row(row, #row, delimiter, quote_pattern, plain_scalar_safe, scratch)
		end
		return tbl_concat(lines, "\n") .. "\n"
	end
	return encode_records(rows, row_count, headers_opt, delimiter, quote_pattern, plain_scalar_safe, scratch)
end

local load_file = ext("_files").loader("csv")

function M.load(path: string, opts: Options?): ({ any }, { string }?)
	check("csv.load", path, 1, "path", "string")
	local delimiter, headers, numbers = parse_options("load", opts)
	local key = ("%s\0%s\0%s\0%s"):format(path, tostring(headers), delimiter, tostring(numbers))
	return load_file(path, key, nil, function(text: string)
		return parse(text, delimiter, headers, numbers)
	end)
end

return M
