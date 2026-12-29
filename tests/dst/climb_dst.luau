--!strict

local real_json = json

local M = {}

local function make_reply(steps: { any }, status: string, input_tokens: number, output_tokens: number): string
	return real_json.encode({
		status = status,
		steps = steps,
		usage = {
			total_input_tokens = input_tokens,
			total_cached_tokens = math.floor(input_tokens * 0.4),
			total_output_tokens = output_tokens,
		},
	})
end

local function extract_quoted_args(text: string): { string }
	local out: { string } = {}
	for q in text:gmatch("'([^']*)'") do
		table.insert(out, q)
	end
	return out
end

local function handle_climb_plumbing_sh(sim: any, cmd: string, mktemp_seq: { n: number }): { [string]: any }?
	if cmd:find("^copy%(%)") then
		local tail = cmd:match(";%s*copy%s+(.+)$")
		if tail then
			local paths = extract_quoted_args(tail)
			if #paths >= 2 then
				local dest = paths[#paths]:gsub("/+$", "")
				sim.vfs.ensure_dir(dest)
				for i = 1, #paths - 1 do
					local src = paths[i]
					local base = src:match("([^/]+)$") or src
					sim.vfs.copy_tree(src, dest .. "/" .. base)
				end
				return { out = "", code = 0, latency_ticks = 1 }
			end
		end
	end

	if cmd:find("^find%s") and cmd:find("%-prune%s+%-exec%s+rm") then
		return { out = "", code = 0, latency_ticks = 0 }
	end

	if cmd:find("verify-XXXXXX", 1, true) and cmd:find("eval-tmp-XXXXXX", 1, true) then
		local scratch = cmd:match("mkdir%s+%-p%s+%-%-%s+'([^']+)'")
		if scratch then
			mktemp_seq.n += 1
			local id = mktemp_seq.n
			local vdir = ("%s/verify-%06d"):format(scratch, id)
			local etmp = ("%s/eval-tmp-%06d"):format(scratch, id)
			sim.vfs.ensure_dir(vdir)
			sim.vfs.ensure_dir(etmp)
			local copy_part = cmd:match("cp%s+%-a%s+%-%-reflink=auto%s+%-%-%s+(.-)%s+\"%$vdir/\"")
			if copy_part then
				local sources = extract_quoted_args(copy_part)
				for _, src in sources do
					local base = src:match("([^/]+)$") or src
					sim.vfs.copy_tree(src, vdir .. "/" .. base)
				end
			end
			return { out = vdir .. "\n" .. etmp .. "\n", err = "", code = 0, latency_ticks = 1 }
		end
	end

	if cmd:find("^chmod%s+%-R%s+u%+rwX%s+%-%-") and cmd:find("rm%s+%-rf%s+%-%-") then
		local rm_part = cmd:match("rm%s+%-rf%s+%-%-%s+(.+)$")
		if rm_part then
			for _, target in extract_quoted_args(rm_part) do
				sim.vfs.remove(target)
			end
			return { out = "", code = 0, latency_ticks = 1 }
		end
	end

	return nil
end

local function load_climb(sim: any, loop: any): any
	local chunk: (() -> any)?, err = sim.host.load(sim.host.extensions._climb, "=hx/ext/_climb", sim.env)
	if not chunk then
		error(tostring(err), 0)
	end
	return chunk().bind(loop)
end

local function is_not_worse(direction: string, a: number, b: number): boolean
	if direction == "minimize" then
		return a <= b + 1e-9
	end
	return a >= b - 1e-9
end

local function extract_first_user_text(input_steps: { any }): string
	for _, st in input_steps do
		if st.type == "user_input" and type(st.content) == "table" and #st.content > 0 then
			return tostring(st.content[1].text or "")
		end
	end
	return ""
end

local function count_function_results(input_steps: { any }): number
	local n = 0
	for _, st in input_steps do
		if st.type == "function_result" then
			n += 1
		end
	end
	return n
end

local function run_greedy_swarm_scenario(engine: any, sources: any, seed: number)
	local workers = 2 + (seed % 3)
	local direction = if seed % 2 == 0 then "minimize" else "maximize"
	local max_concurrent_evals = 1 + (seed % 2)
	local custom_tag = "seed-" .. tostring(seed)
	local faults_injected = 0
	local fault_phase_active = true
	local live_evals = 0
	local peak_evals = 0
	local total_evals = 0
	local mktemp_seq = { n = 0 }
	local proc_calls: { [number]: number } = {}
	local proc_faults: { [number]: number } = {}
	local early_fail_done = false
	local referee_calls = 0
	local sim_ref: any = nil

	local sim = engine.new({
		seed = seed,
		max_ticks = 4000000,
		sources = sources,
		on_tick = function(s: any)
			local st = s.stats()
			if st.active_children > 56 then
				error(("seed=%d: active_children %d exceeded MAX_ACTIVE_SPAWNS (56)"):format(
					seed, st.active_children), 0)
			end
		end,
		on_sh = function(_proc: any, command: any, opts: any, rng: any): { [string]: any }?
			if type(command) == "string" then
				local cmd: string = command
				if cmd == "sim-eval" then
					assert(opts ~= nil and opts.network == false,
						("seed=%d: evaluator network was not disabled"):format(seed))
					assert(type(opts.env) == "table" and opts.env.CLIMB_VERIFY == "1",
						("seed=%d: CLIMB_VERIFY missing or spoofed"):format(seed))
					assert(opts.env.CUSTOM_TAG == custom_tag,
						("seed=%d: CUSTOM_TAG mismatch"):format(seed))
					assert(type(opts.env.TMPDIR) == "string" and opts.env.TMPDIR == opts.env.TMP and opts.env.TMP == opts.env.TEMP,
						("seed=%d: evaluator temp env mismatch"):format(seed))
					local vdir = tostring(opts.cwd or "")
					local imm = sim_ref.vfs.read(vdir .. "/immutable.txt")
					assert(imm == "base-guard", ("seed=%d: immutable base file corrupted"):format(seed))

					live_evals += 1
					total_evals += 1
					if live_evals > peak_evals then
						peak_evals = live_evals
					end
					if live_evals > max_concurrent_evals then
						error(("seed=%d: concurrent evals %d exceeded max_concurrent_evals %d"):format(
							seed, live_evals, max_concurrent_evals), 0)
					end

					local raw_sol = sim_ref.vfs.read(vdir .. "/solution.txt") or "100"
					local score = tonumber(raw_sol:match("%-?%d+%.?%d*"))
					local on_done = function()
						live_evals -= 1
					end

					if fault_phase_active and total_evals > 1 and rng:chance(0.14) then
						faults_injected += 1
						local fkind = rng:int(1, 3)
						if fkind == 1 then
							return { latency_ticks = rng:int(4, 10), out = "", err = "transient eval error", code = 1, on_done = on_done }
						elseif fkind == 2 then
							return { latency_ticks = rng:int(6, 12), out = "SCORE: 99999\n", err = "", code = 0, on_done = on_done }
						else
							return { latency_ticks = rng:int(4, 10), out = "", err = "timeout", code = 124, timed_out = true, on_done = on_done }
						end
					end

					if score == nil then
						return { latency_ticks = 3, out = "bad solution", err = "", code = 1, on_done = on_done }
					end
					return {
						latency_ticks = rng:int(4, 14),
						out = ("SCORE: %.2f\n"):format(score),
						err = "",
						code = 0,
						on_done = on_done,
					}
				end
				return handle_climb_plumbing_sh(sim_ref, cmd, mktemp_seq)
			end
			return nil
		end,
		on_post = function(proc: any, _endpoint: string, body: string, _opts: any, rng: any): { [string]: any }
			local pid = proc.id
			proc_calls[pid] = (proc_calls[pid] or 0) + 1
			local decoded: any = real_json.decode(body)
			local sys = tostring(decoded.system_instruction or "")
			local input_steps = if type(decoded) == "table" and type(decoded.input) == "table" then decoded.input else {}
			local first_txt = extract_first_user_text(input_steps)
			local results_so_far = count_function_results(input_steps)

			if (proc_faults[pid] or 0) < 2 and rng:chance(0.16) then
				proc_faults[pid] = (proc_faults[pid] or 0) + 1
				faults_injected += 1
				if rng:chance(0.5) then
					return { latency_ticks = rng:int(2, 6), status = 429, text = '{"error":{"message":"rate limit"}}', retry_after = 1 }
				else
					return { latency_ticks = rng:int(2, 6), status = 503, text = '{"error":{"message":"unavailable"}}' }
				end
			end

			if sys == "Respond with ONLY valid JSON." then
				if first_txt:find("plateau_score", 1, true) or first_txt:find("referee", 1, true) or first_txt:find("RESET", 1, true) then
					referee_calls += 1
					local mode = referee_calls % 4
					if mode == 1 then
						faults_injected += 1
						return {
							latency_ticks = rng:int(2, 6),
							status = 200,
							text = make_reply({
								{ type = "model_output", content = { { type = "text", text = "not valid json at all" } } },
							}, "completed", 120, 20),
						}
					elseif mode == 2 then
						return {
							latency_ticks = rng:int(2, 6),
							status = 200,
							text = make_reply({
								{ type = "model_output", content = { { type = "text", text = '{"decision":"RESET","plateau_score":55,"reason":"below gate"}' } } },
							}, "completed", 120, 25),
						}
					elseif mode == 3 then
						return {
							latency_ticks = rng:int(2, 6),
							status = 200,
							text = make_reply({
								{ type = "model_output", content = { { type = "text", text = '{"decision":"RESET","plateau_score":92,"reason":"stalled"}' } } },
							}, "completed", 120, 25),
						}
					end
					return {
						latency_ticks = rng:int(2, 6),
						status = 200,
						text = make_reply({
							{ type = "model_output", content = { { type = "text", text = '{"decision":"CONTINUE","plateau_score":30,"reason":"progressing"}' } } },
						}, "completed", 120, 25),
					}
				end
				local target_val = if direction == "minimize" then rng:int(40, 85) else rng:int(115, 220)
				return {
					latency_ticks = rng:int(2, 5),
					status = 200,
					text = make_reply({
						{
							type = "model_output",
							content = {
								{ type = "text", text = ('{"target": %d, "direction": "%s", "hint": "Push past %d."}'):format(
									target_val, if direction == "minimize" then "below" else "above", target_val) },
							},
						},
					}, "completed", 90, 20),
				}
			end

			if not early_fail_done and results_so_far == 0 and proc_calls[pid] == 1 and pid > 3 and rng:chance(0.5) then
				early_fail_done = true
				faults_injected += 1
				return { latency_ticks = 2, status = 400, text = '{"error":{"message":"simulated startup error"}}' }
			end

			local ctx_tokens = 250 + results_so_far * 350
			local max_steps = 3 + (pid % 3)
			if results_so_far >= max_steps then
				return {
					latency_ticks = rng:int(2, 6),
					status = 200,
					text = make_reply({
						{ type = "model_output", content = { { type = "text", text = "leg iteration complete" } } },
					}, "completed", ctx_tokens, 30),
				}
			end

			local base_val = 100
			local delta = (results_so_far + 1) * rng:int(5, 18) + (pid % 7)
			local cand = if direction == "minimize"
				then math.max(5, base_val - delta)
				else math.min(950, base_val + delta)
			local cid = ("cl-%d-%d"):format(pid, results_so_far + 1)
			local code = ("write('solution.txt', '%d\\n') local ok, r = pcall(climb_eval) return ok and tostring(r.score) or tostring(r)"):format(cand)
			return {
				latency_ticks = rng:int(2, 7),
				status = 200,
				text = make_reply({
					{
						type = "function_call",
						id = cid,
						name = "lua",
						arguments = { code = code },
					},
				}, "requires_action", ctx_tokens, 45),
			}
		end,
	})
	sim_ref = sim

	sim.vfs.write("/sim/project/solution.txt", "100\n", true)
	sim.vfs.write("/sim/project/immutable.txt", "base-guard", true)

	local ok, result = sim.run(function()
		local loop = sim.load_loop()
		loop.shell_network = false
		local climb = load_climb(sim, loop)

		local init_res = climb.init({
			goal = "Optimize solution score",
			keep = { "solution.txt" },
			eval = "sim-eval",
			direction = direction,
			unit = "pts",
			min_score = 0,
			max_score = 1000,
			eval_timeout_secs = 20,
			eval_network = false,
			eval_env = { CUSTOM_TAG = custom_tag, CLIMB_VERIFY = "spoofed" },
		})
		assert(init_res.plan.baseline_score == 100,
			("seed=%d: unexpected baseline %s"):format(seed, tostring(init_res.plan.baseline_score)))

		local max_legs = workers + 2
		local summary = climb.run({
			workers = workers,
			swarm_mode = "greedy",
			max_legs = max_legs,
			leg_max_requests = 14,
			max_requests = 80,
			max_concurrent_evals = max_concurrent_evals,
			referee = true,
			plateau_threshold = 80,
			min_calls_before_referee = 2,
			referee_wall_secs = 60,
			context_window = 2000,
			rates = { input = 1.0, cached = 0.25, output = 4.0 },
			budget_usd = 5.0,
			apply = true,
		})

		local state_raw = assert(sim.vfs.read("/sim/project/.hx/climb/state.json"), "missing state.json")
		local state: any = real_json.decode(state_raw)
		assert(summary.completed_legs == #state.completed_legs,
			("seed=%d: summary completed_legs mismatch"):format(seed))
		assert(#state.completed_legs >= 1 and #state.completed_legs <= max_legs,
			("seed=%d: invalid completed_legs count %d"):format(seed, #state.completed_legs))
		assert(state.incumbent_score >= 0 and state.incumbent_score <= 1000,
			("seed=%d: incumbent out of bounds: %s"):format(seed, tostring(state.incumbent_score)))
		assert(is_not_worse(direction, state.incumbent_score, 100),
			("seed=%d: incumbent regressed below baseline"):format(seed))

		local prev_inc = 100
		local sum_reqs = 0
		local referee_resets = 0
		for idx, rec in state.completed_legs do
			assert(is_not_worse(direction, rec.incumbent_after, prev_inc),
				("seed=%d: incumbent regressed at leg index %d"):format(seed, idx))
			prev_inc = rec.incumbent_after
			sum_reqs += rec.usage.requests
			if rec.stop_reason == "plateau_reset" then
				referee_resets += 1
				local has_gated_reset = false
				for _, chk in rec.referee_checks do
					if chk.decision == "RESET" and chk.plateau_score >= chk.threshold then
						has_gated_reset = true
					end
				end
				assert(has_gated_reset,
					("seed=%d: leg %d stopped for plateau_reset without a gated RESET check"):format(seed, idx))
			end
		end
		assert(math.abs(prev_inc - state.incumbent_score) < 1e-6,
			("seed=%d: final leg incumbent_after mismatch"):format(seed))
		assert(state.total_usage.requests == sum_reqs,
			("seed=%d: total_usage.requests %d ~= sum of leg requests %d"):format(
				seed, state.total_usage.requests, sum_reqs))

		local hist_raw = assert(sim.vfs.read("/sim/project/.hx/climb/history.jsonl"), "missing history.jsonl")
		local hist_lines = 0
		for ln in hist_raw:gmatch("[^\n]+") do
			if ln:find("%S") then
				hist_lines += 1
			end
		end
		assert(hist_lines == #state.completed_legs,
			("seed=%d: history.jsonl lines %d ~= completed_legs %d"):format(seed, hist_lines, #state.completed_legs))

		fault_phase_active = false
		local best_ev = climb.eval("best")
		assert(best_ev.ok and best_ev.score ~= nil and math.abs(best_ev.score - state.incumbent_score) < 1e-6,
			("seed=%d: verified best score mismatch"):format(seed))
		local ws_ev = climb.eval("workspace")
		assert(ws_ev.ok and ws_ev.score ~= nil and math.abs(ws_ev.score - state.incumbent_score) < 1e-6,
			("seed=%d: applied workspace score mismatch"):format(seed))

		assert(sim.stats().active_children == 0, ("seed=%d: leaked active children after climb.run"):format(seed))
		assert(live_evals == 0, ("seed=%d: leaked live evals counter"):format(seed))
		local leftover = sim.vfs.list("/sim/copies") or {}
		for _, entry in leftover do
			local bare = entry:gsub("/$", "")
			assert(not bare:find("^verify%-") and not bare:find("^eval%-tmp%-") and not bare:find("^climb%-leg%-"),
				("seed=%d: leaked scratch dir %s in /sim/copies"):format(seed, bare))
		end

		return {
			legs = #state.completed_legs,
			evals = total_evals,
			peak_evals = peak_evals,
			referee_calls = referee_calls,
			referee_resets = referee_resets,
			early_fail = if early_fail_done then 1 else 0,
			faults = faults_injected,
			virtual_secs = sim.now(),
		}
	end)

	if not ok then
		error(("climb_dst greedy failed on seed=%d: %s\n%s"):format(seed, tostring(result), sim.dump(40)), 0)
	end
	return { hash = sim.hash(), info = result }
end

local function run_crash_resume_scenario(engine: any, sources: any, seed: number)
	local mktemp_seq = { n = 0 }
	local sim_ref: any = nil
	local leg_wave = 0

	local sim = engine.new({
		seed = seed + 777,
		max_ticks = 2000000,
		sources = sources,
		on_sh = function(_proc: any, command: any, opts: any, _rng: any): { [string]: any }?
			if type(command) == "string" then
				local cmd: string = command
				if cmd == "sim-eval" then
					local vdir = tostring(opts.cwd or "")
					local raw_sol = sim_ref.vfs.read(vdir .. "/solution.txt") or "100"
					local score = tonumber(raw_sol:match("%-?%d+%.?%d*")) or 100
					return { latency_ticks = 3, out = ("SCORE: %.2f\n"):format(score), err = "", code = 0 }
				end
				return handle_climb_plumbing_sh(sim_ref, cmd, mktemp_seq)
			end
			return nil
		end,
		on_post = function(proc: any, _endpoint: string, body: string, _opts: any, _rng: any): { [string]: any }
			local decoded: any = real_json.decode(body)
			local sys = tostring(decoded.system_instruction or "")
			local input_steps = if type(decoded) == "table" and type(decoded.input) == "table" then decoded.input else {}
			local results_so_far = count_function_results(input_steps)
			if sys == "Respond with ONLY valid JSON." then
				return {
					latency_ticks = 2,
					status = 200,
					text = make_reply({
						{ type = "model_output", content = { { type = "text", text = '{"target": 50, "direction": "below", "hint": "Go lower."}' } } },
					}, "completed", 80, 15),
				}
			end
			if results_so_far == 0 then
				leg_wave += 1
				local val = math.max(10, 100 - leg_wave * 12)
				return {
					latency_ticks = 3,
					status = 200,
					text = make_reply({
						{
							type = "function_call",
							id = ("cr-%d-%d"):format(proc.id, leg_wave),
							name = "lua",
							arguments = { code = ("write('solution.txt', '%d\\n') return climb_eval().score"):format(val) },
						},
					}, "requires_action", 120, 30),
				}
			end
			return {
				latency_ticks = 2,
				status = 200,
				text = make_reply({
					{ type = "model_output", content = { { type = "text", text = "done" } } },
				}, "completed", 150, 20),
			}
		end,
	})
	sim_ref = sim

	sim.vfs.write("/sim/project/solution.txt", "100\n", true)

	local ok, result = sim.run(function()
		local loop1 = sim.load_loop()
		local climb1 = load_climb(sim, loop1)
		climb1.init({
			goal = "Minimize value",
			keep = { "solution.txt" },
			eval = "sim-eval",
			direction = "minimize",
			eval_timeout_secs = 15,
		})
		local first = climb1.run({
			workers = 2,
			swarm_mode = "isolated",
			max_legs = 2,
			referee = false,
			apply = false,
		})
		assert(first.completed_legs == 2, ("seed=%d: expected 2 legs before crash"):format(seed))
		local inc_before = first.incumbent_score

		sim.vfs.sync()
		assert(sim.vfs.write("/sim/project/.hx/climb/state.json", '{"corrupt_partial":', false))
		sim.vfs.crash()

		local loop2 = sim.load_loop()
		local climb2 = load_climb(sim, loop2)
		local resumed = climb2.run({
			workers = 2,
			swarm_mode = "isolated",
			max_legs = 2,
			referee = false,
			apply = true,
		})
		assert(resumed.completed_legs == 4, ("seed=%d: expected 4 total legs after resume, got %d"):format(
			seed, resumed.completed_legs))
		assert(is_not_worse("minimize", resumed.incumbent_score, inc_before),
			("seed=%d: resumed incumbent regressed"):format(seed))

		local best_ev = climb2.eval("best")
		assert(best_ev.ok and best_ev.score ~= nil and math.abs(best_ev.score - resumed.incumbent_score) < 1e-6,
			("seed=%d: resumed best eval mismatch"):format(seed))
		assert(sim.stats().active_children == 0, ("seed=%d: leaked children after resumed run"):format(seed))
		return { legs = resumed.completed_legs, virtual_secs = sim.now() }
	end)

	if not ok then
		error(("climb_dst crash_resume failed on seed=%d: %s\n%s"):format(seed, tostring(result), sim.dump(40)), 0)
	end
	return { hash = sim.hash(), info = result }
end

function M.run(engine: any, sources: any, seeds: { number }): {
	passed: number,
	total_legs: number,
	total_evals: number,
	total_faults: number,
	total_virtual_secs: number,
}
	local passed = 0
	local total_legs = 0
	local total_evals = 0
	local total_faults = 0
	local total_referee_calls = 0
	local total_referee_resets = 0
	local total_early_fails = 0
	local total_virtual_secs = 0
	for i = 1, #seeds do
		local seed = seeds[i]
		local g1 = run_greedy_swarm_scenario(engine, sources, seed)
		local c1 = run_crash_resume_scenario(engine, sources, seed)
		if i <= 3 then
			local g2 = run_greedy_swarm_scenario(engine, sources, seed)
			local c2 = run_crash_resume_scenario(engine, sources, seed)
			if g1.hash ~= g2.hash then
				error(("climb_dst greedy nondeterministic replay on seed=%d: %s ~= %s"):format(
					seed, g1.hash, g2.hash), 0)
			end
			if c1.hash ~= c2.hash then
				error(("climb_dst crash_resume nondeterministic replay on seed=%d: %s ~= %s"):format(
					seed, c1.hash, c2.hash), 0)
			end
		end
		passed += 1
		total_legs += g1.info.legs + c1.info.legs
		total_evals += g1.info.evals
		total_faults += g1.info.faults
		total_referee_calls += g1.info.referee_calls
		total_referee_resets += g1.info.referee_resets
		total_early_fails += g1.info.early_fail
		total_virtual_secs += g1.info.virtual_secs + c1.info.virtual_secs
	end
	if #seeds >= 10 then
		assert(total_referee_calls > 0, "climb_dst: referee was never invoked across seeds")
		assert(total_referee_resets > 0, "climb_dst: referee never triggered plateau_reset across seeds")
		assert(total_early_fails > 0, "climb_dst: startup-failure backoff retry was never triggered across seeds")
	end
	return {
		passed = passed,
		total_legs = total_legs,
		total_evals = total_evals,
		total_faults = total_faults,
		total_virtual_secs = total_virtual_secs,
	}
end

return M
