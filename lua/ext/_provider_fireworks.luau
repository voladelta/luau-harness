--!strict

local load_responses: () -> any = assert(
	host.load(host.extensions._responses, "=hx/ext/_responses")
)
local responses: typeof(require("./_responses")) = load_responses()
local fireworks = { stable_prefix = true }

local efforts: { [string]: string } = {
	low = "low",
	medium = "medium",
	high = "high",
	xhigh = "high",
}

local function normalize_model(name: string): string
	if name:find("/", 1, true) then
		return name
	end
	return "accounts/fireworks/routers/" .. name
end

function fireworks.request(request: any): any
	local input = json.array({})
	for _, step in request.steps do
		if step.type == "user_input" or step.type == "model_output" then
			local assistant = step.type == "model_output"
			table.insert(input, {
				type = "message",
				role = if assistant then "assistant" else "user",
				content = responses.parts(step.content, assistant, "Fireworks"),
			})
		elseif step.type == "thought" and step.reasoning then
			table.insert(input, {
				type = "reasoning",
				content = step.reasoning,
				summary = step.summary or json.array({}),
			})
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
				output = responses.parts(step.result, false, "Fireworks"),
			})
		end
	end
	local tools = if type(request.tools) == "table" and #request.tools > 0
		then responses.tools(request.tools, nil)
		else nil
	return {
		model = normalize_model(request.model),
		instructions = request.system,
		input = input,
		tools = tools,
		reasoning = { effort = efforts[request.effort] or "high" },
		store = false,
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

function fireworks.http_error(text: string): string?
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

function fireworks.is_context_overflow(status: any, text: string): boolean
	if status ~= 400 and status ~= 413 and status ~= 422 then
		return false
	end
	local detail = (fireworks.http_error(text) or text):lower()
	for _, hint in overflow_hints do
		if detail:find(hint, 1, true) then
			return true
		end
	end
	return false
end

function fireworks.reply(text: string): any
	local answer, err = json.decode(text)
	if type(answer) ~= "table" then
		error("invalid Fireworks response: " .. (err or "expected an object"), 0)
	end
	return fireworks.parse(answer)
end

function fireworks.parse(answer: any): any
	local status = answer.status
	if status ~= "completed" and status ~= "incomplete" then
		error("Fireworks: " .. (failure(answer) or "unexpected response status " .. tostring(status)), 0)
	end
	if status == "incomplete" and type(answer.incomplete_details) == "table"
		and answer.incomplete_details.reason == "content_filter" then
		error("Fireworks: response stopped by content filter", 0)
	end
	assert(type(answer.output) == "table", "Fireworks: missing response output")
	local steps: { any } = {}
	for _, item in answer.output do
		if item.type == "reasoning" then
			table.insert(steps, { type = "thought", reasoning = item.content, summary = item.summary })
		elseif item.type == "message" then
			local content = {}
			for _, part in item.content do
				if part.type == "output_text" then
					table.insert(content, { type = "text", text = part.text })
				elseif part.type == "refusal" then
					error("Fireworks refused: " .. tostring(part.refusal), 0)
				else
					error("Fireworks: unsupported message part " .. tostring(part.type), 0)
				end
			end
			table.insert(steps, { type = "model_output", content = content })
		elseif item.type == "function_call" then
			if status == "incomplete" then
				continue
			end
			local call = responses.call(item, "Fireworks")
			call.raw_arguments = item.arguments
			table.insert(steps, call)
			status = "requires_action"
		else
			error("Fireworks: unsupported output item " .. tostring(item.type), 0)
		end
	end
	return { status = status, steps = steps, usage = responses.usage(answer) }
end

return fireworks
