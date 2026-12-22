-- DeepSeek Flash vision: describe(path, question?) uploads a PNG, JPEG, WebP or GIF and returns an answer as text
--!strict

local ds: typeof(require("./_deepseek")) = ext("_deepseek")
local provider: typeof(require("./_provider_deepseek")) = ext("_provider_deepseek")
local M = {}

local function mime(data: string): string
	if data:sub(1, 8) == "\137PNG\r\n\26\n" then
		return "image/png"
	elseif data:sub(1, 3) == "\255\216\255" then
		return "image/jpeg"
	elseif data:sub(1, 4) == "RIFF" and data:sub(9, 12) == "WEBP" then
		return "image/webp"
	elseif data:match("^GIF8[79]a") then
		return "image/gif"
	end
	error("ds_vision: expected PNG, JPEG, WebP or GIF", 0)
end

function M.describe(path: string, question: string?): string
	local data = ds.file(path, 32)
	local image = { type = "image", mime_type = mime(data), data = ext("bytes").base64(data) }
	local prompt = { type = "text", text = question or "Describe this image." }
	local request = provider.request({
		model = "deepseek-flash",
		tools = {},
		steps = { { type = "user_input", content = { image, prompt } } },
	})
	local reply = provider.parse(ds.post("ds_vision", json.encode(request)))
	assert(reply.status == "completed", "ds_vision: incomplete response")
	local texts = {}
	for _, step in reply.steps do
		if step.type == "model_output" then
			for _, part in step.content do
				table.insert(texts, part.text)
			end
		end
	end
	assert(#texts > 0, "ds_vision: missing answer")
	return table.concat(texts, "\n")
end

return M
