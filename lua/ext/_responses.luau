--!strict

local responses = {}

function responses.parts(content: { any }, assistant: boolean, provider: string): { any }
	local result = json.array({})
	for _, part in content do
		if part.type == "text" then
			table.insert(result, { type = if assistant then "output_text" else "input_text", text = part.text })
		elseif part.type == "image" and not assistant then
			table.insert(result, {
				type = "input_image",
				image_url = "data:" .. part.mime_type .. ";base64," .. part.data,
			})
		else
			table.insert(result, {
				type = if assistant then "output_text" else "input_text",
				text = "[" .. provider .. " cannot receive this inline " .. part.type .. ". Extract the text locally.]",
			})
		end
	end
	return result
end

function responses.tools(specs: { any }, strict: boolean?): { any }
	local tools = json.array({})
	for _, tool in specs do
		table.insert(tools, {
			type = "function",
			name = tool.name,
			description = tool.description,
			parameters = tool.parameters,
			strict = strict,
		})
	end
	return tools
end

function responses.call(item: any, provider: string): any
	assert(type(item.call_id) == "string" and item.call_id ~= "", provider .. ": missing call_id")
	assert(type(item.name) == "string" and item.name ~= "", provider .. ": missing function name")
	local raw = item.arguments
	local args: any, args_err: string? = nil, nil
	if type(raw) == "string" and raw:match("^%s*{") then
		args, args_err = json.decode(raw)
	end
	return {
		type = "function_call",
		id = item.call_id,
		name = item.name,
		arguments = args,
		arguments_error = args_err,
	}
end

function responses.usage(answer: any): any
	local usage = if type(answer.usage) == "table" then answer.usage else {}
	local cached = usage.input_tokens_details
	local generated = usage.output_tokens_details
	local raw_output = usage.output_tokens
	local raw_thought = if type(generated) == "table" then generated.reasoning_tokens else nil
	local function whole(value: any): boolean
		return type(value) == "number" and value >= 0 and value % 1 == 0
	end
	local known = whole(raw_output) and (raw_thought == nil or whole(raw_thought))
	local thoughts = if known then raw_thought or 0 else raw_thought
	return {
		total_input_tokens = usage.input_tokens,
		total_cached_tokens = if type(cached) == "table" then cached.cached_tokens else nil,
		total_output_tokens = if known then math.max(0, (raw_output :: number) - (thoughts :: number)) else nil,
		total_thought_tokens = thoughts,
	}
end

return responses
