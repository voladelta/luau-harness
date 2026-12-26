-- DeepSeek Responses API requests and replies
--!strict

local deepseek = { stable_prefix = true }

local efforts: { [string]: string } = { minimal = "low", low = "low", max = "max", ultra = "max" }

local function parts(content: { any }, assistant: boolean): { any }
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
				text = "[DeepSeek cannot receive this inline " .. part.type .. ". Extract the text locally.]",
			})
		end
	end
	return result
end

function deepseek.request(request: any): any
	local input = json.array({})
	for _, step in request.steps do
		if step.type == "user_input" or step.type == "model_output" then
			local assistant = step.type == "model_output"
			table.insert(input, {
				type = "message",
				role = if assistant then "assistant" else "user",
				content = parts(step.content, assistant),
			})
		elseif step.type == "thought" and step.reasoning then
			table.insert(input, { type = "reasoning", content = step.reasoning })
		elseif step.type == "function_call" then
			table.insert(input, {
				type = "function_call",
				call_id = step.id,
				name = step.name,
				arguments = step.raw_arguments or json.encode(step.arguments),
			})
		elseif step.type == "function_result" then
			table.insert(input, {
				type = "function_call_output",
				call_id = step.call_id,
				output = parts(step.result, false),
			})
		end
	end
	local tools = json.array({})
	for _, tool in request.tools do
		table.insert(tools, {
			type = "function",
			name = tool.name,
			description = tool.description,
			parameters = tool.parameters,
		})
	end
	return {
		model = request.model,
		instructions = request.system,
		input = input,
		tools = tools,
		reasoning = { effort = efforts[request.effort] or "high" },
		max_output_tokens = request.max_output_tokens,
	}
end

local function failure(response: any): string?
	if type(response) == "table" then
		local err = response.error
		if type(err) == "table" then
			local detail = if type(err.message) == "string" and err.message ~= "" then err.message else nil
			local code = if type(err.code) == "string" and err.code ~= "" then err.code else nil
			if code and detail and not detail:lower():find(code:lower(), 1, true) then
				return code .. ": " .. detail
			end
			return detail or code
		elseif type(response.message) == "string" and response.message ~= "" then
			return response.message
		end
	end
	return nil
end

function deepseek.http_error(text: string): string?
	return failure(json.decode(text))
end

local overflow_hints = {
	"context_length_exceeded",
	"prompt_too_long",
	"request_too_large",
	"context length",
	"context_length",
	"maximum context",
	"prompt is too long",
	"too many tokens",
	"token limit",
	"exceeds the model",
}

function deepseek.is_context_overflow(status: any, text: string): boolean
	if status ~= 400 and status ~= 413 and status ~= 422 then
		return false
	end
	local detail = (deepseek.http_error(text) or text):lower()
	for _, hint in overflow_hints do
		if detail:find(hint, 1, true) then
			return true
		end
	end
	return false
end

function deepseek.reply(text: string): any
	local answer, err = json.decode(text)
	if type(answer) ~= "table" then
		error("invalid DeepSeek response: " .. (err or "expected an object"), 0)
	end
	return deepseek.parse(answer)
end

function deepseek.parse(answer: any): any
	local status = answer.status
	if status ~= "completed" and status ~= "incomplete" then
		error("DeepSeek: " .. (failure(answer) or "unexpected response status " .. tostring(status)), 0)
	end
	if status == "incomplete" and type(answer.incomplete_details) == "table"
		and answer.incomplete_details.reason == "content_filter" then
		error("DeepSeek: response stopped by content filter", 0)
	end
	assert(type(answer.output) == "table", "DeepSeek: missing response output")
	local steps: { any } = {}
	for _, item in answer.output do
		if item.type == "reasoning" then
			table.insert(steps, { type = "thought", reasoning = item.content })
		elseif item.type == "message" then
			local content = {}
			for _, part in item.content do
				if part.type == "output_text" then
					table.insert(content, { type = "text", text = part.text })
				end
			end
			table.insert(steps, { type = "model_output", content = content })
		elseif item.type == "function_call" then
			if status == "incomplete" then
				continue
			end
			assert(type(item.call_id) == "string" and item.call_id ~= "", "DeepSeek: missing call_id")
			assert(type(item.name) == "string" and item.name ~= "", "DeepSeek: missing function name")
			local raw = item.arguments
			local args = if type(raw) == "string" and raw:match("^%s*{") then json.decode(raw) else nil
			table.insert(steps, {
				type = "function_call",
				id = item.call_id,
				name = item.name,
				arguments = args,
				raw_arguments = raw,
			})
			status = "requires_action"
		end
	end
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
		status = status,
		steps = steps,
		usage = {
			total_input_tokens = usage.input_tokens,
			total_cached_tokens = if type(cached) == "table" then cached.cached_tokens else nil,
			total_output_tokens = if known then math.max(0, (raw_output :: number) - (thoughts :: number)) else nil,
			total_thought_tokens = thoughts,
		},
	}
end

return deepseek
