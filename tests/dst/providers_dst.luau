--!strict

local real_json = json

local M = {}

local TINY_PNG = "\137PNG\r\n\26\n\0\0\0\13IHDR\0\0\0\1\0\0\0\1\8\6\0\0\0\31\21\196\137\0\0\0\10IDATx\156c\0\1\0\0\5\0\1\13\10\45\180\0\0\0\0IEND\174B\96\130"

type ProviderStats = {
	requests: number,
	faults: number,
	overflow: number,
	retries: number,
	virtual_secs: number,
}

type ScenarioResult = {
	hash: string,
	info: ProviderStats,
}

local function is_compact_text(text: any): boolean
	if type(text) ~= "string" then
		return false
	end
	return string.find(text, "about to be replaced by a summary", 1, true) ~= nil
end

local function gemini_text_reply(
	text: string,
	input_tokens: number,
	cached_tokens: number,
	output_tokens: number,
	thought_tokens: number?,
	status: string?
): string
	return real_json.encode({
		status = status or "completed",
		steps = {
			{ type = "model_output", content = { { type = "text", text = text } } },
		},
		usage = {
			total_input_tokens = input_tokens,
			total_cached_tokens = cached_tokens,
			total_output_tokens = output_tokens,
			total_thought_tokens = thought_tokens or 0,
		},
	})
end

local function gemini_call_reply(
	call_id: string,
	code: string,
	input_tokens: number,
	cached_tokens: number,
	output_tokens: number,
	thought_tokens: number?,
	prefix_text: string?
): string
	local steps: { any } = {}
	if prefix_text then
		table.insert(steps, { type = "model_output", content = { { type = "text", text = prefix_text } } })
	end
	table.insert(steps, {
		type = "function_call",
		id = call_id,
		name = "lua",
		arguments = { code = code },
	})
	return real_json.encode({
		status = "requires_action",
		steps = steps,
		usage = {
			total_input_tokens = input_tokens,
			total_cached_tokens = cached_tokens,
			total_output_tokens = output_tokens,
			total_thought_tokens = thought_tokens or 0,
		},
	})
end

local function run_gemini_scenario(engine: any, sources: any, seed: number): ScenarioResult
	local req_count = 0
	local faults = 0
	local overflow_count = 0
	local retry_count = 0
	local tool_step = 0
	local total_tool_steps = 3 + (seed % 2)
	local model = if seed % 2 == 0 then "gemini-4-helium" else "gemini-4-carbon"
	local effort = if seed % 3 == 0 then "xhigh" else "high"
	local expected_effort = if effort == "xhigh" and model == "gemini-4-carbon" then "high" else effort
	local phase = "main"
	local injected_429 = false
	local injected_503 = false
	local overflow_done = false
	local compacted = false
	local continuation_pending: { token: string, id: string, code: string }? = nil
	local direct_seg = 0

	local sim = engine.new({
		seed = seed * 31 + 1,
		provider = "gemini",
		model = model,
		effort = effort,
		sources = sources,
		on_post = function(_proc: any, endpoint: string, body: string, _opts: any, rng: any): { [string]: any }
			assert(endpoint == "session", "gemini expected session endpoint")
			req_count += 1
			local decoded: any = real_json.decode(body)
			assert(type(decoded) == "table", "gemini request must decode to table")
			assert(decoded.model == model, "gemini request model mismatch")
			assert(decoded.store == false, "gemini request store must be false")

			if phase == "malformed" then
				faults += 1
				return { latency_ticks = 1, status = 200, text = "{not-valid-json" }
			end

			if phase == "direct_cont" then
				direct_seg += 1
				if direct_seg == 1 then
					assert(decoded.continuation_token == nil, "first segment must not carry continuation_token")
					return {
						latency_ticks = 1,
						status = 200,
						text = real_json.encode({
							status = "requires_continuation",
							continuation_token = "direct-tok-1",
							steps = {
								{ type = "model_output", content = { { type = "text", text = "alpha-" } } },
							},
							usage = {
								total_input_tokens = 300,
								total_cached_tokens = 120,
								total_output_tokens = 20,
								total_thought_tokens = 10,
							},
						}),
					}
				end
				assert(decoded.continuation_token == "direct-tok-1", "second segment missing continuation_token")
				return {
					latency_ticks = 1,
					status = 200,
					text = gemini_text_reply("beta", 50, 30, 35, 15, "completed"),
				}
			end

			local input_steps = if type(decoded.input) == "table" then decoded.input else {}
			local is_compact = false
			if #input_steps > 0 then
				local last = input_steps[#input_steps]
				if last.type == "user_input" and type(last.content) == "table" and #last.content > 0 then
					if is_compact_text(last.content[#last.content].text) then
						is_compact = true
					end
				end
			end

			if is_compact then
				compacted = true
				assert(
					type(decoded.generation_config) == "table" and decoded.generation_config.thinking_level == "low",
					"gemini compact must use low thinking_level"
				)
				return {
					latency_ticks = rng:int(1, 3),
					status = 200,
					text = gemini_text_reply("## Task\n- gemini dst\n## Done\n- ok", 180, 90, 25, 5),
				}
			end

			assert(
				type(decoded.generation_config) == "table"
					and decoded.generation_config.thinking_level == expected_effort,
				("gemini effort mismatch: got %s expected %s"):format(
					tostring(decoded.generation_config and decoded.generation_config.thinking_level),
					expected_effort
				)
			)

			if decoded.continuation_token and continuation_pending then
				assert(
					decoded.continuation_token == continuation_pending.token,
					"gemini continuation_token mismatch"
				)
				local pending = continuation_pending
				continuation_pending = nil
				return {
					latency_ticks = rng:int(1, 3),
					status = 200,
					text = gemini_call_reply(pending.id, pending.code, 40, 20, 30, 8, "part2"),
				}
			end

			if not injected_429 and tool_step == 1 then
				injected_429 = true
				faults += 1
				retry_count += 1
				return {
					latency_ticks = 1,
					status = 429,
					text = '{"error":{"message":"rate limit exceeded"}}',
					retry_after = rng:int(2, 4),
				}
			end

			if not injected_503 and tool_step == 2 then
				injected_503 = true
				faults += 1
				retry_count += 1
				return {
					latency_ticks = 1,
					status = 503,
					text = '{"error":{"message":"service temporarily unavailable"}}',
				}
			end

			if not overflow_done and tool_step >= 3 then
				overflow_done = true
				faults += 1
				overflow_count += 1
				local ov_status = if seed % 2 == 0 then 400 else 413
				local ov_msg = if ov_status == 400
					then '{"error":{"message":"input token count exceeds maximum context length"}}'
					else '{"error":{"message":"request payload size exceeds limit"}}'
				return { latency_ticks = 1, status = ov_status, text = ov_msg }
			end

			if tool_step >= total_tool_steps then
				return {
					latency_ticks = rng:int(1, 3),
					status = 200,
					text = gemini_text_reply("gemini done " .. tostring(tool_step), 260, 130, 42, 12),
				}
			end

			tool_step += 1
			local cid = ("gem-%d-%d"):format(seed, tool_step)
			local code = ("write('g%d.txt', string.rep('g', %d)) return string.rep('G', %d)"):format(
				tool_step,
				rng:int(60, 120),
				rng:int(420, 620)
			)

			if tool_step == 1 then
				continuation_pending = { token = "gtok-" .. cid, id = cid, code = code }
				return {
					latency_ticks = rng:int(1, 3),
					status = 200,
					text = real_json.encode({
						status = "requires_continuation",
						continuation_token = "gtok-" .. cid,
						steps = {
							{ type = "model_output", content = { { type = "text", text = "part1-" } } },
						},
						usage = {
							total_input_tokens = 240,
							total_cached_tokens = 100,
							total_output_tokens = 18,
							total_thought_tokens = 6,
						},
					}),
				}
			end

			return {
				latency_ticks = rng:int(1, 3),
				status = 200,
				text = gemini_call_reply(cid, code, 280 + tool_step * 40, 140, 35, 9),
			}
		end,
	})

	local ok, result = sim.run(function()
		local loop = sim.load_loop()
		loop.compact_at = 500000
		loop.max_replies = 30
		local system = loop.system_prompt()
		local talk = loop.Conversation.new()
		talk:say("run gemini provider dst")
		local t0 = sim.now()
		loop.turn(system, talk)
		local elapsed = sim.now() - t0
		assert(elapsed >= 2.0, ("seed=%d [gemini]: expected backoff sleep >= 2s, got %.3f"):format(seed, elapsed))
		engine.assert_conversation_valid(talk, seed, "gemini_turn")
		assert(injected_429 and injected_503 and overflow_done and compacted, "gemini did not exercise all fault paths")
		assert(continuation_pending == nil, "gemini continuation was not consumed")

		phase = "direct_cont"
		local merged = loop.request(system, talk.steps)
		assert(merged.status == "completed", "gemini merged status must be completed")
		assert(merged.usage.initial_input_tokens == 300, "gemini initial_input_tokens mismatch")
		assert(merged.usage.total_input_tokens == 350, "gemini total_input_tokens mismatch")
		assert(merged.usage.total_cached_tokens == 150, "gemini total_cached_tokens mismatch")
		assert(merged.usage.total_output_tokens == 55, "gemini total_output_tokens mismatch")
		assert(merged.usage.total_thought_tokens == 25, "gemini total_thought_tokens mismatch")

		local with_tok = loop.provider.reply(real_json.encode({
			status = "requires_continuation",
			continuation_token = "tok-direct",
			steps = { { type = "model_output", content = { { type = "text", text = "more" } } } },
		}))
		assert(with_tok.status == "incomplete" and with_tok.continuation == "tok-direct", "gemini requires_continuation mapping")

		local no_tok = loop.provider.reply(real_json.encode({
			status = "requires_continuation",
			steps = { { type = "model_output", content = { { type = "text", text = "cut" } } } },
		}))
		assert(no_tok.status == "incomplete" and no_tok.continuation == nil, "gemini requires_continuation without token")

		local fail_ok, fail_err = pcall(loop.provider.reply, real_json.encode({
			status = "failed",
			steps = {},
			errors = { { message = "quota exhausted" } },
		}))
		assert(not fail_ok and tostring(fail_err):find("quota exhausted", 1, true) ~= nil, "gemini failed status error")

		assert(loop.provider.http_error('{"error":{"code":"ERR_CODE"}}') == "ERR_CODE", "gemini http_error code")
		assert(loop.provider.http_error('{"errors":[{"message":"first err"}]}') == "first err", "gemini http_error list")
		assert(loop.provider.http_error('{"message":"top msg"}') == "top msg", "gemini http_error message")
		assert(not loop.provider.is_context_overflow(500, "context length"), "gemini overflow ignores 500")
		assert(not loop.provider.is_context_overflow(400, "unrelated bad request"), "gemini overflow ignores non-hint")

		phase = "malformed"
		local before_bad = req_count
		local bad_talk = loop.Conversation.new()
		bad_talk:say("trigger malformed reply")
		local bad_ok, bad_err = pcall(loop.turn, system, bad_talk)
		assert(not bad_ok, "gemini malformed JSON must error")
		assert(
			tostring(bad_err):find("the model endpoint sent a reply this loop cannot read", 1, true) ~= nil,
			"gemini malformed JSON message mismatch: " .. tostring(bad_err)
		)
		assert(req_count == before_bad + 1, "gemini malformed JSON must not retry")

		return {
			requests = req_count,
			faults = faults,
			overflow = overflow_count,
			retries = retry_count,
			virtual_secs = sim.now(),
		}
	end)

	if not ok then
		error(("providers_dst [gemini] failed on seed=%d: %s\n%s"):format(seed, tostring(result), sim.dump(40)), 0)
	end
	return { hash = sim.hash(), info = result }
end

local function run_vertex_scenario(engine: any, sources: any, seed: number): ScenarioResult
	local req_count = 0
	local faults = 0
	local overflow_count = 0
	local retry_count = 0
	local tool_step = 0
	local effort_list = { "low", "medium", "high" }
	local effort = effort_list[(seed % #effort_list) + 1]
	local phase = "main"
	local injected_429 = false
	local injected_503 = false
	local injected_max_tokens = false
	local overflow_done = false
	local compacted = false
	local saw_inline_image = false
	local saw_error_response = false
	local saw_thought_roundtrip = false

	local sim = engine.new({
		seed = seed * 31 + 2,
		provider = "vertex",
		model = "gemini-4-helium",
		effort = effort,
		sources = sources,
		on_post = function(_proc: any, endpoint: string, body: string, _opts: any, rng: any): { [string]: any }
			assert(endpoint == "session", "vertex expected session endpoint")
			req_count += 1
			local decoded: any = real_json.decode(body)
			assert(type(decoded) == "table", "vertex request must decode to table")
			assert(type(decoded.contents) == "table" and #decoded.contents >= 1, "vertex request missing contents")
			assert(type(decoded.systemInstruction) == "table", "vertex request missing systemInstruction")

			if phase == "safety" then
				faults += 1
				return {
					latency_ticks = 1,
					status = 200,
					text = real_json.encode({
						{
							candidates = {
								{
									finishReason = "SAFETY",
									content = { parts = { { text = "blocked" } } },
								},
							},
						},
					}),
				}
			end

			for _, content in decoded.contents do
				for _, part in content.parts or {} do
					if part.thought == true and part.thoughtSignature == "vsig-thought-1" then
						saw_thought_roundtrip = true
					end
					if type(part.functionResponse) == "table" then
						local fr = part.functionResponse
						if type(fr.parts) == "table" and #fr.parts > 0 then
							local first = fr.parts[1]
							if
								type(first.inlineData) == "table"
								and first.inlineData.mimeType == "image/png"
								and type(first.inlineData.data) == "string"
								and #first.inlineData.data > 0
							then
								saw_inline_image = true
							end
						end
						if type(fr.response) == "table" and type(fr.response.error) == "string" then
							if fr.response.error:find("vertex boom", 1, true) then
								saw_error_response = true
							end
						end
					end
				end
			end

			local last_turn = decoded.contents[#decoded.contents]
			local is_compact = false
			if last_turn and last_turn.role == "user" and type(last_turn.parts) == "table" and #last_turn.parts > 0 then
				if is_compact_text(last_turn.parts[#last_turn.parts].text) then
					is_compact = true
				end
			end

			if is_compact then
				compacted = true
				assert(
					decoded.generationConfig.thinkingConfig.thinkingLevel == "LOW",
					"vertex compact thinkingLevel must be LOW"
				)
				return {
					latency_ticks = rng:int(1, 3),
					status = 200,
					text = real_json.encode({
						{
							candidates = {
								{
									finishReason = "STOP",
									content = { parts = { { text = "## Task\n- vertex summary\n## Done\n- ok" } } },
								},
							},
							usageMetadata = {
								promptTokenCount = 150,
								cachedContentTokenCount = 50,
								candidatesTokenCount = 20,
								thoughtsTokenCount = 5,
							},
						},
					}),
				}
			end

			assert(
				decoded.generationConfig.thinkingConfig.thinkingLevel == string.upper(effort),
				"vertex thinkingLevel mismatch"
			)

			if not injected_429 and tool_step == 1 then
				injected_429 = true
				faults += 1
				retry_count += 1
				return {
					latency_ticks = 1,
					status = 429,
					text = '[{"error":{"message":"quota throttled"}}]',
					retry_after = rng:int(2, 3),
				}
			end

			if not injected_503 and tool_step == 2 then
				injected_503 = true
				faults += 1
				retry_count += 1
				return {
					latency_ticks = 1,
					status = 503,
					text = '{"error":{"message":"vertex backend busy"}}',
				}
			end

			if not overflow_done and tool_step >= 3 then
				overflow_done = true
				faults += 1
				overflow_count += 1
				if seed % 2 == 0 then
					return {
						latency_ticks = 1,
						status = 400,
						text = '[{"error":{"message":"input token count exceeds maximum number of tokens"}}]',
					}
				end
				return {
					latency_ticks = 1,
					status = 413,
					text = '{"error":{"message":"request payload size exceeds limit"}}',
				}
			end

			if not injected_max_tokens and tool_step == 2 then
				injected_max_tokens = true
				faults += 1
				if seed % 2 == 0 then
					return {
						latency_ticks = 1,
						status = 200,
						text = real_json.encode({
							{
								candidates = {
									{
										finishReason = "MAX_TOKENS",
										content = {
											parts = {
												{
													functionCall = {
														name = "lua",
														args = { code = "write('vertex_cutoff.txt', 'bad')" },
													},
													thoughtSignature = "vsig-cut",
												},
											},
										},
									},
								},
								usageMetadata = {
									promptTokenCount = 210,
									cachedContentTokenCount = 80,
									candidatesTokenCount = 30,
									thoughtsTokenCount = 10,
								},
							},
						}),
					}
				end
				return {
					latency_ticks = 1,
					status = 200,
					text = real_json.encode({
						{
							candidates = {
								{
									finishReason = "MAX_TOKENS",
									content = { parts = { { text = "partial vertex text" } } },
								},
							},
							usageMetadata = {
								promptTokenCount = 210,
								cachedContentTokenCount = 80,
								candidatesTokenCount = 25,
								thoughtsTokenCount = 8,
							},
						},
					}),
				}
			end

			if tool_step >= 3 then
				return {
					latency_ticks = rng:int(1, 3),
					status = 200,
					text = real_json.encode({
						{
							candidates = {
								{ content = { parts = { { text = "vertex ", thoughtSignature = "vsig-out-1" } } } },
							},
						},
						{
							candidates = {
								{
									finishReason = "STOP",
									content = { parts = { { text = "complete", thoughtSignature = "vsig-out-2" } } },
								},
							},
							usageMetadata = {
								promptTokenCount = 400,
								cachedContentTokenCount = 200,
								candidatesTokenCount = 55,
								thoughtsTokenCount = 19,
							},
						},
					}),
				}
			end

			tool_step += 1
			local code: string
			if tool_step == 1 then
				code = "see('img.png') return string.rep('V', 480)"
			elseif tool_step == 2 then
				code = "error('vertex boom', 0)"
			else
				code = "write('v3.txt', string.rep('v', 100)) return string.rep('W', 520)"
			end

			return {
				latency_ticks = rng:int(1, 3),
				status = 200,
				text = real_json.encode({
					{
						candidates = {
							{
								content = {
									parts = {
										{ thought = true, text = "vertex reasoning", thoughtSignature = "vsig-thought-1" },
									},
								},
							},
						},
					},
					{
						candidates = {
							{
								content = {
									parts = {
										{ text = "running step ", thoughtSignature = "vsig-txt-1" },
									},
								},
							},
						},
					},
					{
						candidates = {
							{
								finishReason = "STOP",
								content = {
									parts = {
										{
											functionCall = { name = "lua", args = { code = code } },
											thoughtSignature = "vsig-call-1",
										},
									},
								},
							},
						},
						usageMetadata = {
							promptTokenCount = 300 + tool_step * 50,
							cachedContentTokenCount = 120,
							candidatesTokenCount = 40,
							thoughtsTokenCount = 15,
						},
					},
				}),
			}
		end,
	})

	sim.vfs.write("/sim/project/img.png", TINY_PNG, true)

	local ok, result = sim.run(function()
		local loop = sim.load_loop()
		loop.compact_at = 500000
		loop.max_replies = 30
		local system = loop.system_prompt()
		local talk = loop.Conversation.new()
		talk:say("run vertex provider dst")
		loop.turn(system, talk)

		engine.assert_conversation_valid(talk, seed, "vertex_turn")
		assert(sim.vfs.stat("/sim/project/vertex_cutoff.txt") == nil, "vertex MAX_TOKENS call must not execute")
		assert(saw_thought_roundtrip, "vertex thought vertexPart did not round-trip")
		assert(saw_inline_image, "vertex inline image functionResponse not observed")
		assert(saw_error_response, "vertex error functionResponse not observed")
		assert(
			injected_429 and injected_503 and injected_max_tokens and overflow_done and compacted,
			"vertex fault paths missing"
		)

		local mapped = loop.provider.reply(real_json.encode({
			{
				candidates = {
					{
						finishReason = "STOP",
						content = { parts = { { text = "ok" } } },
					},
				},
				usageMetadata = {
					promptTokenCount = 777,
					cachedContentTokenCount = 333,
					candidatesTokenCount = 88,
					thoughtsTokenCount = 22,
				},
			},
		}))
		assert(mapped.usage.total_input_tokens == 777, "vertex promptTokenCount mapping")
		assert(mapped.usage.total_cached_tokens == 333, "vertex cachedContentTokenCount mapping")
		assert(mapped.usage.total_output_tokens == 88, "vertex candidatesTokenCount mapping")
		assert(mapped.usage.total_thought_tokens == 22, "vertex thoughtsTokenCount mapping")

		local uri_req = loop.provider.request({
			model = "gemini-4-helium",
			system = "sys",
			steps = {
				{
					type = "user_input",
					content = { { type = "image", uri = "gs://bucket/a.png", mime_type = "image/png" } },
				},
			},
			tools = {},
			effort = "high",
		})
		assert(
			uri_req.contents[1].parts[1].fileData.fileUri == "gs://bucket/a.png",
			"vertex fileData uri mapping"
		)

		local blk_ok, blk_err = pcall(loop.provider.reply, real_json.encode({
			{ promptFeedback = { blockReason = "PROHIBITED_CONTENT" } },
		}))
		assert(not blk_ok and tostring(blk_err):find("PROHIBITED_CONTENT", 1, true) ~= nil, "vertex blockReason error")

		local inv_ok, inv_err = pcall(loop.provider.reply, "[]")
		assert(not inv_ok and tostring(inv_err):find("invalid Vertex AI stream", 1, true) ~= nil, "vertex empty stream")

		phase = "safety"
		local before_safety = req_count
		local safe_talk = loop.Conversation.new()
		safe_talk:say("trigger safety stop")
		local safe_ok, safe_err = pcall(loop.turn, system, safe_talk)
		assert(not safe_ok, "vertex SAFETY stop must fail")
		assert(
			tostring(safe_err):find("Vertex AI stopped generation: SAFETY", 1, true) ~= nil,
			"vertex SAFETY error mismatch: " .. tostring(safe_err)
		)
		assert(req_count == before_safety + 1, "vertex SAFETY must not retry")

		return {
			requests = req_count,
			faults = faults,
			overflow = overflow_count,
			retries = retry_count,
			virtual_secs = sim.now(),
		}
	end)

	if not ok then
		error(("providers_dst [vertex] failed on seed=%d: %s\n%s"):format(seed, tostring(result), sim.dump(40)), 0)
	end
	return { hash = sim.hash(), info = result }
end

local function make_chatsub_envelope(
	tier: string,
	output_items: { any },
	input_tokens: number,
	cached_tokens: number,
	output_tokens: number,
	reasoning_tokens: number
): string
	return real_json.encode({
		type = "response.completed",
		response = {
			status = "completed",
			service_tier = tier,
			output = output_items,
			usage = {
				input_tokens = input_tokens,
				input_tokens_details = { cached_tokens = cached_tokens },
				output_tokens = output_tokens,
				output_tokens_details = { reasoning_tokens = reasoning_tokens },
			},
		},
	})
end

local function run_chatsub_scenario(engine: any, sources: any, seed: number): ScenarioResult
	local req_count = 0
	local faults = 0
	local overflow_count = 0
	local retry_count = 0
	local tool_step = 0
	local chat_priority = if seed % 2 == 0 then "fast" else "default"
	local expected_tier = if chat_priority == "fast" then "priority" else "default"
	local effort_list = { "low", "medium", "high", "xhigh" }
	local effort = effort_list[(seed % #effort_list) + 1]
	local phase = "main"
	local injected_429 = false
	local injected_503 = false
	local overflow_done = false
	local compacted = false
	local saw_reasoning_rt = false
	local saw_call_rt = false
	local saw_message_rt = false
	local first_call_id = ("chat-c-%d-1"):format(seed)

	local sim = engine.new({
		seed = seed * 31 + 3,
		provider = "chatsub",
		model = "gpt-5.4",
		effort = effort,
		chat_priority = chat_priority,
		quiet = false,
		sources = sources,
		on_post = function(_proc: any, endpoint: string, body: string, _opts: any, rng: any): { [string]: any }
			assert(endpoint == "session", "chatsub expected session endpoint")
			req_count += 1
			local decoded: any = real_json.decode(body)
			assert(type(decoded) == "table", "chatsub request must decode to table")
			assert(decoded.service_tier == expected_tier, "chatsub service_tier mismatch")
			local cache_key = decoded.prompt_cache_key
			assert(type(cache_key) == "string" and string.sub(cache_key, 1, 3) == "hx-",
				"chatsub prompt_cache_key missing")
			assert(
				type(decoded.tools) == "table"
					and #decoded.tools == 1
					and decoded.tools[1].type == "namespace"
					and decoded.tools[1].name == "hx"
					and decoded.tools[1].tools[1].strict == false,
				"chatsub strict namespace=hx mismatch"
			)
			assert(decoded.input[1].role == "developer", "chatsub first input must be developer role")

			if phase == "dup_call" then
				faults += 1
				return {
					latency_ticks = 1,
					status = 200,
					text = make_chatsub_envelope("default", {
						{
							type = "function_call",
							call_id = first_call_id,
							name = "lua",
							namespace = "hx",
							arguments = '{"code":"return 1"}',
							status = "completed",
						},
					}, 100, 50, 20, 5),
				}
			elseif phase == "bad_ns" then
				faults += 1
				return {
					latency_ticks = 1,
					status = 200,
					text = make_chatsub_envelope("default", {
						{
							type = "function_call",
							call_id = "bad-ns-call",
							name = "lua",
							namespace = "other",
							arguments = '{"code":"return 1"}',
							status = "completed",
						},
					}, 100, 50, 20, 5),
				}
			elseif phase == "bad_tool" then
				faults += 1
				return {
					latency_ticks = 1,
					status = 200,
					text = make_chatsub_envelope("default", {
						{
							type = "function_call",
							call_id = "bad-tool-call",
							name = "unknown_tool",
							namespace = "hx",
							arguments = '{"code":"return 1"}',
							status = "completed",
						},
					}, 100, 50, 20, 5),
				}
			elseif phase == "long_retry_after" then
				faults += 1
				return {
					latency_ticks = 1,
					status = 429,
					text = "rate_limit_exceeded",
					retry_after = 180,
				}
			end

			for _, item in decoded.input do
				if item.type == "reasoning" and item.encrypted_content == "enc-chat-1" then
					saw_reasoning_rt = true
				elseif item.type == "function_call" and item.call_id == first_call_id and item.namespace == "hx" then
					saw_call_rt = true
				elseif item.type == "message" and item.role == "assistant" then
					saw_message_rt = true
				end
			end

			local last_item = decoded.input[#decoded.input]
			local is_compact = false
			if last_item and last_item.type == "message" and last_item.role == "user" and type(last_item.content) == "table" then
				local last_part = last_item.content[#last_item.content]
				if last_part and is_compact_text(last_part.text) then
					is_compact = true
				end
			end

			if is_compact then
				compacted = true
				assert(decoded.reasoning.effort == "low", "chatsub compact effort must be low")
				return {
					latency_ticks = 1,
					status = 200,
					text = make_chatsub_envelope("default", {
						{
							type = "message",
							role = "assistant",
							status = "completed",
							content = { { type = "output_text", text = "## Task\n- chat summary\n## Done\n- ok" } },
						},
					}, 200, 100, 30, 5),
				}
			end

			assert(decoded.reasoning.effort == effort, "chatsub reasoning effort mismatch")

			if not injected_429 and tool_step == 1 then
				injected_429 = true
				faults += 1
				retry_count += 1
				return {
					latency_ticks = 1,
					status = 429,
					text = "rate_limit_exceeded",
					retry_after = rng:int(2, 3),
				}
			end

			if not injected_503 and tool_step == 2 then
				injected_503 = true
				faults += 1
				retry_count += 1
				return { latency_ticks = 1, status = 503, text = "upstream overloaded" }
			end

			if not overflow_done and tool_step >= 3 then
				overflow_done = true
				faults += 1
				overflow_count += 1
				return { latency_ticks = 1, status = 400, text = "context_length_exceeded" }
			end

			if tool_step >= 3 then
				return {
					latency_ticks = rng:int(1, 3),
					status = 200,
					text = make_chatsub_envelope("default", {
						{
							type = "reasoning",
							id = "rs-final",
							status = real_json.null,
							encrypted_content = "enc-final",
							summary = {},
						},
						{
							type = "message",
							role = "assistant",
							status = "completed",
							content = { { type = "output_text", text = "chatsub finished cleanly" } },
						},
					}, 500, 250, 90, 30),
				}
			end

			tool_step += 1
			local cid = ("chat-c-%d-%d"):format(seed, tool_step)
			local tier = if tool_step <= 2 then "priority" else "default"
			local code = ("write('ch%d.txt', string.rep('c', 90)) return string.rep('C', %d)"):format(
				tool_step,
				rng:int(440, 560)
			)
			return {
				latency_ticks = rng:int(1, 3),
				status = 200,
				text = make_chatsub_envelope(tier, {
					{
						type = "reasoning",
						id = "rs-" .. tostring(tool_step),
						status = real_json.null,
						encrypted_content = "enc-chat-" .. tostring(tool_step),
						summary = {},
					},
					{
						type = "message",
						role = "assistant",
						status = "completed",
						content = { { type = "output_text", text = "step " .. tostring(tool_step) } },
					},
					{
						type = "function_call",
						call_id = cid,
						name = "lua",
						namespace = "hx",
						arguments = real_json.encode({ code = code }),
						status = "completed",
					},
				}, 1000 + tool_step * 100, 400, 140, 45),
			}
		end,
	})

	sim.host.chat_profile = "dst-chat"

	local ok, result = sim.run(function()
		local loop = sim.load_loop()
		loop.compact_at = 500000
		loop.max_replies = 30
		local system = loop.system_prompt()
		local talk = loop.Conversation.new()
		talk:say("run chatsub provider dst")
		loop.turn(system, talk)

		engine.assert_conversation_valid(talk, seed, "chatsub_turn")
		assert(saw_reasoning_rt and saw_call_rt and saw_message_rt, "chatsub chat_item round-trip incomplete")
		assert(injected_429 and injected_503 and overflow_done and compacted, "chatsub fault paths missing")

		local tier_logs: { string } = {}
		for _, line in sim.logs do
			if line:find("ChatGPT priority requested", 1, true) then
				table.insert(tier_logs, line)
			end
		end
		assert(
			#tier_logs == 2,
			("seed=%d [chatsub]: expected 2 tier change logs, got %d"):format(seed, #tier_logs)
		)
		assert(
			tier_logs[1]:find("requested " .. chat_priority .. ", server reported priority", 1, true) ~= nil,
			"chatsub first tier log mismatch: " .. tier_logs[1]
		)
		assert(
			tier_logs[2]:find("requested " .. chat_priority .. ", server reported default", 1, true) ~= nil,
			"chatsub second tier log mismatch: " .. tier_logs[2]
		)

		local parsed = loop.provider.reply(make_chatsub_envelope("default", {
			{
				type = "message",
				role = "assistant",
				status = "completed",
				content = { { type = "output_text", text = "usage check" } },
			},
		}, 1200, 500, 140, 45))
		assert(parsed.usage.total_input_tokens == 1200, "chatsub input_tokens mismatch")
		assert(parsed.usage.total_cached_tokens == 500, "chatsub cached_tokens mismatch")
		assert(parsed.usage.total_output_tokens == 95, "chatsub output_tokens - reasoning_tokens mismatch")
		assert(parsed.usage.total_thought_tokens == 45, "chatsub reasoning_tokens mismatch")

		phase = "dup_call"
		local dup_talk = loop.Conversation.new()
		dup_talk.steps = table.clone(talk.steps)
		dup_talk:say("repeat call id")
		local dup_ok, dup_err = pcall(loop.turn, system, dup_talk)
		assert(
			not dup_ok and tostring(dup_err):find("Duplicate ChatGPT call", 1, true) ~= nil,
			"chatsub cross-turn duplicate call_id not rejected: " .. tostring(dup_err)
		)

		local intra_ok, intra_err = pcall(loop.provider.reply, make_chatsub_envelope("default", {
			{
				type = "function_call",
				call_id = "same-id",
				name = "lua",
				namespace = "hx",
				arguments = '{"code":"return 1"}',
			},
			{
				type = "function_call",
				call_id = "same-id",
				name = "lua",
				namespace = "hx",
				arguments = '{"code":"return 2"}',
			},
		}, 100, 0, 20, 0))
		assert(not intra_ok and tostring(intra_err):find("Duplicate ChatGPT call", 1, true) ~= nil, "chatsub intra-reply dup")

		phase = "bad_ns"
		local ns_talk = loop.Conversation.new()
		ns_talk:say("wrong namespace")
		local ns_ok, ns_err = pcall(loop.turn, system, ns_talk)
		assert(not ns_ok and tostring(ns_err):find("Unexpected ChatGPT tool", 1, true) ~= nil, "chatsub bad namespace")

		phase = "bad_tool"
		local tool_talk = loop.Conversation.new()
		tool_talk:say("unknown tool")
		local tool_ok, tool_err = pcall(loop.turn, system, tool_talk)
		assert(not tool_ok and tostring(tool_err):find("Unexpected ChatGPT tool", 1, true) ~= nil, "chatsub bad tool")

		local missing_res_ok, missing_res_err = pcall(loop.provider.request, {
			model = "gpt-5.4",
			system = "sys",
			effort = "high",
			tools = {},
			steps = {
				{
					type = "function_call",
					id = "orphan-1",
					name = "lua",
					arguments = { code = "return 1" },
					chat_item = {
						type = "function_call",
						call_id = "orphan-1",
						name = "lua",
						namespace = "hx",
						arguments = '{"code":"return 1"}',
					},
				},
			},
		})
		assert(
			not missing_res_ok and tostring(missing_res_err):find("Missing ChatGPT tool result", 1, true) ~= nil,
			"chatsub missing tool result not rejected"
		)

		local unm_ok, unm_err = pcall(loop.provider.request, {
			model = "gpt-5.4",
			system = "sys",
			effort = "high",
			tools = {},
			steps = {
				{
					type = "function_result",
					call_id = "ghost-1",
					name = "lua",
					result = { { type = "text", text = "hi" } },
				},
			},
		})
		assert(
			not unm_ok and tostring(unm_err):find("Unmatched ChatGPT result", 1, true) ~= nil,
			"chatsub unmatched result not rejected"
		)

		local no_item_ok, no_item_err = pcall(loop.provider.request, {
			model = "gpt-5.4",
			system = "sys",
			effort = "high",
			tools = {},
			steps = {
				{ type = "model_output", content = { { type = "text", text = "no chat_item" } } },
			},
		})
		assert(
			not no_item_ok and tostring(no_item_err):find("Missing ChatGPT history item", 1, true) ~= nil,
			"chatsub missing chat_item not rejected"
		)

		local bad_eff_ok, bad_eff_err = pcall(loop.provider.request, {
			model = "gpt-5.4",
			system = "sys",
			effort = "ultra",
			tools = {},
			steps = {},
		})
		assert(
			not bad_eff_ok and tostring(bad_eff_err):find("Unsupported ChatGPT effort", 1, true) ~= nil,
			"chatsub unsupported effort not rejected"
		)

		assert(not loop.provider.is_context_overflow(400, "other"), "chatsub overflow requires exact token")
		assert(not loop.provider.is_context_overflow(413, "context_length_exceeded"), "chatsub overflow requires 400")

		phase = "long_retry_after"
		local before_long = req_count
		local t_long = sim.now()
		local long_talk = loop.Conversation.new()
		long_talk:say("long retry after")
		local long_ok = pcall(loop.turn, system, long_talk)
		assert(not long_ok, "chatsub retry_after > 120 must fail immediately")
		assert(req_count == before_long + 1, "chatsub retry_after > 120 must not retry")
		assert(sim.now() - t_long < 0.2, "chatsub retry_after > 120 must not sleep")

		return {
			requests = req_count,
			faults = faults,
			overflow = overflow_count,
			retries = retry_count,
			virtual_secs = sim.now(),
		}
	end)

	if not ok then
		error(("providers_dst [chatsub] failed on seed=%d: %s\n%s"):format(seed, tostring(result), sim.dump(40)), 0)
	end
	return { hash = sim.hash(), info = result }
end

local function make_deepseek_reply(
	status: string,
	output_items: { any },
	input_tokens: number,
	cached_tokens: number,
	output_tokens: number,
	reasoning_tokens: number,
	incomplete_reason: string?
): string
	return real_json.encode({
		status = status,
		incomplete_details = if incomplete_reason then { reason = incomplete_reason } else nil,
		output = output_items,
		usage = {
			input_tokens = input_tokens,
			input_tokens_details = { cached_tokens = cached_tokens },
			output_tokens = output_tokens,
			output_tokens_details = { reasoning_tokens = reasoning_tokens },
		},
	})
end

local function run_deepseek_scenario(engine: any, sources: any, seed: number): ScenarioResult
	local req_count = 0
	local faults = 0
	local overflow_count = 0
	local retry_count = 0
	local tool_step = 0
	local effort_cases: { { requested: string, mapped: string } } = {
		{ requested = "minimal", mapped = "low" },
		{ requested = "low", mapped = "low" },
		{ requested = "max", mapped = "max" },
		{ requested = "ultra", mapped = "max" },
	}
	local chosen_effort = effort_cases[(seed % #effort_cases) + 1]
	local phase = "main"
	local injected_429 = false
	local injected_503 = false
	local injected_incomplete = false
	local overflow_done = false
	local compacted = false
	local raw_args_step1 = '{"code":   "write(\\"ds1.txt\\", string.rep(\\"d\\", 90)) return string.rep(\\"D\\", 480)"}'
	local saw_raw_args_rt = false
	local saw_reasoning_rt = false
	local saw_output_rt = false

	local sim = engine.new({
		seed = seed * 31 + 4,
		provider = "deepseek",
		model = "deepseek-reasoner",
		effort = chosen_effort.requested,
		sources = sources,
		on_post = function(_proc: any, endpoint: string, body: string, _opts: any, rng: any): { [string]: any }
			assert(endpoint == "session", "deepseek expected session endpoint")
			req_count += 1
			local decoded: any = real_json.decode(body)
			assert(type(decoded) == "table", "deepseek request must decode to table")
			assert(type(decoded.instructions) == "string" and #decoded.instructions > 0, "deepseek missing instructions")

			if phase == "content_filter" then
				faults += 1
				return {
					latency_ticks = 1,
					status = 200,
					text = make_deepseek_reply("incomplete", {}, 100, 0, 10, 0, "content_filter"),
				}
			elseif phase == "malformed" then
				faults += 1
				return { latency_ticks = 1, status = 200, text = "{broken-deepseek-json" }
			end

			for _, item in decoded.input or {} do
				if item.type == "reasoning" and type(item.content) == "table" and #item.content > 0 then
					saw_reasoning_rt = true
				elseif item.type == "function_call" and item.arguments == raw_args_step1 then
					saw_raw_args_rt = true
				elseif item.type == "function_call_output" and type(item.call_id) == "string" then
					saw_output_rt = true
				end
			end

			local last_item = decoded.input[#decoded.input]
			local is_compact = false
			if last_item and last_item.type == "message" and last_item.role == "user" and type(last_item.content) == "table" then
				local last_part = last_item.content[#last_item.content]
				if last_part and is_compact_text(last_part.text) then
					is_compact = true
				end
			end

			if is_compact then
				compacted = true
				assert(decoded.reasoning.effort == "low", "deepseek compact effort must map to low")
				return {
					latency_ticks = 1,
					status = 200,
					text = make_deepseek_reply("completed", {
						{
							type = "message",
							role = "assistant",
							content = { { type = "output_text", text = "## Task\n- ds summary\n## Done\n- ok" } },
						},
					}, 160, 80, 28, 6),
				}
			end

			assert(
				decoded.reasoning.effort == chosen_effort.mapped,
				("deepseek effort mapping mismatch: got %s expected %s"):format(
					tostring(decoded.reasoning.effort),
					chosen_effort.mapped
				)
			)

			if not injected_429 and tool_step == 1 then
				injected_429 = true
				faults += 1
				retry_count += 1
				return {
					latency_ticks = 1,
					status = 429,
					text = '{"error":{"code":"rate_limit","message":"too many requests"}}',
					retry_after = rng:int(2, 3),
				}
			end

			if not injected_503 and tool_step == 2 then
				injected_503 = true
				faults += 1
				retry_count += 1
				return {
					latency_ticks = 1,
					status = 503,
					text = '{"error":{"code":"overloaded","message":"try again shortly"}}',
				}
			end

			if not injected_incomplete and tool_step == 2 then
				injected_incomplete = true
				faults += 1
				return {
					latency_ticks = 1,
					status = 200,
					text = make_deepseek_reply("incomplete", {
						{
							type = "reasoning",
							content = { { type = "reasoning_text", text = "cut reasoning" } },
						},
						{
							type = "message",
							role = "assistant",
							content = { { type = "output_text", text = "partial before limit" } },
						},
						{
							type = "function_call",
							call_id = "ds-ignored-cut",
							name = "lua",
							arguments = '{"code":"write(\\"ds_cutoff.txt\\", \\"bad\\")"}',
						},
					}, 320, 120, 60, 20, "max_output_tokens"),
				}
			end

			if not overflow_done and tool_step >= 3 then
				overflow_done = true
				faults += 1
				overflow_count += 1
				local statuses = { 400, 413, 422 }
				local ov_status = statuses[(seed % 3) + 1]
				local payloads = {
					'{"error":{"code":"context_length_exceeded","message":"prompt is too long"}}',
					'{"error":{"code":"request_too_large","message":"exceeds the model token limit"}}',
					'{"error":{"code":"prompt_too_long","message":"maximum context reached"}}',
				}
				return {
					latency_ticks = 1,
					status = ov_status,
					text = payloads[(seed % 3) + 1],
				}
			end

			if tool_step >= 3 then
				return {
					latency_ticks = rng:int(1, 3),
					status = 200,
					text = make_deepseek_reply("completed", {
						{
							type = "reasoning",
							content = { { type = "reasoning_text", text = "done thinking" } },
						},
						{
							type = "message",
							role = "assistant",
							content = { { type = "output_text", text = "deepseek complete" } },
						},
					}, 450, 210, 85, 25),
				}
			end

			tool_step += 1
			local cid = ("ds-c-%d-%d"):format(seed, tool_step)
			local raw_args = if tool_step == 1
				then raw_args_step1
				else real_json.encode({
					code = ("write('ds%d.txt', string.rep('e', 80)) return string.rep('E', %d)"):format(
						tool_step,
						rng:int(440, 560)
					),
				})
			return {
				latency_ticks = rng:int(1, 3),
				status = 200,
				text = make_deepseek_reply("completed", {
					{
						type = "reasoning",
						content = { { type = "reasoning_text", text = "think " .. tostring(tool_step) } },
					},
					{
						type = "message",
						role = "assistant",
						content = { { type = "output_text", text = "ds step " .. tostring(tool_step) } },
					},
					{
						type = "function_call",
						call_id = cid,
						name = "lua",
						arguments = raw_args,
					},
				}, 600 + tool_step * 50, 250, 110, 35),
			}
		end,
	})

	local ok, result = sim.run(function()
		local loop = sim.load_loop()
		loop.compact_at = 500000
		loop.max_replies = 30
		local system = loop.system_prompt()
		local talk = loop.Conversation.new()
		talk:say("run deepseek provider dst")
		loop.turn(system, talk)

		engine.assert_conversation_valid(talk, seed, "deepseek_turn")
		assert(sim.vfs.stat("/sim/project/ds_cutoff.txt") == nil, "deepseek incomplete trailing call must be ignored")
		assert(saw_raw_args_rt, "deepseek raw_arguments did not round-trip verbatim")
		assert(saw_reasoning_rt, "deepseek reasoning did not round-trip")
		assert(saw_output_rt, "deepseek function_call_output not observed")
		assert(
			injected_429 and injected_503 and injected_incomplete and overflow_done and compacted,
			"deepseek fault paths missing"
		)

		local media_req = loop.provider.request({
			model = "deepseek-reasoner",
			system = "sys",
			tools = {},
			effort = "high",
			steps = {
				{
					type = "user_input",
					content = {
						{ type = "image", mime_type = "image/png", data = "QUFB" },
						{ type = "document", mime_type = "application/pdf", data = "QkJC" },
					},
				},
			},
		})
		assert(
			media_req.input[1].content[1].type == "input_image"
				and media_req.input[1].content[1].image_url == "data:image/png;base64,QUFB",
			"deepseek input_image encoding"
		)
		assert(
			media_req.input[1].content[2].type == "input_text"
				and media_req.input[1].content[2].text:find("DeepSeek cannot receive this inline document", 1, true) ~= nil,
			"deepseek inline document fallback"
		)

		local all_efforts: { { string } } = {
			{ "minimal", "low" },
			{ "low", "low" },
			{ "max", "max" },
			{ "ultra", "max" },
			{ "high", "high" },
			{ "medium", "high" },
		}
		for _, pair in all_efforts do
			local built = loop.provider.request({
				model = "deepseek-reasoner",
				system = "sys",
				steps = {},
				tools = {},
				effort = pair[1],
			})
			assert(
				built.reasoning.effort == pair[2],
				("deepseek effort %s mapped to %s instead of %s"):format(pair[1], tostring(built.reasoning.effort), pair[2])
			)
		end

		local parsed = loop.provider.reply(make_deepseek_reply("completed", {
			{
				type = "message",
				role = "assistant",
				content = { { type = "output_text", text = "ok" } },
			},
		}, 900, 350, 130, 40))
		assert(parsed.usage.total_input_tokens == 900, "deepseek input_tokens mismatch")
		assert(parsed.usage.total_cached_tokens == 350, "deepseek cached_tokens mismatch")
		assert(parsed.usage.total_output_tokens == 90, "deepseek output_tokens calculation mismatch")
		assert(parsed.usage.total_thought_tokens == 40, "deepseek thought_tokens mismatch")

		assert(
			loop.provider.http_error('{"error":{"code":"bad_param","message":"missing field"}}') == "bad_param: missing field",
			"deepseek http_error code+message formatting"
		)
		assert(
			loop.provider.http_error('{"error":{"code":"bad_param","message":"BAD_PARAM already noted"}}') == "BAD_PARAM already noted",
			"deepseek http_error avoids duplicating code"
		)
		assert(loop.provider.http_error('{"message":"plain failure"}') == "plain failure", "deepseek http_error message")
		assert(loop.provider.is_context_overflow(400, '{"error":{"code":"context_length_exceeded"}}'), "ds overflow 400")
		assert(loop.provider.is_context_overflow(413, '{"error":{"code":"request_too_large"}}'), "ds overflow 413")
		assert(loop.provider.is_context_overflow(422, '{"error":{"message":"token limit reached"}}'), "ds overflow 422")
		assert(not loop.provider.is_context_overflow(500, "context_length_exceeded"), "ds overflow ignores 500")

		local failed_ok, failed_err = pcall(loop.provider.reply, real_json.encode({
			status = "failed",
			error = { code = "err_99", message = "engine rejected" },
		}))
		assert(
			not failed_ok and tostring(failed_err):find("DeepSeek: err_99: engine rejected", 1, true) ~= nil,
			"deepseek failed status formatting: " .. tostring(failed_err)
		)

		phase = "content_filter"
		local before_cf = req_count
		local cf_talk = loop.Conversation.new()
		cf_talk:say("trigger content filter")
		local cf_ok, cf_err = pcall(loop.turn, system, cf_talk)
		assert(
			not cf_ok and tostring(cf_err):find("DeepSeek: response stopped by content filter", 1, true) ~= nil,
			"deepseek content_filter mismatch: " .. tostring(cf_err)
		)
		assert(req_count == before_cf + 1, "deepseek content_filter must not retry")

		phase = "malformed"
		local before_bad = req_count
		local bad_talk = loop.Conversation.new()
		bad_talk:say("trigger malformed json")
		local bad_ok, bad_err = pcall(loop.turn, system, bad_talk)
		assert(
			not bad_ok and tostring(bad_err):find("invalid DeepSeek response", 1, true) ~= nil,
			"deepseek malformed JSON mismatch: " .. tostring(bad_err)
		)
		assert(req_count == before_bad + 1, "deepseek malformed JSON must not retry")

		return {
			requests = req_count,
			faults = faults,
			overflow = overflow_count,
			retries = retry_count,
			virtual_secs = sim.now(),
		}
	end)

	if not ok then
		error(("providers_dst [deepseek] failed on seed=%d: %s\n%s"):format(seed, tostring(result), sim.dump(40)), 0)
	end
	return { hash = sim.hash(), info = result }
end

local function run_http_deepseek_scenario(engine: any, sources: any, seed: number): ScenarioResult
	local req_count = 0
	local faults = 0
	local retry_count = 0
	local queue: { { reply: { [string]: any }, expect_boundary: string? } } = {}
	local queue_idx = 0

	local function push_reply(reply: { [string]: any }, expect_boundary: string?)
		table.insert(queue, { reply = reply, expect_boundary = expect_boundary })
	end

	local function reset_queue()
		table.clear(queue)
		queue_idx = 0
	end

	local sim = engine.new({
		seed = seed * 31 + 5,
		provider = "gemini",
		model = "gemini-4-helium",
		quiet = false,
		sources = sources,
		on_post = function(_proc: any, _endpoint: string, _body: string, opts: any, _rng: any): { [string]: any }
			req_count += 1
			queue_idx += 1
			local item = queue[queue_idx]
			assert(item ~= nil, ("http_deepseek unexpected post #%d"):format(queue_idx))
			if item.expect_boundary ~= nil then
				assert(
					opts and opts.boundary == item.expect_boundary,
					"boundary option mismatch in host.post"
				)
			end
			return item.reply
		end,
	})

	local ok, result = sim.run(function()
		local loop = sim.load_loop()
		local http = loop.ext("_http")
		local ds = loop.ext("_deepseek")
		local rng = sim.rng

		assert(http.message('{"error":{"message":"nested boom"}}') == "nested boom", "_http.message nested")
		assert(http.message('{"error":"flat boom"}') == "flat boom", "_http.message flat")
		assert(http.message('{"message":"top boom"}') == "top boom", "_http.message top")
		local long_raw = string.rep("Z", 350)
		assert(#http.message(long_raw) == 300, "_http.message 300-char clip")

		local raw_rows = {
			{
				title = "Doc One",
				url = "https://example.test/1",
				highlights = { "line\n\tone", "two   three" },
				text = "body text here",
				publishedDate = "2026-12-29T10:00:00Z",
				author = "Alice",
			},
			{
				title = "Doc Two",
				url = "https://example.test/2",
				highlights = { "raw\tgap" },
				text = "ignored when not web",
				publishedDate = "",
				author = "",
			},
		}
		local web_sources = http.sources(raw_rows, true)
		assert(#web_sources == 2, "_http.sources web count")
		assert(web_sources[1].highlights[1] == "line one", "_http.sources web collapses whitespace")
		assert(web_sources[1].content == "body text here", "_http.sources web keeps content")
		assert(web_sources[2].author == nil and web_sources[2].date == nil, "_http.sources web drops empty meta")
		local formatted_web = http.format_sources(web_sources, 40)
		assert(formatted_web:find("1. Doc One (Alice, 2026-12-29)", 1, true) ~= nil, "_http.format_sources header")
		assert(formatted_web:find("content:\nbody text here", 1, true) ~= nil, "_http.format_sources content")

		local non_web = http.sources(raw_rows, false)
		assert(non_web[1].content == nil, "_http.sources non-web drops content")
		assert(non_web[2].highlights[1] == "raw\tgap", "_http.sources non-web keeps raw highlight")
		assert(non_web[2].author == "" and non_web[2].date == "", "_http.sources non-web keeps empty meta")

		reset_queue()
		local ra = rng:int(5, 11)
		faults += 1
		retry_count += 1
		push_reply({ status = 429, text = '{"error":{"message":"slow"}}', retry_after = ra, latency_ticks = 1 })
		push_reply({ status = 200, text = '{"ok":true,"n":1}', latency_ticks = 1 })
		local t0 = sim.now()
		local ans1 = http.call({
			endpoint = "test_ep",
			body = "{}",
			attempts = 3,
			timeout = 30,
			label = "test",
			what = "test call",
			sender = "Tester",
		})
		local dt1 = sim.now() - t0
		local exp1 = math.min(120, math.max(2 ^ 1, ra))
		assert(ans1.ok == true and ans1.n == 1, "_http.call 429 recovery value")
		assert(queue_idx == 2, "_http.call 429 attempt count")
		assert(dt1 >= exp1 and dt1 < exp1 + 0.5, ("_http.call 429 sleep %.3f ~= %d"):format(dt1, exp1))

		reset_queue()
		faults += 1
		retry_count += 1
		push_reply({ status = 429, text = '{"error":"cap"}', retry_after = 250, latency_ticks = 1 })
		push_reply({ status = 200, text = '{"capped":true}', latency_ticks = 1 })
		local t_cap = sim.now()
		local ans_cap = http.call({
			endpoint = "test_ep",
			body = "{}",
			attempts = 2,
			timeout = 30,
			label = "cap",
			what = "cap call",
			sender = "Tester",
		})
		local dt_cap = sim.now() - t_cap
		assert(ans_cap.capped == true, "_http.call 120s clamp value")
		assert(dt_cap >= 120 and dt_cap < 120.5, ("_http.call 120s clamp sleep %.3f"):format(dt_cap))

		reset_queue()
		local seq_faults: { { [string]: any } } = {
			{ status = 408, text = '{"error":"req timeout"}', latency_ticks = 1 },
			{ status = 500, text = '{"error":"internal"}', latency_ticks = 1 },
			{ status = 503, text = '{"error":"busy"}', latency_ticks = 1 },
			{ err = "connection timed out", latency_ticks = 1 },
		}
		local start_rot = rng:int(0, #seq_faults - 1)
		for k = 1, 4 do
			local idx = ((start_rot + k - 1) % #seq_faults) + 1
			faults += 1
			retry_count += 1
			push_reply(seq_faults[idx])
		end
		push_reply({ status = 200, text = '{"recovered":4}', latency_ticks = 1 })
		local t_seq = sim.now()
		local ans_seq = http.call({
			endpoint = "test_ep",
			body = "{}",
			attempts = 5,
			timeout = 30,
			label = "seq",
			what = "seq call",
			sender = "Tester",
		})
		local dt_seq = sim.now() - t_seq
		local exp_seq = (2 ^ 1) + (2 ^ 2) + (2 ^ 3) + (2 ^ 4)
		assert(ans_seq.recovered == 4 and queue_idx == 5, "_http.call 4-fault recovery")
		assert(dt_seq >= exp_seq and dt_seq < exp_seq + 0.5, ("_http.call backoff sum %.3f ~= %d"):format(dt_seq, exp_seq))

		reset_queue()
		faults += 1
		retry_count += 1
		push_reply({ hang = true, latency_ticks = 1 })
		push_reply({ status = 200, text = '{"after_hang":true}', latency_ticks = 1 })
		local t_hang = sim.now()
		local ans_hang = http.call({
			endpoint = "test_ep",
			body = "{}",
			attempts = 2,
			timeout = 5,
			label = "hang",
			what = "hang call",
			sender = "Tester",
		})
		local dt_hang = sim.now() - t_hang
		assert(ans_hang.after_hang == true and queue_idx == 2, "_http.call hang recovery")
		assert(dt_hang >= 7.0 and dt_hang < 7.5, ("_http.call hang+backoff %.3f"):format(dt_hang))

		local non_retry_codes = { 400, 401, 403, 404 }
		for _, code in non_retry_codes do
			reset_queue()
			faults += 1
			push_reply({
				status = code,
				text = ('{"error":{"message":"denied %d"}}'):format(code),
				latency_ticks = 1,
			})
			local t_nr = sim.now()
			local nr_ok, nr_err = pcall(http.call, {
				endpoint = "test_ep",
				body = "{}",
				attempts = 4,
				timeout = 30,
				label = "nr",
				what = "nr call",
				sender = "Tester",
			})
			assert(not nr_ok, ("_http.call %d must fail"):format(code))
			assert(queue_idx == 1, ("_http.call %d must not retry"):format(code))
			assert(sim.now() - t_nr < 0.2, ("_http.call %d must not sleep"):format(code))
			assert(
				tostring(nr_err):find(("nr call failed (%d): denied %d"):format(code, code), 1, true) ~= nil,
				"_http.call non-retryable message: " .. tostring(nr_err)
			)
		end

		for _, bad_body in { "<html>oops</html>", "12345" } do
			reset_queue()
			faults += 1
			push_reply({ status = 200, text = bad_body, latency_ticks = 1 })
			local nj_ok, nj_err = pcall(http.call, {
				endpoint = "test_ep",
				body = "{}",
				attempts = 3,
				timeout = 30,
				label = "badjson",
				what = "badjson call",
				sender = "RemoteAPI",
			})
			assert(not nj_ok and queue_idx == 1, "_http.call non-JSON 200 must fail on attempt 1")
			assert(
				tostring(nj_err):find("badjson: RemoteAPI sent an answer that is not JSON:", 1, true) ~= nil,
				"_http.call non-JSON error mismatch: " .. tostring(nj_err)
			)
		end

		reset_queue()
		faults += 2
		retry_count += 2
		push_reply({ status = 503, text = '{"error":"busy 1"}', latency_ticks = 1 })
		push_reply({ status = 429, text = '{"error":"busy 2"}', retry_after = 3, latency_ticks = 1 })
		push_reply({ status = 200, text = '{"results":["s1"]}', latency_ticks = 1 })
		local ds_s = ds.post("ds_search", '{"q":"luau"}')
		assert(queue_idx == 3 and ds_s.results[1] == "s1", "_deepseek.post ds_search 3-attempt recovery")

		reset_queue()
		faults += 3
		retry_count += 2
		push_reply({ status = 500, text = '{"error":"e1"}', latency_ticks = 1 })
		push_reply({ status = 503, text = '{"error":"e2"}', latency_ticks = 1 })
		push_reply({ status = 408, text = '{"error":"e3"}', latency_ticks = 1 })
		local ds_ex_ok, ds_ex_err = pcall(ds.post, "ds_search", '{"q":"fail"}')
		assert(not ds_ex_ok and queue_idx == 3, "_deepseek.post ds_search stops at 3 attempts")
		assert(tostring(ds_ex_err):find("ds_search failed (408): e3", 1, true) ~= nil, "_deepseek.post exhaustion msg")

		reset_queue()
		faults += 2
		retry_count += 2
		push_reply({ status = 408, text = '{"error":"t1"}', latency_ticks = 1 })
		push_reply({ err = "reset by peer", latency_ticks = 1 })
		push_reply({ status = 200, text = '{"url":"https://example.test"}', latency_ticks = 1 })
		local ds_f = ds.post("ds_fetch", '{"url":"https://example.test"}')
		assert(queue_idx == 3 and ds_f.url == "https://example.test", "_deepseek.post ds_fetch 3-attempt recovery")

		reset_queue()
		faults += 1
		push_reply({ status = 503, text = '{"error":"upload busy"}', latency_ticks = 1 })
		local t_up = sim.now()
		local up_ok, up_err = pcall(ds.post, "ds_upload", "body", "===dst-bound===")
		assert(not up_ok and queue_idx == 1, "_deepseek.post other endpoint must use 1 attempt")
		assert(sim.now() - t_up < 0.2, "_deepseek.post other endpoint must not sleep")
		assert(tostring(up_err):find("ds_upload failed (503): upload busy", 1, true) ~= nil, "_deepseek.post other msg")

		reset_queue()
		push_reply({ status = 200, text = '{"file_id":"f-1"}', latency_ticks = 1 }, "===dst-bound===")
		local up_res = ds.post("ds_upload", "multipart", "===dst-bound===")
		assert(up_res.file_id == "f-1" and queue_idx == 1, "_deepseek.post boundary passthrough")

		local exact_kib = string.rep("k", 1024)
		assert(sim.vfs.write("/sim/project/ds_ok.bin", exact_kib, true))
		assert(sim.vfs.write("/sim/project/ds_big.bin", exact_kib .. "x", true))
		assert(sim.vfs.write("/sim/project/ds_empty.bin", "", true))

		assert(ds.file("ds_ok.bin", 1 / 1024) == exact_kib, "_deepseek.file exact upper bound")
		assert(ds.file("ds_ok.bin", 1) == exact_kib, "_deepseek.file within 1 MiB")

		local big_ok, big_err = pcall(ds.file, "ds_big.bin", 1 / 1024)
		assert(
			not big_ok and tostring(big_err):find("DeepSeek file exceeds", 1, true) ~= nil,
			"_deepseek.file oversized rejection: " .. tostring(big_err)
		)

		local emp_ok, emp_err = pcall(ds.file, "ds_empty.bin", 1)
		assert(
			not emp_ok and tostring(emp_err):find("invalid DeepSeek file size", 1, true) ~= nil,
			"_deepseek.file empty rejection: " .. tostring(emp_err)
		)

		local miss_ok = pcall(ds.file, "ds_missing.bin", 1)
		assert(not miss_ok, "_deepseek.file missing rejection")

		return {
			requests = req_count,
			faults = faults,
			overflow = 0,
			retries = retry_count,
			virtual_secs = sim.now(),
		}
	end)

	if not ok then
		error(("providers_dst [http_deepseek] failed on seed=%d: %s\n%s"):format(seed, tostring(result), sim.dump(40)), 0)
	end
	return { hash = sim.hash(), info = result }
end

local function fireworks_reply_json(
	status: string,
	output: { any },
	inp: number,
	cached: number,
	out: number,
	reasoning: number
): string
	return real_json.encode({
		status = status,
		output = output,
		usage = {
			input_tokens = inp,
			input_tokens_details = { cached_tokens = cached },
			output_tokens = out + reasoning,
			output_tokens_details = { reasoning_tokens = reasoning },
		},
	})
end

local function make_fireworks_mock(
	state: { req: number, step: number, overflow_done: boolean, saw_replay: boolean, saw_no_tools: boolean, faults: number, retries: number },
	expected_effort: string,
	effort_map: string
): (any, string, string, any, any) -> { [string]: any }
	return function(_proc: any, _endpoint: string, body: string, _opts: any, _rng: any): { [string]: any }
		local decoded: any = real_json.decode(body)
		state.req += 1
		assert(decoded.store == false, "fireworks store must be false")
		if decoded.tools == nil then
			state.saw_no_tools = true
			assert(decoded.model == "accounts/fireworks/models/kimi-k3p2-flash", "fireworks full model path mismatch")
			assert(decoded.reasoning.effort == "low", "fireworks reviewer effort mismatch")
			return {
				latency_ticks = 1,
				status = 200,
				text = fireworks_reply_json("completed", {
					{ type = "message", role = "assistant", content = { { type = "output_text", text = "ALLOW" } } },
				}, 40, 10, 5, 2),
			}
		end
		assert(decoded.model == "accounts/fireworks/routers/kimi-k3p2-flash", "fireworks router prefix mismatch")
		assert(decoded.reasoning.effort == effort_map,
			("fireworks effort mismatch for %s: got %s"):format(expected_effort, tostring(decoded.reasoning.effort)))
		if not state.overflow_done and state.step >= 3 then
			state.overflow_done = true
			state.faults += 1
			return { latency_ticks = 1, status = 400, text = '{"error":{"code":"context_length_exceeded","message":"too many tokens"}}' }
		end
		state.step += 1
		if state.step <= 3 then
			return {
				latency_ticks = 1,
				status = 200,
				text = fireworks_reply_json("completed", {
					{
						type = "reasoning",
						summary = { { type = "summary_text", text = "sum" .. tostring(state.step) } },
						content = { { type = "reasoning_text", text = "think" .. tostring(state.step) } },
					},
					{
						type = "function_call",
						call_id = "fw-c" .. tostring(state.step),
						name = "lua",
						arguments = ('{"code":"return string.rep(\'x\', %d)"}'):format(if state.step == 1 then 400 else 10),
					},
				}, 100, 20, 15, 8),
			}
		end
		local has_reason = false
		local has_call = false
		local has_out = false
		for _, item in decoded.input or {} do
			if item.type == "reasoning" and type(item.summary) == "table" and #item.summary == 1 then
				has_reason = true
			elseif item.type == "function_call" then
				has_call = true
			elseif item.type == "function_call_output" then
				has_out = true
			end
		end
		state.saw_replay = has_reason and has_call and has_out
		return {
			latency_ticks = 1,
			status = 200,
			text = fireworks_reply_json("completed", {
				{ type = "message", role = "assistant", content = { { type = "output_text", text = "42" } } },
			}, 120, 50, 10, 4),
		}
	end
end

local function run_fireworks_scenario(engine: any, sources: any, seed: number): ScenarioResult
	local effort_choices = { "low", "medium", "high", "xhigh" }
	local expected_effort = effort_choices[(seed % #effort_choices) + 1]
	local effort_map = if expected_effort == "xhigh" then "high" else expected_effort
	local state = {
		req = 0,
		step = 0,
		overflow_done = false,
		saw_replay = false,
		saw_no_tools = false,
		faults = 0,
		retries = 0,
	}
	local sim = engine.new({
		seed = seed,
		provider = "fireworks",
		model = "kimi-k3p2-flash",
		effort = expected_effort,
		sources = sources,
		on_post = make_fireworks_mock(state, expected_effort, effort_map),
	})
	sim.vfs.ensure_dir("/sim/project/.hx")
	local ok, result = sim.run(function()
		local loop = sim.load_loop()
		loop.context_mode = "edit"
		local talk = loop.Conversation.new()
		talk:say("compute")
		loop.turn(loop.system_prompt(), talk)
		engine.assert_conversation_valid(talk, seed, "fireworks_main")
		assert(state.saw_replay, ("seed=%d: fireworks reasoning/call replay missing"):format(seed))
		assert(state.overflow_done, ("seed=%d: fireworks overflow not tested"):format(seed))
		local child = loop.child({ on_output = function() end })
		child.tools = {}
		local ctalk = child.Conversation.new()
		ctalk:say("check")
		local creply = child.request("reviewer", ctalk.steps, "accounts/fireworks/models/kimi-k3p2-flash", "low")
		assert(state.saw_no_tools, ("seed=%d: fireworks tools not omitted when empty"):format(seed))
		assert(creply.steps[1].content[1].text == "ALLOW", ("seed=%d: fireworks reviewer reply mismatch"):format(seed))
		assert(creply.usage.total_input_tokens == 40, ("seed=%d: fireworks input usage mismatch"):format(seed))
		assert(creply.usage.total_cached_tokens == 10, ("seed=%d: fireworks cached usage mismatch"):format(seed))
		assert(creply.usage.total_output_tokens == 5, ("seed=%d: fireworks output usage mismatch"):format(seed))
		assert(creply.usage.total_thought_tokens == 2, ("seed=%d: fireworks thought usage mismatch"):format(seed))
		return {
			requests = state.req,
			faults = state.faults,
			overflow = if state.overflow_done then 1 else 0,
			retries = state.retries,
			virtual_secs = sim.now(),
		}
	end)
	if not ok then
		error(("providers_dst [fireworks] failed on seed=%d: %s\n%s"):format(seed, tostring(result), sim.dump(40)), 0)
	end
	return { hash = sim.hash(), info = result }
end

function M.run(engine: any, sources: any, seeds: { number }): {
	passed: number,
	total_requests: number,
	total_faults: number,
	total_virtual_secs: number,
}
	local passed = 0
	local total_requests = 0
	local total_faults = 0
	local total_virtual_secs = 0
	local gemini_ok = 0
	local vertex_ok = 0
	local chatsub_ok = 0
	local deepseek_ok = 0
	local fireworks_ok = 0
	local overflow_total = 0
	local retry_total = 0
	local http_faults_total = 0

	for i = 1, #seeds do
		local seed = seeds[i]
		local g1 = run_gemini_scenario(engine, sources, seed)
		local v1 = run_vertex_scenario(engine, sources, seed)
		local c1 = run_chatsub_scenario(engine, sources, seed)
		local d1 = run_deepseek_scenario(engine, sources, seed)
		local f1 = run_fireworks_scenario(engine, sources, seed)
		local h1 = run_http_deepseek_scenario(engine, sources, seed)

		if i <= 3 then
			local g2 = run_gemini_scenario(engine, sources, seed)
			local v2 = run_vertex_scenario(engine, sources, seed)
			local c2 = run_chatsub_scenario(engine, sources, seed)
			local d2 = run_deepseek_scenario(engine, sources, seed)
			local f2 = run_fireworks_scenario(engine, sources, seed)
			local h2 = run_http_deepseek_scenario(engine, sources, seed)
			if g1.hash ~= g2.hash then
				error(("providers_dst gemini nondeterministic replay on seed=%d: %s ~= %s"):format(seed, g1.hash, g2.hash), 0)
			end
			if v1.hash ~= v2.hash then
				error(("providers_dst vertex nondeterministic replay on seed=%d: %s ~= %s"):format(seed, v1.hash, v2.hash), 0)
			end
			if c1.hash ~= c2.hash then
				error(("providers_dst chatsub nondeterministic replay on seed=%d: %s ~= %s"):format(seed, c1.hash, c2.hash), 0)
			end
			if d1.hash ~= d2.hash then
				error(("providers_dst deepseek nondeterministic replay on seed=%d: %s ~= %s"):format(seed, d1.hash, d2.hash), 0)
			end
			if f1.hash ~= f2.hash then
				error(("providers_dst fireworks nondeterministic replay on seed=%d: %s ~= %s"):format(seed, f1.hash, f2.hash), 0)
			end
			if h1.hash ~= h2.hash then
				error(("providers_dst http_deepseek nondeterministic replay on seed=%d: %s ~= %s"):format(seed, h1.hash, h2.hash), 0)
			end
		end

		passed += 1
		gemini_ok += 1
		vertex_ok += 1
		chatsub_ok += 1
		deepseek_ok += 1
		fireworks_ok += 1
		total_requests += g1.info.requests + v1.info.requests + c1.info.requests + d1.info.requests + f1.info.requests + h1.info.requests
		total_faults += g1.info.faults + v1.info.faults + c1.info.faults + d1.info.faults + f1.info.faults + h1.info.faults
		total_virtual_secs += g1.info.virtual_secs
			+ v1.info.virtual_secs
			+ c1.info.virtual_secs
			+ d1.info.virtual_secs
			+ f1.info.virtual_secs
			+ h1.info.virtual_secs
		overflow_total += g1.info.overflow + v1.info.overflow + c1.info.overflow + d1.info.overflow + f1.info.overflow
		retry_total += g1.info.retries + v1.info.retries + c1.info.retries + d1.info.retries + f1.info.retries + h1.info.retries
		http_faults_total += h1.info.faults
	end

	if #seeds >= 10 then
		assert(gemini_ok == #seeds, "providers_dst: gemini did not succeed across all seeds")
		assert(vertex_ok == #seeds, "providers_dst: vertex did not succeed across all seeds")
		assert(chatsub_ok == #seeds, "providers_dst: chatsub did not succeed across all seeds")
		assert(deepseek_ok == #seeds, "providers_dst: deepseek did not succeed across all seeds")
		assert(fireworks_ok == #seeds, "providers_dst: fireworks did not succeed across all seeds")
		assert(overflow_total >= #seeds * 5, "providers_dst: overflow recovery did not trigger across providers")
		assert(retry_total > 0, "providers_dst: retry backoff did not trigger")
		assert(http_faults_total > 0, "providers_dst: _http/_deepseek fault paths did not trigger")
	end

	return {
		passed = passed,
		total_requests = total_requests,
		total_faults = total_faults,
		total_virtual_secs = total_virtual_secs,
	}
end

return M
