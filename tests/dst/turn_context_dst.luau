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

		engine.assert_conversation_valid(talk, seed, "after_turn")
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
		engine.assert_conversation_valid(resumed, seed, "after_crash_resume")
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
		engine.assert_conversation_valid(recovered, seed, "after_abandon_resume")
		assert(recovered:state() == "ready", ("seed=%d: recovered conversation not ready"):format(seed))

		local bad_skill_ok, bad_skill_err = pcall(loop.skill, "no-such-skill")
		assert(not bad_skill_ok and tostring(bad_skill_err):find("No skill is named", 1, true) ~= nil,
			("seed=%d: missing skill did not fail loudly"):format(seed))

		local corrupt_log = "/sim/project/.hx/log/dst-corrupt.json"
		assert(sim.vfs.write(corrupt_log, '{"corrupt":', true))
		local bad_resume_ok, bad_resume_err = pcall(loop.resumed, loop.Conversation.new(), ".hx/log/dst-corrupt.json")
		assert(not bad_resume_ok and tostring(bad_resume_err):find("is not a conversation hx saved:", 1, true) ~= nil,
			("seed=%d: corrupt resume log did not include decode error"):format(seed))
		sim.vfs.remove(corrupt_log)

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

local function has_result_substring(input_steps: { any }, needle: string): boolean
	for _, st in input_steps do
		if st.type == "function_result" and type(st.result) == "table" then
			for _, p in st.result do
				if type(p) == "table" and type(p.text) == "string" and p.text:find(needle, 1, true) then
					return true
				end
			end
		end
	end
	return false
end

local function last_result_text_of(input_steps: { any }): string
	for i = #input_steps, 1, -1 do
		local st = input_steps[i]
		if st.type == "function_result" and type(st.result) == "table" and #st.result > 0 then
			return tostring(st.result[1].text or "")
		end
	end
	return ""
end

local function run_guards_scenario(engine: any, sources: any, seed: number): string
	local phase = "stateful"
	local step = 0
	local saw_wrap_up = false
	local saw_final = false
	local saw_skip = false
	local recovered_val = ""
	local wrap_up_early = false

	local sim = engine.new({
		seed = seed,
		sources = sources,
		on_post = function(_proc: any, _endpoint: string, body: string, _opts: any, _rng: any): { [string]: any }
			local decoded: any = real_json.decode(body)
			local input_steps = if type(decoded) == "table" and type(decoded.input) == "table" then decoded.input else {}
			step += 1
			if phase == "stateful" then
				if step <= 4 then
					return {
						latency_ticks = 1,
						status = 200,
						text = make_call_reply(("st-%d"):format(step), "sc = (sc or 0) + 1 return sc", 80, 20),
					}
				end
				return { latency_ticks = 1, status = 200, text = make_text_reply("stateful ok", 80, 10) }
			elseif phase == "skip_recover" then
				if step <= 3 then
					return {
						latency_ticks = 1,
						status = 200,
						text = make_call_reply(("sk-%d"):format(step), "fc = (fc or 0) + 1 error('boom', 0)", 80, 20),
					}
				elseif step == 4 then
					if last_result_text_of(input_steps):find("call skipped", 1, true) then
						saw_skip = true
					end
					return {
						latency_ticks = 1,
						status = 200,
						text = make_call_reply("sk-4", "return fc", 80, 20),
					}
				end
				recovered_val = last_result_text_of(input_steps)
				return { latency_ticks = 1, status = 200, text = make_text_reply("recovered", 80, 10) }
			elseif phase == "abort" then
				return {
					latency_ticks = 1,
					status = 200,
					text = make_call_reply(("ab-%d"):format(step), "return 'same'", 80, 20),
				}
			else
				if step <= 4 and (has_result_substring(input_steps, "[budget wrap-up:")
					or has_result_substring(input_steps, "[budget final:")) then
					wrap_up_early = true
				end
				if has_result_substring(input_steps, "[budget wrap-up:") then
					saw_wrap_up = true
				end
				if has_result_substring(input_steps, "[budget final:") then
					saw_final = true
				end
				if step <= 6 then
					return {
						latency_ticks = 1,
						status = 200,
						text = make_call_reply(("wu-%d"):format(step), ("return %d"):format(step), 80, 20),
					}
				end
				return { latency_ticks = 1, status = 200, text = make_text_reply("wrapped up", 80, 10) }
			end
		end,
	})

	sim.vfs.ensure_dir("/sim/project/.hx")
	local ok, err = sim.run(function()
		local loop = sim.load_loop()
		loop.repeat_call_limit = 3
		loop.budget_wrap_up = 0.7
		loop.context_mode = "off"
		local system = loop.system_prompt()

		phase, step = "stateful", 0
		local t1 = loop.Conversation.new()
		t1:say("stateful")
		loop.turn(system, t1)
		engine.assert_conversation_valid(t1, seed, "guards_stateful")

		phase, step = "skip_recover", 0
		local t2 = loop.Conversation.new()
		t2:say("skip_recover")
		loop.turn(system, t2)
		engine.assert_conversation_valid(t2, seed, "guards_skip_recover")
		assert(saw_skip, ("seed=%d: 3rd identical failing call was not skipped"):format(seed))
		assert(recovered_val == "2", ("seed=%d: expected fc=2 after skip, got %q"):format(seed, recovered_val))

		phase, step = "abort", 0
		local t3 = loop.Conversation.new()
		t3:say("abort")
		local ab_ok, ab_err = pcall(loop.turn, system, t3)
		assert(not ab_ok and tostring(ab_err):find("repeated identical lua call 4 times", 1, true) ~= nil,
			("seed=%d: expected repeat abort, got ok=%s err=%s"):format(seed, tostring(ab_ok), tostring(ab_err)))
		engine.assert_conversation_valid(t3, seed, "guards_abort")

		phase, step = "wrap_up", 0
		loop.max_replies = 7
		local t4 = loop.Conversation.new()
		t4:say("wrap_up")
		loop.turn(system, t4)
		engine.assert_conversation_valid(t4, seed, "guards_wrap_up")
		assert(not wrap_up_early, ("seed=%d: budget wrap-up fired too early"):format(seed))
		assert(saw_wrap_up, ("seed=%d: lead did not see [budget wrap-up:]"):format(seed))
		assert(saw_final, ("seed=%d: lead did not see [budget final:]"):format(seed))
	end)
	if not ok then
		error(("turn_context_dst guards failed on seed=%d: %s\n%s"):format(seed, tostring(err), sim.dump(30)), 0)
	end
	return sim.hash()
end

local function assert_check_tool_validation(loop: any, seed: number)
	loop.set_hooks("bad_empty", {
		check_tool = function(): any
			return ""
		end,
	})
	local empty_ok, empty_err = pcall(loop.run_tool, { name = "lua", arguments = { code = "return 1" } })
	assert(not empty_ok and tostring(empty_err):find("check_tool", 1, true) ~= nil,
		("seed=%d: empty check_tool return did not fail loudly: %s"):format(seed, tostring(empty_err)))
	loop.set_hooks("bad_empty", nil)

	loop.set_hooks("bad_type", {
		check_tool = function(): any
			return 123
		end,
	})
	local type_ok, type_err = pcall(loop.run_tool, { name = "lua", arguments = { code = "return 1" } })
	assert(not type_ok and tostring(type_err):find("check_tool", 1, true) ~= nil,
		("seed=%d: non-string check_tool return did not fail loudly: %s"):format(seed, tostring(type_err)))
	loop.set_hooks("bad_type", nil)

	loop.set_hooks("first", nil)
	local cleared_out, cleared_err = loop.run_tool({ name = "lua", arguments = { code = "return 'block_first'" } })
	assert(not cleared_err and cleared_out == "block_first",
		("seed=%d: clearing first hook failed: err=%s out=%q"):format(seed, tostring(cleared_err), tostring(cleared_out)))
end

local function make_check_tool_mock(
	step_ref: { n: number },
	seen: { first: boolean, second: boolean, final_result: string }
): (any, string, string, any, any) -> { [string]: any }
	return function(_proc: any, _endpoint: string, body: string, _opts: any, _rng: any): { [string]: any }
		local decoded: any = real_json.decode(body)
		local input_steps = if type(decoded) == "table" and type(decoded.input) == "table" then decoded.input else {}
		step_ref.n += 1
		local step = step_ref.n
		if step == 1 then
			return {
				latency_ticks = 1,
				status = 200,
				text = make_call_reply("ct-1", "ct_ran = (ct_ran or 0) + 1; return 'block_first'", 80, 20),
			}
		elseif step == 2 then
			seen.first = last_result_text_of(input_steps) == "error: blocked by first"
			return {
				latency_ticks = 1,
				status = 200,
				text = make_call_reply("ct-2", "ct_ran = (ct_ran or 0) + 1; return 'block_second'", 80, 20),
			}
		elseif step == 3 then
			seen.second = last_result_text_of(input_steps) == "error: blocked by second"
			return {
				latency_ticks = 1,
				status = 200,
				text = make_call_reply("ct-3", "ct_ran = (ct_ran or 0) + 1; return 'ok:' .. tostring(ct_ran)", 80, 20),
			}
		end
		seen.final_result = last_result_text_of(input_steps)
		return { latency_ticks = 1, status = 200, text = make_text_reply("checked", 80, 10) }
	end
end

local function run_check_tool_scenario(engine: any, sources: any, seed: number): string
	local step_ref = { n = 0 }
	local seen = { first = false, second = false, final_result = "" }
	local counts = { first = 0, second = 0, before = 0, after = 0 }
	local sim = engine.new({
		seed = seed,
		sources = sources,
		on_post = make_check_tool_mock(step_ref, seen),
	})
	sim.vfs.ensure_dir("/sim/project/.hx")
	local ok, err = sim.run(function()
		local loop = sim.load_loop()
		loop.context_mode = "off"
		loop.set_hooks("first", {
			check_tool = function(_name: string, args: { [string]: any }): string?
				counts.first += 1
				return if tostring(args.code or ""):find("block_first", 1, true) then "blocked by first" else nil
			end,
		})
		loop.set_hooks("second", {
			check_tool = function(_name: string, args: { [string]: any }): string?
				counts.second += 1
				return if tostring(args.code or ""):find("block_second", 1, true) then "blocked by second" else nil
			end,
		})
		loop.set_hooks("telemetry", {
			before_tool = function(): number
				counts.before += 1
				return counts.before
			end,
			after_tool = function(): string?
				counts.after += 1
				return nil
			end,
		})
		local talk = loop.Conversation.new()
		talk:say("check_tool_recover")
		loop.turn(loop.system_prompt(), talk)
		engine.assert_conversation_valid(talk, seed, "check_tool_recover")
		assert(seen.first, ("seed=%d: first check_tool rejection missing"):format(seed))
		assert(seen.second, ("seed=%d: second check_tool rejection missing"):format(seed))
		assert(counts.first == 3, ("seed=%d: expected first_calls=3, got %d"):format(seed, counts.first))
		assert(counts.second == 2, ("seed=%d: expected second_calls=2, got %d"):format(seed, counts.second))
		assert(counts.before == 1 and counts.after == 1,
			("seed=%d: expected before/after=1, got %d/%d"):format(seed, counts.before, counts.after))
		assert(seen.final_result == "ok:1", ("seed=%d: expected ok:1, got %q"):format(seed, seen.final_result))
		assert_check_tool_validation(loop, seed)
	end)
	if not ok then
		error(("turn_context_dst check_tool failed on seed=%d: %s\n%s"):format(seed, tostring(err), sim.dump(30)), 0)
	end
	return sim.hash()
end

function M.run(engine: any, sources: any, seeds: { number }): { passed: number, total_faults: number, total_virtual_secs: number }
	local passed = 0
	local total_faults = 0
	local total_virtual_secs = 0
	for i, seed in seeds do
		local first = run_turn_fault_scenario(engine, sources, seed)
		local first_guards = run_guards_scenario(engine, sources, seed)
		local first_check = run_check_tool_scenario(engine, sources, seed)
		if i <= 3 then
			local replay = run_turn_fault_scenario(engine, sources, seed)
			local replay_guards = run_guards_scenario(engine, sources, seed)
			local replay_check = run_check_tool_scenario(engine, sources, seed)
			if first.hash ~= replay.hash or first_guards ~= replay_guards or first_check ~= replay_check then
				error(("turn_context_dst nondeterministic replay on seed=%d: %s/%s/%s ~= %s/%s/%s"):format(
					seed, first.hash, first_guards, first_check, replay.hash, replay_guards, replay_check), 0)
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
