-- Shared transport for DeepSeek tools
--!strict

local http: typeof(require("./_http")) = ext("_http")
local M = {}

function M.post(name: string, body: string, boundary: string?): any
	return http.call({
		endpoint = name,
		body = body,
		boundary = boundary,
		timeout = 200,
		attempts = if name == "ds_search" or name == "ds_fetch" then 3 else 1,
		label = name,
		what = name,
		sender = "DeepSeek",
	})
end

function M.file(path: string, mib: number): string
	local stat = assert(host.stat(path))
	assert(stat.size <= mib * 1024 * 1024, "DeepSeek file exceeds " .. mib .. " MiB")
	local data = assert(host.read(path))
	assert(#data > 0 and #data <= mib * 1024 * 1024, "invalid DeepSeek file size")
	return data
end

return M
