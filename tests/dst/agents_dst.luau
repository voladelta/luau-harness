--!strict

local real_json = json

local M = {}

local function extract_last_text(input_steps: { any }): string
	for i = #input_steps, 1, -1 do
		local st = input_steps[i]
		if st.type == "user_input" and type(st.content) == "table" then
			local out: { string } = {}
			for _, p in st.content do
				if type(p) == "table" and type(p.text) == "string" then
					table.insert(out, p.text)
				end
			end
			return table.concat(out, "\n")
		end
	end
	return ""
end

local function count_results(input_steps: { any }): number
	local n = 0
	for _, st in input_steps do
		if st.type == "function_result" then
			n += 1
		end
	end
	return n
end

local function last_result_text(input_steps: { any }): string
	for i = #input_steps, 1, -1 do
		local st = input_steps[i]
		if st.type == "function_result" and type(st.result) == "table" and #st.result > 0 then
			return tostring(st.result[1].text or "")
		end
	end
	return ""
end

local function run_agents_scenario(engine: any, sources: any, seed: number)
	local agent_limit = 1 + (seed % 3)
	local worker_count = agent_limit + 2 + (seed % 3)
	local faults_injected = 0
	local fault_phase_active = true
	local fault_heal_tick = 120 + (seed % 80)
	local proc_calls: { [number]: number } = {}
	local proc_faults: { [number]: number } = {}
	local stale_refusal_verified = false
	local max_observed_running = 0
	local spawned_worker_files: { string } = {}
	local sim_ref: any = nil

	local sim = engine.new({
		seed = seed,
		sources = sources,
		on_tick = function(s: any)
			if fault_phase_active and s.tick() >= fault_heal_tick then
				fault_phase_active = false
			end
			local st = s.stats()
			if st.active_children > max_observed_running then
				max_observed_running = st.active_children
			end
			if st.active_children > agent_limit then
				error(("seed=%d: active_children %d exceeded agent_limit %d at tick %d"):format(
					seed, st.active_children, agent_limit, s.tick()), 0)
			end
		end,
		on_post = function(proc: any, _endpoint: string, body: string, _opts: any, rng: any): { [string]: any }
			local pid = proc.id
			proc_calls[pid] = (proc_calls[pid] or 0) + 1
			local decoded: any = real_json.decode(body)
			local input_steps = if type(decoded) == "table" and type(decoded.input) == "table" then decoded.input else {}
			local prompt = extract_last_text(input_steps)
			local done_calls = count_results(input_steps)

			if fault_phase_active and (proc_faults[pid] or 0) < 2 and rng:chance(0.22) then
				proc_faults[pid] = (proc_faults[pid] or 0) + 1
				faults_injected += 1
				if rng:chance(0.5) then
					return { latency_ticks = rng:int(2, 8), status = 429, text = '{"error":{"message":"throttled"}}', retry_after = 1 }
				else
					return { latency_ticks = rng:int(2, 8), status = 502, text = '{"error":{"message":"bad gateway"}}' }
				end
			end

			local latency = rng:int(3, 18)

			if prompt:find("MODE:SLOW", 1, true) then
				if done_calls == 0 then
					return {
						latency_ticks = 25,
						status = 200,
						text = engine.make_reply({
							{
								type = "function_call",
								id = ("slow-%d"):format(pid),
								name = "lua",
								arguments = { code = "host.sleep(1.5) return 'slept'" },
							},
						}, "requires_action", 120, 40),
					}
				end
				return {
					latency_ticks = 10,
					status = 200,
					text = engine.make_reply({
						{ type = "model_output", content = { { type = "text", text = "slow finished" } } },
					}, "completed", 150, 30),
				}
			end

			if prompt:find("MODE:WORKSPACE", 1, true) then
				if done_calls == 0 then
					return {
						latency_ticks = latency,
						status = 200,
						text = engine.make_reply({
							{
								type = "function_call",
								id = ("ws-%d"):format(pid),
								name = "lua",
								arguments = { code = "local s = assert(host.read('src/input.txt')) write('report.txt', 'ok:' .. s) return 'staged'" },
							},
						}, "requires_action", 110, 45),
					}
				end
				return {
					latency_ticks = latency,
					status = 200,
					text = engine.make_reply({
						{ type = "model_output", content = { { type = "text", text = "workspace done" } } },
					}, "completed", 140, 35),
				}
			end

			if prompt:find("MODE:STALE", 1, true) then
				if done_calls == 0 then
					return {
						latency_ticks = 2,
						status = 200,
						text = engine.make_reply({
							{
								type = "function_call",
								id = ("stale1-%d"):format(pid),
								name = "lua",
								arguments = { code = "read('shared.txt') host.write('/sim/tmp/stale-read-done', '1') host.sleep(0.4) return write('shared.txt', 'clobber')" },
							},
						}, "requires_action", 100, 30),
					}
				end
				local res_txt = last_result_text(input_steps)
				if res_txt:find("changed since you last read or wrote it", 1, true) then
					stale_refusal_verified = true
				end
				return {
					latency_ticks = 2,
					status = 200,
					text = engine.make_reply({
						{ type = "model_output", content = { { type = "text", text = "stale result: " .. res_txt } } },
					}, "completed", 130, 25),
				}
			end

			if prompt:find("MODE:METER_OVER", 1, true) then
				return {
					latency_ticks = latency,
					status = 200,
					text = engine.make_reply({
						{
							type = "function_call",
							id = ("m-%d-%d"):format(pid, done_calls + 1),
							name = "lua",
							arguments = { code = "return 'tick'" },
						},
					}, "requires_action", 100, 200),
				}
			end

			if prompt:find("MODE:TIMEOUT", 1, true) then
				return {
					latency_ticks = 200,
					status = 200,
					text = engine.make_reply({
						{ type = "model_output", content = { { type = "text", text = "too late" } } },
					}, "completed", 100, 20),
				}
			end

			if prompt:find("MODE:FORK_CHECK", 1, true) then
				local saw_lead = false
				for _, st in input_steps do
					if st.type == "model_output" and type(st.content) == "table" then
						for _, p in st.content do
							if type(p) == "table" and tostring(p.text or ""):find("LEAD_CONTEXT_FACT", 1, true) then
								saw_lead = true
							end
						end
					end
				end
				return {
					latency_ticks = 4,
					status = 200,
					text = engine.make_reply({
						{ type = "model_output", content = { { type = "text", text = if saw_lead then "fork:ok" else "fork:missing" } } },
					}, "completed", 110, 20),
				}
			end

			if done_calls == 0 then
				local target = prompt:match("FILE:(%S+)") or ("out_" .. tostring(pid) .. ".txt")
				if proc_calls[pid] == 1 and target:sub(1, 7) == "worker_" then
					table.insert(spawned_worker_files, target)
				end
				return {
					latency_ticks = latency,
					status = 200,
					text = engine.make_reply({
						{
							type = "function_call",
							id = ("w-%d"):format(pid),
							name = "lua",
							arguments = { code = ("write(%q, 'from-%d') return 'wrote'"):format(target, pid) },
						},
					}, "requires_action", 100, 30),
				}
			end
			return {
				latency_ticks = latency,
				status = 200,
				text = engine.make_reply({
					{ type = "model_output", content = { { type = "text", text = "done " .. tostring(pid) } } },
				}, "completed", 120, 25),
			}
		end,
	})
	sim_ref = sim

	sim.vfs.ensure_dir("/sim/project/.hx")
	sim.vfs.write("/sim/project/src/input.txt", "seed-" .. tostring(seed), true)
	sim.vfs.write("/sim/project/shared.txt", "v0", true)

	local ok, result = sim.run(function()
		local loop = sim.load_loop()
		loop.agent_limit = agent_limit
		loop.agent_wait = 30
		loop.agent_seconds = 30

		local handles: { any } = {}
		local expected_order: { string } = {}

		local ws_retry_worker = loop.agent("ws_retry", {
			workspace = { files = { "src" } },
			artifacts = { "report.txt" },
			allowance = { requests = 8, seconds = 20 },
		})
		local h_ws_retry = ws_retry_worker:send("MODE:WORKSPACE")
		table.insert(handles, h_ws_retry)
		table.insert(expected_order, "ws_retry")

		local ws_strict_worker = loop.agent("ws_strict", {
			workspace = { files = { "src" } },
			artifacts = { "report.txt" },
			allowance = { requests = 6, output_tokens = 2000, seconds = 20 },
		})
		local h_ws_strict = ws_strict_worker:send("MODE:WORKSPACE")
		table.insert(handles, h_ws_strict)
		table.insert(expected_order, "ws_strict")

		local slow_worker = loop.agent("slow_cancel")
		local h_slow = slow_worker:send("MODE:SLOW")
		table.insert(handles, h_slow)
		table.insert(expected_order, "slow_cancel")

		local meter_worker = loop.agent("metered_cap", {
			fresh = true,
			allowance = { requests = 2, output_tokens = 1000, seconds = 20 },
		})
		local h_meter = meter_worker:send("MODE:METER_OVER")
		table.insert(handles, h_meter)
		table.insert(expected_order, "metered_cap")

		local timeout_worker = loop.agent("timed_out", {
			fresh = true,
			allowance = { seconds = 0.5 },
		})
		local h_timeout = timeout_worker:send("MODE:TIMEOUT")
		table.insert(handles, h_timeout)
		table.insert(expected_order, "timed_out")

		for i = 1, worker_count do
			local name = ("w%d"):format(i)
			local w = loop.agent(name, { fresh = (i % 2 == 0) })
			local h = w:send(("FILE:worker_%d.txt"):format(i))
			table.insert(handles, h)
			table.insert(expected_order, name)
		end

		local h_queued = loop.agent("queued_cancel"):send("FILE:never_runs.txt")
		local cancelled_queued = h_queued:cancel()
		assert(cancelled_queued == true, ("seed=%d: expected queued cancel to succeed"):format(seed))
		local q_res = h_queued:wait(0)
		assert(q_res ~= nil and q_res.kind == "cancelled", ("seed=%d: queued cancel did not settle"):format(seed))
		assert(q_res.usage.complete == true and q_res.usage.requests == 0,
			("seed=%d: queued cancel usage invalid"):format(seed))
		assert(h_queued:wait(0) == q_res, ("seed=%d: repeated wait changed result"):format(seed))

		local polled = loop.wait.any(handles, 0)
		assert(polled == nil or type(polled.kind) == "string", ("seed=%d: invalid poll result"):format(seed))

		local first_done = loop.wait.any(handles, 0.3)
		if first_done then
			assert(first_done.kind == "completed" or first_done.kind == "failed" or first_done.kind == "cancelled",
				("seed=%d: bad result kind"):format(seed))
		end

		local slow_cancelled = h_slow:cancel()
		local slow_res = h_slow:wait(20)
		assert(slow_res ~= nil, ("seed=%d: slow worker did not settle after cancel"):format(seed))
		if slow_cancelled then
			assert(slow_res.kind == "cancelled" or slow_res.kind == "completed",
				("seed=%d: unexpected slow_res.kind=%s"):format(seed, tostring(slow_res.kind)))
			if slow_res.kind == "cancelled" then
				if slow_res.report:find("before it began", 1, true) then
					assert(slow_res.usage.complete == true and slow_res.usage.requests == 0,
						("seed=%d: queued cancel usage invalid"):format(seed))
				else
					assert(slow_res.usage.complete == false,
						("seed=%d: cancelled running worker must have complete=false"):format(seed))
				end
			end
		end

		local all_res = loop.wait.all(handles, 60)
		assert(all_res ~= nil and #all_res == #handles, ("seed=%d: wait.all failed to drain after fault heal"):format(seed))
		for idx, res in all_res do
			assert(res.name == expected_order[idx], ("seed=%d: wait.all order mismatch at %d"):format(seed, idx))
			assert(table.isfrozen(res) and table.isfrozen(res.usage),
				("seed=%d: result or usage not frozen for %s"):format(seed, res.name))
			assert(handles[idx]:wait(0) == res, ("seed=%d: handle wait not idempotent for %s"):format(seed, res.name))
		end

		for i = 1, #spawned_worker_files - 1 do
			local a = tonumber(spawned_worker_files[i]:match("^worker_(%d+)%.txt$")) :: number
			local b = tonumber(spawned_worker_files[i + 1]:match("^worker_(%d+)%.txt$")) :: number
			assert(a < b, ("seed=%d: FIFO dispatch violated: %s before %s"):format(
				seed, spawned_worker_files[i], spawned_worker_files[i + 1]))
		end

		local ws_retry_res = all_res[1]
		assert(ws_retry_res.kind == "completed",
			("seed=%d: retrying workspace worker failed: %s"):format(seed, tostring(ws_retry_res.error)))
		assert(ws_retry_res.artifacts and ws_retry_res.artifacts["report.txt"] == "ok:seed-" .. tostring(seed),
			("seed=%d: workspace artifact mismatch"):format(seed))
		assert(table.isfrozen(ws_retry_res.artifacts), ("seed=%d: workspace artifacts not frozen"):format(seed))

		local ws_strict_res = all_res[2]
		if ws_strict_res.kind == "completed" then
			assert(ws_strict_res.usage.complete == true, ("seed=%d: completed strict worker usage incomplete"):format(seed))
			assert(ws_strict_res.artifacts and ws_strict_res.artifacts["report.txt"] == "ok:seed-" .. tostring(seed),
				("seed=%d: strict workspace artifact mismatch"):format(seed))
		else
			assert(ws_strict_res.kind == "failed" and ws_strict_res.reason == "unknown usage"
				and ws_strict_res.usage.complete == false,
				("seed=%d: unexpected strict workspace failure: kind=%s reason=%s"):format(
					seed, tostring(ws_strict_res.kind), tostring(ws_strict_res.reason)))
		end

		local copies_entries = sim_ref.vfs.list("/sim/copies") or {}
		assert(#copies_entries == 0, ("seed=%d: leaked workspace directory in /sim/copies: %s"):format(
			seed, table.concat(copies_entries, ", ")))

		local meter_res = all_res[4]
		assert(meter_res.kind == "failed", ("seed=%d: metered worker should fail on request cap"):format(seed))
		assert(meter_res.usage.requests <= 2, ("seed=%d: metered worker exceeded request allowance"):format(seed))

		local timeout_res = all_res[5]
		assert(timeout_res.kind == "failed" and timeout_res.reason == "timeout",
			("seed=%d: timed_out worker expected reason=timeout, got kind=%s reason=%s"):format(
				seed, tostring(timeout_res.kind), tostring(timeout_res.reason)))

		local stale_w = loop.agent("stale_writer")
		local h_stale = stale_w:send("MODE:STALE")
		for _ = 1, 200 do
			if sim_ref.vfs.stat("/sim/tmp/stale-read-done") then
				break
			end
			sim_ref.host.sleep(0.05)
		end
		assert(sim_ref.vfs.stat("/sim/tmp/stale-read-done") ~= nil, ("seed=%d: stale worker did not read shared.txt"):format(seed))
		sim_ref.vfs.write("/sim/project/shared.txt", "v1-sibling", true)
		local stale_res = h_stale:wait(15)
		assert(stale_res ~= nil and stale_res.kind == "completed", ("seed=%d: stale worker did not finish"):format(seed))
		assert(stale_refusal_verified, ("seed=%d: shared write did not refuse unseen concurrent change"):format(seed))
		local shared_now = sim_ref.vfs.read("/sim/project/shared.txt")
		assert(shared_now == "v1-sibling", ("seed=%d: sibling file was clobbered"):format(seed))

		local running_cancel_w = loop.agent("running_cancel")
		local h_running_cancel = running_cancel_w:send("MODE:SLOW")
		sim_ref.host.sleep(0.1)
		assert(h_running_cancel:cancel() == true, ("seed=%d: expected running cancel to succeed"):format(seed))
		local rc_res = h_running_cancel:wait(15)
		assert(rc_res ~= nil and rc_res.kind == "cancelled" and rc_res.usage.complete == false,
			("seed=%d: running cancel did not settle as cancelled with complete=false"):format(seed))

		local lead_talk = loop.Conversation.new()
		lead_talk:say("lead intro")
		lead_talk:reply({ { type = "model_output", content = { { type = "text", text = "LEAD_CONTEXT_FACT" } } } })
		lead_talk:say("fork now")
		local lead_steps_before = #lead_talk.steps
		local saved_post = sim_ref.host.post
		local lead_replied = false
		sim_ref.host.post = function(ep: string, body: string, opts: any): (any, any, any)
			local dec: any = real_json.decode(body)
			local txt = if type(dec) == "table" and type(dec.input) == "table" then extract_last_text(dec.input) else ""
			if not txt:find("MODE:FORK_CHECK", 1, true) and txt:find("fork now", 1, true) and not lead_replied then
				lead_replied = true
				return 200, engine.make_reply({
					{
						type = "function_call",
						id = "lead-fork-call",
						name = "lua",
						arguments = { code = "local r = agent('forked', { fork = true }):send('MODE:FORK_CHECK'):wait(10) return r.text" },
					},
				}, "requires_action", 80, 20)
			elseif not txt:find("MODE:FORK_CHECK", 1, true) and txt:find("fork now", 1, true) then
				return 200, engine.make_reply({
					{ type = "model_output", content = { { type = "text", text = "lead done" } } },
				}, "completed", 90, 20)
			end
			return saved_post(ep, body, opts)
		end
		loop.turn(loop.system_prompt(), lead_talk)
		sim_ref.host.post = saved_post
		local saw_fork_ok = false
		for _, st in lead_talk.steps do
			if st.type == "function_result" and type(st.result) == "table" and #st.result > 0 then
				if tostring(st.result[1].text or ""):find("fork:ok", 1, true) then
					saw_fork_ok = true
				end
			end
		end
		assert(saw_fork_ok, ("seed=%d: forked agent did not inherit lead context"):format(seed))
		assert(#lead_talk.steps > lead_steps_before, ("seed=%d: lead conversation did not advance"):format(seed))

		assert(sim_ref.stats().active_children == 0, ("seed=%d: leaked active children after drain"):format(seed))
		return {
			faults = faults_injected,
			spawns = sim_ref.stats().total_spawns,
			max_running = max_observed_running,
			virtual_secs = sim_ref.now(),
		}
	end)

	if not ok then
		error(("agents_dst failed on seed=%d: %s\n%s"):format(seed, tostring(result), sim.dump(40)), 0)
	end
	return { hash = sim.hash(), info = result }
end

local function has_result_text(input_steps: { any }, needle: string): boolean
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

local function find_loop_fn(loop: any, name: string): any
	for _, fn in loop.functions do
		if fn.name == name then
			return fn.run
		end
	end
	error("missing loop function: " .. name, 0)
end

local function run_guards_and_liveness_scenario(engine: any, sources: any, seed: number): string
	local logged: { string } = {}
	local saw_wrap_up = false
	local saw_final = false
	local saw_seconds_left = false
	local repeat_calls: { [number]: number } = {}
	local wrap_calls: { [number]: number } = {}

	local sim = engine.new({
		seed = seed,
		sources = sources,
		quiet = false,
		on_post = function(proc: any, _endpoint: string, body: string, _opts: any, _rng: any): { [string]: any }
			local pid = proc.id
			local decoded: any = real_json.decode(body)
			local input_steps = if type(decoded) == "table" and type(decoded.input) == "table" then decoded.input else {}
			local prompt = extract_last_text(input_steps)
			local done_calls = count_results(input_steps)

			if prompt:find("MODE:REPEAT_LOOP", 1, true) then
				local n = (repeat_calls[pid] or 0) + 1
				repeat_calls[pid] = n
				return {
					latency_ticks = 1,
					status = 200,
					text = engine.make_reply({
						{
							type = "function_call",
							id = ("rep-%d-%d"):format(pid, n),
							name = "lua",
							arguments = { code = "error('stuck', 0)" },
						},
					}, "requires_action", 80, 20),
				}
			end

			if prompt:find("MODE:WRAP_UP", 1, true) then
				if has_result_text(input_steps, "[budget wrap-up:") then
					saw_wrap_up = true
				end
				if has_result_text(input_steps, "[budget final:") then
					saw_final = true
				end
				if done_calls >= 1 then
					local sec_val = tonumber(last_result_text(input_steps))
					if sec_val and sec_val > 0 then
						saw_seconds_left = true
					end
				end
				local n = (wrap_calls[pid] or 0) + 1
				wrap_calls[pid] = n
				if n <= 6 then
					local code = if n == 1 then "return probe_budget()" else ("return 'step-%d'"):format(n)
					return {
						latency_ticks = 1,
						status = 200,
						text = engine.make_reply({
							{
								type = "function_call",
								id = ("wu-%d-%d"):format(pid, n),
								name = "lua",
								arguments = { code = code },
							},
						}, "requires_action", 80, 20),
					}
				end
				return {
					latency_ticks = 1,
					status = 200,
					text = engine.make_reply({
						{ type = "model_output", content = { { type = "text", text = "wrap ok" } } },
					}, "completed", 80, 15),
				}
			end

			if prompt:find("MODE:LIVE_SLOW", 1, true) then
				if done_calls == 0 then
					local write_part = if prompt:find("WS", 1, true) then "write('report.txt', 'ws-live') " else ""
					return {
						latency_ticks = 2,
						status = 200,
						text = engine.make_reply({
							{
								type = "function_call",
								id = ("ls-%d"):format(pid),
								name = "lua",
								arguments = { code = write_part .. "host.sleep(1.8) return 'slept'" },
							},
						}, "requires_action", 90, 20),
					}
				end
				return {
					latency_ticks = 2,
					status = 200,
					text = engine.make_reply({
						{ type = "model_output", content = { { type = "text", text = "live done" } } },
					}, "completed", 90, 15),
				}
			end

			return {
				latency_ticks = 1,
				status = 200,
				text = engine.make_reply({
					{ type = "model_output", content = { { type = "text", text = "ok" } } },
				}, "completed", 60, 10),
			}
		end,
	})

	sim.vfs.ensure_dir("/sim/project/.hx")
	sim.vfs.write("/sim/project/src/input.txt", "live-" .. tostring(seed), true)
	local orig_log = sim.host.log
	sim.host.log = function(text: string)
		table.insert(logged, text)
		orig_log(text)
	end

	local ok, err = sim.run(function()
		local loop = sim.load_loop()
		loop.repeat_call_limit = 3
		loop.budget_wrap_up = 0.7
		loop.agent_heartbeat_secs = 0.4
		loop.agent_liveness_after_secs = 5
		loop.agent_seconds = 30
		table.insert(loop.functions, {
			name = "probe_budget",
			usage = "probe_budget()",
			run = function()
				local b = loop.agent_budget()
				return if b and b.seconds_left then tostring(b.seconds_left) else "nil"
			end,
		})

		local h_rep = loop.agent("rep_worker", { fresh = true, allowance = { requests = 10, seconds = 20 } }):send("MODE:REPEAT_LOOP")
		local rep_res = h_rep:wait(15)
		assert(rep_res ~= nil and rep_res.kind == "failed" and rep_res.reason == "repeated_tool_call",
			("seed=%d: expected repeated_tool_call, got kind=%s reason=%s"):format(
				seed, tostring(rep_res and rep_res.kind), tostring(rep_res and rep_res.reason)))

		local h_wrap = loop.agent("wrap_worker", { fresh = true, allowance = { requests = 7, seconds = 30 } }):send("MODE:WRAP_UP")
		local wrap_res = h_wrap:wait(15)
		assert(wrap_res ~= nil and wrap_res.kind == "completed",
			("seed=%d: wrap_worker failed: %s"):format(seed, tostring(wrap_res and wrap_res.error)))
		assert(saw_seconds_left, ("seed=%d: M.agent_budget().seconds_left missing or non-positive"):format(seed))
		assert(saw_wrap_up, ("seed=%d: wrap_worker did not see [budget wrap-up:]"):format(seed))
		assert(saw_final, ("seed=%d: wrap_worker did not see [budget final:]"):format(seed))

		local h_live = loop.agent("live_shared", { fresh = true }):send("MODE:LIVE_SLOW")
		local h_ws = loop.agent("live_ws", {
			workspace = { files = { "src" } },
			artifacts = { "report.txt" },
		}):send("MODE:LIVE_SLOW WS")
		sim.host.sleep(0.5)
		local st_shared = h_live:status()
		local st_ws = h_ws:status()
		assert(st_shared.state == "running" and st_shared.elapsed_secs >= 0 and st_shared.idle_secs ~= nil,
			("seed=%d: shared liveness missing"):format(seed))
		assert(st_shared.replies >= 1 and st_shared.tools >= 1 and st_shared.detail ~= nil,
			("seed=%d: shared liveness counters/detail missing"):format(seed))
		assert(st_ws.state == "running" and st_ws.elapsed_secs >= 0 and st_ws.idle_secs ~= nil,
			("seed=%d: workspace liveness missing"):format(seed))
		assert(st_ws.replies >= 1 and st_ws.tools >= 1,
			("seed=%d: workspace liveness counters missing"):format(seed))

		local both = loop.wait.all({ h_live, h_ws }, 15)
		assert(both ~= nil and both[1].kind == "completed" and both[2].kind == "completed",
			("seed=%d: live workers did not complete"):format(seed))
		assert(h_live:status().state == "completed" and h_live:status().result == both[1],
			("seed=%d: completed handle status mismatch"):format(seed))
		local saw_hb = false
		for _, line in logged do
			if line:find("still running (", 1, true) then
				saw_hb = true
				break
			end
		end
		assert(saw_hb, ("seed=%d: heartbeat did not log while waiting"):format(seed))

		local agents_fn = find_loop_fn(loop, "agents")
		loop.agent_wait = 0.3
		loop.agent_heartbeat_secs = 0
		loop.agent_liveness_after_secs = 5
		local short_report = agents_fn({ { name = "slow_fmt", task = "MODE:LIVE_SLOW" } })
		assert(short_report:find("%[agent slow_fmt: still at work, %d+ s so far%]") ~= nil,
			("seed=%d: unexpected short still-at-work report: %s"):format(seed, short_report))
		loop.agent_liveness_after_secs = 0
		local live_report = agents_fn()
		assert(live_report:find("last activity", 1, true) ~= nil and live_report:find("s ago (", 1, true) ~= nil,
			("seed=%d: expected two-clock liveness in agents report: %s"):format(seed, live_report))
		loop.agent_wait = 15
		local final_report = agents_fn()
		assert(final_report:find("live done", 1, true) ~= nil,
			("seed=%d: slow_fmt did not finish: %s"):format(seed, final_report))
		assert(#(sim.vfs.list("/sim/copies") or {}) == 0, ("seed=%d: leaked /sim/copies dir"):format(seed))
		assert(sim.stats().active_children == 0, ("seed=%d: leaked active children"):format(seed))
	end)
	if not ok then
		error(("agents_dst guards/liveness failed on seed=%d: %s\n%s"):format(seed, tostring(err), sim.dump(30)), 0)
	end
	return sim.hash()
end

local REGRESSION_SEEDS: { number } = { 94888 }

function M.run(engine: any, sources: any, seeds: { number }): { passed: number, total_faults: number, total_spawns: number, total_virtual_secs: number }
	local run_seeds: { number } = table.clone(seeds)
	if #seeds > 1 then
		local seen: { [number]: boolean } = {}
		for _, s in run_seeds do
			seen[s] = true
		end
		for _, s in REGRESSION_SEEDS do
			if not seen[s] then
				seen[s] = true
				table.insert(run_seeds, s)
			end
		end
	end
	local passed = 0
	local total_faults = 0
	local total_spawns = 0
	local total_virtual_secs = 0
	for i, seed in run_seeds do
		local first = run_agents_scenario(engine, sources, seed)
		local first_g = run_guards_and_liveness_scenario(engine, sources, seed)
		if i <= 3 then
			local replay = run_agents_scenario(engine, sources, seed)
			local replay_g = run_guards_and_liveness_scenario(engine, sources, seed)
			if first.hash ~= replay.hash or first_g ~= replay_g then
				error(("agents_dst nondeterministic replay on seed=%d: %s/%s ~= %s/%s"):format(
					seed, first.hash, first_g, replay.hash, replay_g), 0)
			end
		end
		passed += 1
		total_faults += first.info.faults
		total_spawns += first.info.spawns
		total_virtual_secs += first.info.virtual_secs
	end
	return {
		passed = passed,
		total_faults = total_faults,
		total_spawns = total_spawns,
		total_virtual_secs = total_virtual_secs,
	}
end

return M
