--!strict

local real_json = json

local M = {}

local function make_text_reply(text: string, input_tokens: number, output_tokens: number, status: string?): string
	return real_json.encode({
		status = status or "completed",
		steps = {
			{ type = "model_output", content = { { type = "text", text = text } } },
		},
		usage = {
			total_input_tokens = input_tokens,
			total_cached_tokens = math.floor(input_tokens * 0.5),
			total_output_tokens = output_tokens,
		},
	})
end

local function make_call_reply(
	call_id: string,
	code: string,
	input_tokens: number,
	output_tokens: number,
	status: string?,
	thought_text: string?
): string
	local steps: { any } = {}
	if thought_text then
		table.insert(steps, { type = "thought", content = { { type = "text", text = thought_text } } })
	end
	table.insert(steps, {
		type = "function_call",
		id = call_id,
		name = "lua",
		arguments = { code = code },
	})
	return real_json.encode({
		status = status or "requires_action",
		steps = steps,
		usage = {
			total_input_tokens = input_tokens,
			total_cached_tokens = math.floor(input_tokens * 0.6),
			total_output_tokens = output_tokens,
		},
	})
end

local function assert_conversation_valid(talk: any, seed: number, label: string)
	local problem = talk:problem()
	if problem ~= nil then
		error(("seed=%d [%s]: invalid conversation: %s"):format(seed, label, tostring(problem)), 0)
	end
	local open_calls: { [string]: boolean } = {}
	for i, step in talk.steps do
		if step.type == "function_call" then
			assert(type(step.id) == "string" and step.id ~= "", ("seed=%d [%s]: missing call id at %d"):format(seed, label, i))
			open_calls[step.id] = true
		elseif step.type == "function_result" then
			assert(type(step.call_id) == "string" and open_calls[step.call_id],
				("seed=%d [%s]: unmatched result %s at %d"):format(seed, label, tostring(step.call_id), i))
			open_calls[step.call_id] = nil
		end
	end
	for id in open_calls do
		error(("seed=%d [%s]: unanswered tool call %s"):format(seed, label, id), 0)
	end
end

local function run_turn_fault_scenario(engine: any, sources: any, seed: number)
	local req_count = 0
	local faults_injected = 0
	local tool_step = 0
	local total_tool_steps = 6 + (seed % 5)
	local baseline_body_bytes: number? = nil
	local overflow_triggered = false
	local staged_rollback_seen = false
	local continuation_pending: { code: string, id: string }? = nil
	local transient_streak = 0

	local sim = engine.new({
		seed = seed,
		sources = sources,
		on_post = function(_proc: any, _endpoint: string, body: string, _opts: any, rng: any): { [string]: any }
			req_count += 1
			if baseline_body_bytes == nil then
				baseline_body_bytes = #body
			end
			local decoded: any = real_json.decode(body)
			local input_steps = if type(decoded) == "table" and type(decoded.input) == "table" then decoded.input else {}
			local is_compact = false
			if #input_steps > 0 then
				local last = input_steps[#input_steps]
				if last.type == "user_input" and type(last.content) == "table" and #last.content > 0 then
					local txt = tostring(last.content[1].text or "")
					if txt:find("about to be replaced by a summary", 1, true) then
						is_compact = true
					end
				end
			end

			if decoded.continuation_token and continuation_pending then
				local pending = continuation_pending
				continuation_pending = nil
				return {
					latency_ticks = rng:int(1, 5),
					status = 200,
					text = make_call_reply(pending.id, pending.code, math.floor(#body / 3), 60, "requires_action"),
				}
			end

			if not is_compact and transient_streak < 3 and rng:chance(0.28) then
				transient_streak += 1
				faults_injected += 1
				local kind = rng:int(1, 5)
				if kind == 1 then
					return { latency_ticks = rng:int(1, 4), status = 429, text = '{"error":{"message":"rate limited"}}', retry_after = rng:int(1, 3) }
				elseif kind == 2 then
					return { latency_ticks = rng:int(1, 4), status = 503, text = '{"error":{"message":"backend busy"}}' }
				elseif kind == 3 then
					return { latency_ticks = rng:int(1, 4), status = 408, text = '{"error":{"message":"request timeout"}}' }
				elseif kind == 4 then
					return { latency_ticks = rng:int(1, 3), err = "connection reset by peer" }
				else
					return { latency_ticks = rng:int(1, 3), status = 200, text = real_json.encode({ status = "completed", steps = {} }) }
				end
			end
			transient_streak = 0

			if is_compact then
				return {
					latency_ticks = rng:int(1, 4),
					status = 200,
					text = make_text_reply("## Task\n- dst summary\n## Done\n- compacted cleanly", 200, 40),
				}
			end

			if tool_step >= 3 and #body > (baseline_body_bytes :: number) + 800 and not overflow_triggered and rng:chance(0.75) then
				overflow_triggered = true
				faults_injected += 1
				return {
					latency_ticks = rng:int(1, 4),
					status = 400,
					text = '{"error":{"message":"input token count exceeds maximum context length"}}',
				}
			end

			local est_tokens = math.floor(#body / 2)
			if tool_step >= total_tool_steps then
				return {
					latency_ticks = rng:int(1, 4),
					status = 200,
					text = make_text_reply("final answer after " .. tostring(tool_step) .. " steps", est_tokens, 35),
				}
			end

			tool_step += 1
			local cid = ("c-%d-%d"):format(seed, tool_step)
			local action = rng:int(1, 5)
			local code: string
			if action == 1 then
				code = ("write('f%d.txt', string.rep('x', %d)) return string.rep('A', %d)"):format(
					tool_step, rng:int(80, 240), rng:int(350, 900))
			elseif action == 2 then
				code = [[
local turns = ctx.list()
for _, t in turns do
	for _, r in t.results do
		if r.bytes > 120 then
			ctx.replace(r.id, "short")
			return "replaced " .. tostring(r.id)
		end
	end
end
return "nothing bulky"
]]
			elseif action == 3 then
				staged_rollback_seen = true
				code = [[
local turns = ctx.list()
for _, t in turns do
	for _, r in t.results do
		if r.bytes > 120 then
			ctx.replace(r.id, "tiny")
			error("deliberate rollback failure", 0)
		end
	end
end
return "no candidate"
]]
			elseif action == 4 then
				code = [[
local turns = ctx.list()
if #turns >= 3 then
	ctx.collapse(turns[1].id, turns[2].id, "collapsed early turns")
	return "collapsed"
end
return "too few turns"
]]
			else
				code = ("read('f1.txt') return string.rep('B', %d)"):format(rng:int(200, 600))
			end

			if rng:chance(0.22) then
				faults_injected += 1
				return {
					latency_ticks = rng:int(1, 4),
					status = 200,
					text = make_call_reply(cid, "write('should_not_run.txt', 'bad')", est_tokens, 40, "incomplete"),
				}
			end

			if rng:chance(0.22) then
				continuation_pending = { id = cid, code = code }
				return {
					latency_ticks = rng:int(1, 4),
					status = 200,
					text = real_json.encode({
						status = "requires_continuation",
						continuation_token = "tok-" .. cid,
						steps = {
							{ type = "model_output", content = { { type = "text", text = "continuing " } } },
						},
						usage = { total_input_tokens = est_tokens, total_output_tokens = 15 },
					}),
				}
			end

			return {
				latency_ticks = rng:int(1, 4),
				status = 200,
				text = make_call_reply(cid, code, est_tokens, 50, "requires_action"),
			}
		end,
	})

	sim.vfs.ensure_dir("/sim/project/.hx")
	sim.vfs.write("/sim/project/f1.txt", "initial content\n", true)

	local ok, result = sim.run(function()
		local loop = sim.load_loop()
		loop.compact_at = 900 + (seed % 3) * 300
		loop.compact_nudges = 2
		loop.context_mode = "edit"
		loop.max_replies = 80
		local system = loop.system_prompt()
		local talk = loop.Conversation.new()
		talk:say("run deterministic turn and context stress")
		loop.turn(system, talk)

		assert_conversation_valid(talk, seed, "after_turn")
		assert(sim.vfs.stat("/sim/project/should_not_run.txt") == nil,
			("seed=%d: cut-off tool call executed"):format(seed))
		assert(talk.prefix.requests >= 1, ("seed=%d: prefix stats empty"):format(seed))
		assert(talk.prefix.reused_bytes <= talk.prefix.total_bytes,
			("seed=%d: reused_bytes exceeded total_bytes"):format(seed))

		local log_file = "/sim/project/.hx/log/dst-durable.json"
		local saved = real_json.encode({ system = system, steps = talk.steps })
		assert(sim.vfs.write(log_file, saved, true))
		assert(sim.vfs.write(log_file, '{"corrupt":', false))
		sim.vfs.crash()

		local resumed = loop.Conversation.new()
		loop.resumed(resumed, ".hx/log/dst-durable.json")
		assert_conversation_valid(resumed, seed, "after_crash_resume")
		assert(#resumed.steps == #talk.steps, ("seed=%d: crash lost durable steps"):format(seed))

		local open_log = "/sim/project/.hx/log/dst-open-call.json"
		local open_steps = table.clone(talk.steps)
		table.insert(open_steps, {
			type = "function_call",
			id = "unanswered-crash-call",
			name = "lua",
			arguments = { code = "return 1" },
		})
		assert(sim.vfs.write(open_log, real_json.encode({ system = system, steps = open_steps }), true))
		local recovered = loop.Conversation.new()
		loop.resumed(recovered, ".hx/log/dst-open-call.json")
		assert_conversation_valid(recovered, seed, "after_abandon_resume")
		assert(recovered:state() == "ready", ("seed=%d: recovered conversation not ready"):format(seed))

		return {
			requests = req_count,
			faults = faults_injected,
			overflow = overflow_triggered,
			rollback = staged_rollback_seen,
			virtual_secs = sim.now(),
		}
	end)

	if not ok then
		error(("turn_context_dst failed on seed=%d: %s\n%s"):format(seed, tostring(result), sim.dump(40)), 0)
	end
	return { hash = sim.hash(), info = result }
end

function M.run(engine: any, sources: any, seeds: { number }): { passed: number, total_faults: number, total_virtual_secs: number }
	local passed = 0
	local total_faults = 0
	local total_virtual_secs = 0
	for i, seed in seeds do
		local first = run_turn_fault_scenario(engine, sources, seed)
		if i <= 3 then
			local replay = run_turn_fault_scenario(engine, sources, seed)
			if first.hash ~= replay.hash then
				error(("turn_context_dst nondeterministic replay on seed=%d: %s ~= %s"):format(
					seed, first.hash, replay.hash), 0)
			end
		end
		passed += 1
		total_faults += first.info.faults
		total_virtual_secs += first.info.virtual_secs
	end
	return {
		passed = passed,
		total_faults = total_faults,
		total_virtual_secs = total_virtual_secs,
	}
end

return M
