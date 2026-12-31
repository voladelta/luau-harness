-- searches the web and reads pages, through Exa: search(query, {count?, content?}) -> results, fetch(url) -> markdown
--!strict

local http: typeof(require("./_http")) = ext("_http")
local note, check, text_of = http.note, http.check, http.text_of

local M = {}

M.attempts = 3
M.timeout = 60
M.highlight_limit = 800
M.content_limit = 20000

type SearchOptions = { count: number?, content: boolean? }

local function call(name: string, what: string, request: { [string]: unknown }): { [string]: any }
	if not host.endpoints[name] then
		error(what .. ": hx was started without EXA_API_KEY, so Exa cannot be used", 0)
	end
	return http.call({
		endpoint = name,
		body = json.encode(request),
		attempts = M.attempts,
		timeout = M.timeout,
		label = what:match("%.(.*)$") :: string,
		what = what,
		sender = "Exa",
	})
end

local Results = {
	__tostring = function(results: typeof(http.sources(nil, false))): string
		return if #results == 0 then "[no results]" else http.format_sources(results, M.highlight_limit)
	end,
}

local SEARCH_OPTIONS = { count = "any", content = "boolean" }

function M.search(query: string, options: SearchOptions?)
	check("web.search", query, 1, "query", "string")
	check("web.search", options, 2, "options", "table", true)
	http.options("web.search", options, SEARCH_OPTIONS)
	local given: SearchOptions = options or {}
	if query:match("^%s*$") or #query > 2000 then
		error("web.search: the query must be 1 to 2000 bytes and not all spaces", 0)
	end
	local count = given.count or 10
	if type(count) ~= "number" or count < 1 or count > 50 or count % 1 ~= 0 then
		error("web.search: count must be a whole number from 1 to 50", 0)
	end
	note("  search " .. query:gsub("%c", " "))
	local answer = call("exa", "web.search", {
		query = query,
		type = "auto",
		numResults = count,
		contents = {
			highlights = true,
			text = if given.content then { maxCharacters = M.content_limit } else nil,
		},
	})
	if type(answer.results) ~= "table" then
		error("web.search: Exa response is missing results", 0)
	end
	return setmetatable(http.sources(answer.results, true), Results)
end

function M.fetch(url: string): string
	check("web.fetch", url, 1, "url", "string")
	if not url:match("^[Hh][Tt][Tt][Pp][Ss]?://[^/%s]") or #url > 8192 then
		error("web.fetch: the url must start with http:// or https://, name a host, and be at most 8192 bytes", 0)
	end
	note("  fetch " .. url:gsub("%c", ""))
	local answer = call("contents", "web.fetch", { ids = { url }, text = true })
	local page = type(answer.results) == "table" and answer.results[1]
	if type(page) ~= "table" then
		local status = type(answer.statuses) == "table" and answer.statuses[1]
		local failure = type(status) == "table" and type(status.error) == "table" and status.error or {}
		error(("web.fetch: Exa could not read %s: %s"):format(url, text_of(failure.tag) or "it gave no reason"), 0)
	end
	local title = text_of(page.title) or ""
	if type(page.text) ~= "string" then
		error(("web.fetch: Exa returned no text for %s"):format(url), 0)
	end
	local content: string = page.text
	if title ~= "" and not content:sub(1, 500):find(title, 1, true) then
		content = "# " .. title .. "\n\n" .. content
	end
	return content ~= "" and content or "[the page has no content]"
end

return M
