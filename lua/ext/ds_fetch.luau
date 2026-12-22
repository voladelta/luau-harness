-- DeepSeek web fetch: fetch(url) -> {title, content} with Markdown content
--!strict

local ds: typeof(require("./_deepseek")) = ext("_deepseek")
local M = {}

function M.fetch(url: string)
	local authority = url:match("^https?://([^/?#%s]+)")
	assert(authority and not authority:find("@") and not url:find("%s") and (utf8.len(url) or math.huge) <= 8192,
		"ds_fetch: expected an HTTP(S) URL without credentials")
	local reply = ds.post("ds_fetch", json.encode({ url = url }))
	assert(type(reply.content) == "string", "ds_fetch: missing page content")
	return reply
end

return M
