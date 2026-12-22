-- DeepSeek web search: search(query, count?, need_content?) -> array of {title, url, snippet, summary, content, ...}
--!strict

local ds: typeof(require("./_deepseek")) = ext("_deepseek")
local M = {}

function M.search(query: string, count: number?, need_content: boolean?)
	assert(type(query) == "string" and query:find("%S") and (utf8.len(query) or math.huge) <= 10000,
		"ds_search: expected a query of 1 to 10000 characters")
	assert(count == nil or type(count) == "number" and count % 1 == 0 and count >= 1 and count <= 50,
		"ds_search: count must be an integer from 1 to 50")
	assert(need_content == nil or type(need_content) == "boolean", "ds_search: expected a boolean for need_content")
	local reply = ds.post("ds_search", json.encode({ query = query, count = count, need_content = need_content }))
	assert(type(reply.results) == "table", "ds_search: missing results")
	return reply.results
end

return M
