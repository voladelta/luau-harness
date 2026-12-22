-- DeepSeek OCR: recognize(path, purpose?) uploads an image, PDF, Word or PowerPoint file -> {pages, page_count, usage}. Purpose is text_recognition or rich_layout_recognition.
--!strict

local ds: typeof(require("./_deepseek")) = ext("_deepseek")
local M = {}

function M.recognize(path: string, purpose: string?)
	local mode = purpose or "text_recognition"
	assert(mode == "text_recognition" or mode == "rich_layout_recognition", "ds_ocr: invalid purpose")
	local data = ds.file(path, 64)
	local boundary = "hx-deepseek"
	while data:find(boundary, 1, true) do
		boundary = "hx-deepseek-" .. tostring(math.random(1, 1000000000))
	end
	local filename = "upload" .. (path:match("(%.[%w]+)$") or "")
	local body = table.concat({
		"--" .. boundary,
		'Content-Disposition: form-data; name="purpose"',
		"",
		mode,
		"--" .. boundary,
		'Content-Disposition: form-data; name="file"; filename="' .. filename .. '"',
		"Content-Type: application/octet-stream",
		"",
		data,
		"--" .. boundary .. "--",
		"",
	}, "\r\n")
	local reply = ds.post("ds_ocr", body, boundary)
	assert(type(reply.pages) == "table", "ds_ocr: missing pages")
	return reply
end

return M
