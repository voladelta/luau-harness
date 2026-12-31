--!strict

local M = {}

function M.note(text: string)
	if not host.quiet then
		host.log(text)
	end
end

function M.message(text: string?): string
	local body = json.decode(text or "")
	if type(body) == "table" then
		local err = body.error
		if type(err) == "table" and type(err.message) == "string" then
			return err.message
		elseif type(err) == "string" then
			return err
		elseif type(body.message) == "string" then
			return body.message
		end
	end
	return tostring(text):sub(1, 300)
end

M.check = ext("_check")
M.options = ext("_options")
M.clip = ext("_format").clip

function M.text_of(value: unknown, keep_empty: boolean?): string?
	return if type(value) == "string" and (keep_empty or value ~= "") then value else nil
end

local function highlights(raw: unknown, collapse: boolean?): { string }
	local out = {}
	for _, h in type(raw) == "table" and raw :: { unknown } or {} do
		if type(h) == "string" then
			table.insert(out, if collapse then (h:gsub("%s+", " ")) else h)
		end
	end
	return out
end

type Source = {
	title: string,
	url: string,
	highlights: { string },
	content: string?,
	date: string?,
	author: string?,
}

function M.sources(rows: unknown, web: boolean): { Source }
	local sources: { Source } = {}
	if type(rows) == "table" then
		for _, row in rows :: { { [string]: unknown } } do
			if type(row) ~= "table" then
				error("search results hold a " .. type(row) .. " where a source belongs", 0)
			end
			table.insert(sources, {
				title = M.text_of(row.title) or "",
				url = M.text_of(row.url) or "",
				highlights = highlights(row.highlights, web),
				content = if web then M.text_of(row.text) else nil,
				date = M.text_of(row.publishedDate, not web),
				author = M.text_of(row.author, not web),
			})
		end
	end
	return sources
end

function M.format_sources(results: { Source }, highlight_limit: number): string
	local blocks = {}
	for i, s in results do
		local about = {}
		for _, part in { s.author, s.date and s.date:sub(1, 10) } do
			if part and part ~= "" then
				table.insert(about, part)
			end
		end
		local lines = { ("%d. %s"):format(i, s.title) }
		if #about > 0 then
			lines[1] ..= " (" .. table.concat(about, ", ") .. ")"
		end
		table.insert(lines, "   " .. s.url)
		local text = M.clip(table.concat(s.highlights, " ... "), highlight_limit)
		if text ~= "" then
			table.insert(lines, "   " .. text)
		end
		if s.content then
			table.insert(lines, "   content:\n" .. s.content)
		end
		table.insert(blocks, table.concat(lines, "\n"))
	end
	return table.concat(blocks, "\n\n")
end

type Request = {
	endpoint: string,
	body: string,
	boundary: string?,
	attempts: number,
	timeout: number,
	label: string,
	what: string,
	sender: string,
}

function M.call(request: Request): { [string]: any }
	for attempt = 1, request.attempts do
		local status, text, retry_after = host.post(request.endpoint, request.body, {
			timeout = request.timeout,
			boundary = request.boundary,
		})
		if status == 200 then
			local value, decode_err = json.decode(text)
			if type(value) ~= "table" then
				local detail = if decode_err then tostring(decode_err) else tostring(text):sub(1, 300)
				error(("%s: %s sent an answer that is not JSON: %s"):format(request.label, request.sender, detail), 0)
			end
			return value
		end
		local retry = type(status) ~= "number" or status == 408 or status == 429 or status >= 500
		if not retry or attempt == request.attempts then
			error(("%s failed (%s): %s"):format(request.what, tostring(status or "no answer"), M.message(text)), 0)
		end
		local wait = math.min(120, math.max(2 ^ attempt, retry_after or 0))
		M.note(("  %s failed (%s), retrying in %d s"):format(request.label, tostring(status or text), wait))
		host.sleep(wait)
	end
	error("unreachable")
end

return M
