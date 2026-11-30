-- what the built-in extensions that call a web API share: progress lines, error messages, retries, argument checks
--!strict

local M = {}

function M.note(text: string)
	if not host.quiet then
		host.log(text)
	end
end

function M.message(text: string?): string
	local ok, body = pcall(json.decode, text or "")
	if ok and type(body) == "table" then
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

function M.check(fname: string, value: unknown, position: number, name: string, kind: string, optional: boolean?)
	if type(value) == kind or value == nil and optional then
		return
	end
	error(("%s: argument %d (%s) must be a %s, not %s"):format(fname, position, name, kind, type(value)), 0)
end

function M.clip(text: string, limit: number): string
	text = text:gsub("%s+", " ")
	local length = utf8.len(text)
	if length and length > limit then
		text = text:sub(1, utf8.offset(text, limit + 1) - 1) .. " ..."
	elseif not length and #text > limit then
		text = text:sub(1, limit) .. " ..."
	end
	return text
end

function M.text_of(value: unknown): string?
	return if type(value) == "string" and value ~= "" then value else nil
end

function M.highlights(raw: unknown, collapse: boolean?): { string }
	local out = {}
	for _, h in type(raw) == "table" and raw :: { unknown } or {} do
		if type(h) == "string" then
			table.insert(out, if collapse then (h:gsub("%s+", " ")) else h)
		end
	end
	return out
end

export type Source = {
	title: string,
	url: string,
	highlights: { string },
	content: string?,
	date: string?,
	author: string?,
}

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
	attempts: number,
	timeout: number,
	label: string,
	what: string,
	sender: string,
}

function M.call(request: Request): { [string]: any }
	for attempt = 1, request.attempts do
		local status, text = host.post(request.endpoint, request.body, { timeout = request.timeout })
		if status == 200 then
			local ok, value = pcall(json.decode, text)
			if not ok or type(value) ~= "table" then
				error(
					("%s: %s sent an answer that is not JSON: %s"):format(
						request.label,
						request.sender,
						tostring(text):sub(1, 300)
					),
					0
				)
			end
			return value
		end
		local retry = type(status) ~= "number" or status == 408 or status == 429 or status >= 500
		if not retry or attempt == request.attempts then
			error(("%s failed (%s): %s"):format(request.what, tostring(status or "no answer"), M.message(text)), 0)
		end
		local wait = 2 ^ attempt
		M.note(("  %s failed (%s), retrying in %d s"):format(request.label, tostring(status or text), wait))
		host.sleep(wait)
	end
	error("unreachable")
end

return M
