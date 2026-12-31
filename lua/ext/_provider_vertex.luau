--!strict

local vertex = {
	xhigh = { ["gemini-4-neon"] = true, ["gemini-4-helium"] = true },
	rpi = { lead = "gemini-4-carbon", agent = "gemini-4-helium" },
}

local function media(part: any): any
	if part.uri then
		return { fileData = { mimeType = part.mime_type, fileUri = part.uri } }
	end
	return { inlineData = { mimeType = part.mime_type, data = part.data } }
end

local function response(step: any): any
	local text, files = {}, {}
	for _, part in step.result do
		if part.type == "text" then
			table.insert(text, part.text)
		else
			table.insert(files, media(part))
		end
	end
	return {
		name = step.name,
		response = { [if step.is_error then "error" else "output"] = table.concat(text, "\n") },
		parts = if #files > 0 then files else nil,
	}
end

function vertex.request(request: any): any
	local contents: { any } = {}
	for _, step in request.steps do
		local role = if step.type == "user_input" or step.type == "function_result" then "user" else "model"
		local turn = contents[#contents]
		if not turn or turn.role ~= role then
			turn = { role = role, parts = {} }
			table.insert(contents, turn)
		end
		if step.type == "function_call" then
			table.insert(turn.parts, {
				functionCall = { name = step.name, args = step.arguments },
				thoughtSignature = step.signature,
			})
		elseif step.type == "function_result" then
			table.insert(turn.parts, { functionResponse = response(step) })
		elseif step.type == "thought" then
			table.insert(turn.parts, step.vertexPart or { thoughtSignature = step.signature })
		else
			for _, part in step.content do
				table.insert(turn.parts, if part.type == "text"
					then { text = part.text, thoughtSignature = part.signature }
					else media(part))
			end
		end
	end
	local declarations = {}
	for _, tool in request.tools do
		table.insert(declarations, {
			name = tool.name,
			description = tool.description,
			parametersJsonSchema = tool.parameters,
		})
	end
	return {
		contents = contents,
		systemInstruction = { parts = { { text = request.system } } },
		tools = if #declarations > 0 then { { functionDeclarations = declarations } } else nil,
		generationConfig = {
			maxOutputTokens = request.max_output_tokens,
			thinkingConfig = if request.effort then { thinkingLevel = string.upper(request.effort) } else nil,
		},
	}
end

function vertex.http_error(text: string): string?
	local decoded = json.decode(text)
	if type(decoded) == "table" then
		local first = decoded[1] or decoded
		if type(first) == "table" and type(first.error) == "table" and type(first.error.message) == "string" then
			return first.error.message
		end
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
	"request payload size exceeds",
}

function vertex.is_context_overflow(status: any, text: string): boolean
	if status ~= 400 and status ~= 413 and status ~= 422 then
		return false
	end
	local detail = (vertex.http_error(text) or text):lower()
	for _, hint in overflow_hints do
		if detail:find(hint, 1, true) then
			return true
		end
	end
	return false
end

function vertex.reply(text: string): any
	local chunks, err = json.decode(text)
	if type(chunks) ~= "table" or not chunks[1] then
		error("invalid Vertex AI stream: " .. (err or text:sub(1, 300)), 0)
	end
	local steps: { any } = {}
	local usage: any = {}
	local reason, status = nil, "completed"
	for _, chunk in chunks do
		if chunk.error or chunk.promptFeedback and chunk.promptFeedback.blockReason then
			error("Vertex AI: " .. tostring(if chunk.error then chunk.error.message else chunk.promptFeedback.blockReason), 0)
		end
		usage = chunk.usageMetadata or usage
		local candidate = chunk.candidates and chunk.candidates[1]
		if not candidate then
			continue
		end
		reason = candidate.finishReason or reason
		for _, part in candidate.content and candidate.content.parts or {} do
			local call = part.functionCall
			if call then
				status = "requires_action"
				table.insert(steps, {
					type = "function_call", name = call.name, arguments = call.args or {},
					id = "vertex_" .. tostring(#steps + 1), signature = part.thoughtSignature,
				})
			elseif part.thought or not part.text then
				table.insert(steps, { type = "thought", vertexPart = part })
			else
				local last = steps[#steps]
				if not last or last.type ~= "model_output" then
					last = { type = "model_output", content = {} }
					table.insert(steps, last)
				end
				table.insert(last.content, { type = "text", text = part.text, signature = part.thoughtSignature })
			end
		end
	end
	if not reason then
		error("Vertex AI: the stream ended without a finish reason", 0)
	elseif reason == "MAX_TOKENS" then
		status = "incomplete"
	elseif reason ~= "STOP" then
		error("Vertex AI stopped generation: " .. reason, 0)
	end
	return {
		status = status,
		steps = steps,
		usage = {
			total_input_tokens = usage.promptTokenCount,
			total_cached_tokens = usage.cachedContentTokenCount,
			total_output_tokens = usage.candidatesTokenCount,
			total_thought_tokens = usage.thoughtsTokenCount,
		},
	}
end

return vertex
