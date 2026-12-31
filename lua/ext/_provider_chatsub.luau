--!strict

local load_responses: () -> any = assert(
	host.load(host.extensions._responses, "=hx/ext/_responses")
)
local responses: typeof(require("./_responses")) = load_responses()
local chatsub = { stable_prefix = true }
local priority = host.chat_priority
local reported_tier: string? = nil
local efforts: { [string]: boolean } = { low = true, medium = true, high = true, xhigh = true }

function chatsub.request(r: any): any
	assert(efforts[r.effort or "high"], "Unsupported ChatGPT effort")
	local input = json.array({})
	if r.system and r.system ~= "" then
		table.insert(input, { type = "message", role = "developer", content = r.system })
	end
	local calls: { [string]: "pending" | "answered" } = {}
	for _, step in r.steps do
		if step.type == "user_input" then
			table.insert(input, { type = "message", role = "user", content = responses.parts(step.content, false, "ChatGPT") })
		elseif step.type == "function_result" then
			assert(calls[step.call_id] == "pending", "Unmatched ChatGPT result")
			calls[step.call_id] = "answered"
			table.insert(input, {
				type = "function_call_output",
				call_id = step.call_id,
				output = responses.parts(step.result, false, "ChatGPT"),
			})
		else
			local item = assert(step.chat_item, "Missing ChatGPT history item")
			if step.type == "function_call" then
				assert(step.id == item.call_id and not calls[step.id], "Duplicate or unmatched ChatGPT call")
				calls[step.id] = "pending"
			end
			table.insert(input, item)
		end
	end
	for _, state in calls do
		assert(state == "answered", "Missing ChatGPT tool result")
	end
	local functions = responses.tools(r.tools, false)
	return {
		model = r.model,
		prompt_cache_key = r.prompt_cache_key,
		service_tier = if priority == "fast" then "priority" else "default",
		store = false,
		stream = true,
		input = input,
		include = { "reasoning.encrypted_content" },
		reasoning = { effort = r.effort or "high" },
		tools = if #functions > 0 then {
			{ type = "namespace", name = "hx", description = "Local hx tools", tools = functions },
		} else json.array({}),
	}
end

function chatsub.reply(text: string, request: any?): any
	local answer = assert(json.decode(text, true)).response
	assert(answer.status == "completed" and #answer.output > 0, "Invalid ChatGPT completion")
	if not host.quiet and answer.service_tier and answer.service_tier ~= reported_tier then
		local tier = answer.service_tier
		local reported = if tier == "priority" or tier == "fast" or tier == "default" or tier == "auto" then tier else "unknown"
		host.log(("  ChatGPT priority requested %s, server reported %s"):format(priority, reported))
		reported_tier = tier
	end
	local seen, tools = {}, {}
	if request then
		for _, step in request.steps do
			if step.type == "function_call" then
				seen[step.id] = true
			end
		end
		for _, tool in request.tools do
			tools[tool.name] = true
		end
	end
	local steps = {}
	local status = "completed"
	for _, item in answer.output do
		assert(item.status == nil or item.status == json.null or item.status == "completed", "Incomplete ChatGPT item")
		local step: any
		if item.type == "function_call" then
			step = responses.call(item, "ChatGPT")
			assert(item.namespace == "hx" and (if request then tools[step.name] else step.name == "lua"),
				"Unexpected ChatGPT tool")
			assert(not seen[step.id], "Duplicate ChatGPT call")
			assert(step.arguments and (step.name ~= "lua" or type(step.arguments.code) == "string"),
				"Invalid ChatGPT function arguments" .. (if step.arguments_error then ": " .. step.arguments_error else ""))
			seen[step.id] = true
			status = "requires_action"
		elseif item.type == "message" then
			assert(item.role == "assistant" and #item.content > 0, "Invalid ChatGPT message")
			local content = {}
			for _, part in item.content do
				assert(part.type == "output_text" and type(part.text) == "string", "Unsupported ChatGPT output")
				table.insert(content, { type = "text", text = part.text })
			end
			step = { type = "model_output", content = content }
		elseif item.type == "reasoning" then
			step = { type = "thought" }
		else
			error("Unsupported ChatGPT item", 0)
		end
		step.chat_item = item
		table.insert(steps, step)
	end
	return { status = status, steps = steps, usage = responses.usage(answer) }
end

function chatsub.is_context_overflow(status: number, text: string): boolean
	return status == 400 and text == "context_length_exceeded"
end

return chatsub
