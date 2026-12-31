-- researches a question on the web with Exa's Deep Search: deep(query, objective, {queries?, schema?, count?}) -> answer and sources
--!strict

local http: typeof(require("./_http")) = ext("_http")
local note = http.note

local M = {}

M.attempts = 3
M.timeout = 180
M.highlight_limit = 600
M.answer = "A grounded answer to the query that serves the objective: the specific facts and figures, "
	.. "with what disagrees between sources said plainly"

type Research = {
	answer: unknown,
	grounding: { any },
	results: typeof(http.sources(nil, false)),
	notices: { string },
	cost: number?,
}

type DeepOptions = { queries: { string }?, schema: { [string]: any }?, count: number? }

local function research_text(r: Research): string
	local parts: { string } = {}
	if type(r.answer) == "string" then
		if r.answer ~= "" then
			table.insert(parts, r.answer)
		end
	elseif r.answer ~= nil then
		table.insert(parts, (json.encode(r.answer)))
	end
	for _, n in r.notices do
		table.insert(parts, "notice: " .. n)
	end
	if #r.results == 0 then
		table.insert(parts, "[no sources]")
	else
		table.insert(parts, "Sources:\n" .. http.format_sources(r.results, M.highlight_limit))
	end
	return table.concat(parts, "\n\n")
end
local ResearchText = { __tostring = research_text }

local function parse_deep_options(query: string, objective: string, options: DeepOptions?): (number, { string }?, { [string]: any }?)
	http.check("exa.deep", query, 1, "query", "string")
	http.check("exa.deep", objective, 2, "objective", "string")
	http.check("exa.deep", options, 3, "options", "table", true)
	http.options("exa.deep", options, { queries = "any", schema = "any", count = "any" })
	local given: DeepOptions = options or {}
	if query:match("^%s*$") then
		error("exa.deep: the query is empty", 0)
	end
	if objective:match("^%s*$") or #objective > 4096 then
		error("exa.deep: the objective must be 1 to 4096 characters and not all spaces", 0)
	end
	local count = given.count or 10
	if type(count) ~= "number" or count < 1 or count > 100 or count % 1 ~= 0 then
		error("exa.deep: count must be a whole number from 1 to 100", 0)
	end
	local queries = given.queries
	if queries ~= nil then
		http.check("exa.deep", queries, 3, "options.queries", "table")
		if #queries > 10 then
			error("exa.deep: queries holds at most 10 searches", 0)
		end
		for i, q in queries do
			if type(q) ~= "string" or q:match("^%s*$") then
				error(("exa.deep: queries[%s] must be a search, not %s"):format(tostring(i), type(q)), 0)
			end
		end
		queries = #queries > 0 and queries or nil
	end
	local schema = given.schema
	if schema ~= nil then
		http.check("exa.deep", schema, 3, "options.schema", "table")
		if schema.type ~= "object" then
			error('exa.deep: a schema is of type "object"; leave it out for a text answer', 0)
		end
	end
	return count, queries, schema
end

function M.deep(query: string, objective: string, options: DeepOptions?)
	local count, queries, schema = parse_deep_options(query, objective, options)
	if not host.endpoints.exa then
		error("exa: hx was started without EXA_API_KEY, so Exa's Deep Search cannot be used", 0)
	end

	note("  exa deep " .. query:gsub("%c", " "))
	local answer = http.call({
		endpoint = "exa",
		body = json.encode({
			query = query,
			objective = objective,
			additionalQueries = queries,
			type = "deep",
			numResults = count,
			contents = { highlights = true },
			outputSchema = schema or { type = "text", description = M.answer },
		}),
		attempts = M.attempts,
		timeout = M.timeout,
		label = "exa",
		what = "exa.deep",
		sender = "Exa",
	})

	local notices: { string } = {}
	for _, n in type(answer.notices) == "table" and answer.notices or {} do
		if type(n) == "table" and type(n.message) == "string" then
			table.insert(notices, n.message)
		end
	end
	for _, w in type(answer.warnings) == "table" and answer.warnings or {} do
		if type(w) == "table" and type(w.message) == "string" then
			note("  exa warning: " .. w.message)
		end
	end
	if type(answer.output) ~= "table" then
		error("exa.deep: Exa response is missing output", 0)
	end
	if type(answer.results) ~= "table" then
		error("exa.deep: Exa response is missing results", 0)
	end
	local output = answer.output
	local cost = type(answer.costDollars) == "table" and answer.costDollars.total or nil
	local research: Research = {
		answer = output.content ~= json.null and output.content or nil,
		grounding = type(output.grounding) == "table" and output.grounding or {},
		results = http.sources(answer.results, false),
		notices = notices,
		cost = type(cost) == "number" and cost or nil,
	}
	return setmetatable(research, ResearchText)
end

return M
