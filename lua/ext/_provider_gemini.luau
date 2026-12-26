-- Gemini Interactions requests and replies
--!strict

local gemini = {
	xhigh = { ["gemini-4-neon"] = true, ["gemini-4-helium"] = true },
	rpi = { lead = "gemini-4-carbon", agent = "gemini-4-helium" },
}

function gemini.request(request: any, continuation: string?): any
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
		store = false,
		system_instruction = request.system,
		generation_config = if request.effort or request.max_output_tokens
			then { thinking_level = request.effort, max_output_tokens = request.max_output_tokens }
			else nil,
		input = request.steps,
		tools = tools,
		continuation_token = continuation,
	}
end

local function non_empty(value: any): string?
	if type(value) == "string" then
		return if value ~= "" then value else nil
	elseif type(value) == "number" or type(value) == "boolean" then
		return tostring(value)
	end
	return nil
end

local function detail_of(fault: any): string?
	if type(fault) == "table" then
		return non_empty(fault.message) or non_empty(fault.code)
	end
	return non_empty(fault)
end

function gemini.http_error(text: string): string?
	local decoded = json.decode(text)
	if type(decoded) == "table" then
		local first = if type(decoded.errors) == "table" then decoded.errors[1] else nil
		return detail_of(decoded.error) or detail_of(first) or non_empty(decoded.message)
	end
	return nil
end

local overflow_hints = {
	"context length",
	"context_length",
	"maximum number of tokens",
	"token count exceeds",
	"input token count",
	"too many tokens",
	"prompt is too long",
	"request payload size exceeds",
}

function gemini.is_context_overflow(status: any, text: string): boolean
	if status ~= 400 and status ~= 413 and status ~= 422 then
		return false
	end
	local detail = (gemini.http_error(text) or text):lower()
	for _, hint in overflow_hints do
		if detail:find(hint, 1, true) then
			return true
		end
	end
	return false
end

function gemini.reply(text: string): any
	local answer, err = json.decode(text)
	if type(answer) ~= "table" or type(answer.steps) ~= "table" then
		error("the model endpoint sent a reply this loop cannot read: " .. (err or text:sub(1, 300)), 0)
	end
	local status = if answer.status == "requires_continuation" then "incomplete" else answer.status
	if status ~= "completed" and status ~= "requires_action" and status ~= "incomplete" then
		local first = if type(answer.errors) == "table" then answer.errors[1] else nil
		local detail = detail_of(first) or detail_of(answer.error) or non_empty(answer.message)
		error(("the model request failed (%s): %s"):format(tostring(status), detail or "unknown error"), 0)
	end
	local token = answer.continuation_token
	return {
		steps = answer.steps,
		status = status,
		usage = type(answer.usage) == "table" and answer.usage or nil,
		continuation = if answer.status == "requires_continuation" and type(token) == "string" and token ~= ""
			then token
			else nil,
	}
end

return gemini
