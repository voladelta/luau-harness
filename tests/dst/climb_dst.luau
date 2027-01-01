--!strict

local real_json = json

local M = {}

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

local function load_climb(sim: any, loop: any, bind_opts: { [string]: any }?): any
	local chunk: (() -> any)?, err = sim.host.load(sim.host.extensions._climb, "=hx/ext/_climb", sim.env)
	if not chunk then
		error(tostring(err), 0)
	end
	return chunk().bind(loop, bind_opts)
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

local function last_function_result_text(input_steps: { any }): string
	for i = #input_steps, 1, -1 do
		local st = input_steps[i]
		if st.type == "function_result" and type(st.result) == "table" and #st.result > 0 then
			return tostring(st.result[1].text or "")
		end
	end
	return ""
end

local function count_trace_kind(sim: any, kind: string): number
	local n = 0
	for _, ev in sim.trace do
		if ev.kind == kind then
			n += 1
		end
	end
	return n
end

local function assert_clean_scratch(sim: any, seed: number, label: string)
	local leftover = sim.vfs.list("/sim/copies") or {}
	for _, entry in leftover do
		local bare = (entry:gsub("/$", ""))
		assert(not bare:find("^verify%-") and not bare:find("^eval%-tmp%-") and not bare:find("^climb%-leg%-"),
			("seed=%d [%s]: leaked scratch dir %s in /sim/copies"):format(seed, label, bare))
	end
	local leg_dirs = sim.vfs.list("/sim/project/.hx/climb/legs") or {}
	for _, leg_entry in leg_dirs do
		local leg_bare = (leg_entry:gsub("/$", ""))
		local sub_entries = sim.vfs.list("/sim/project/.hx/climb/legs/" .. leg_bare) or {}
		for _, sub in sub_entries do
			local sub_bare = (sub:gsub("/$", ""))
			assert(not sub_bare:find("^eval%-stage%-") and sub_bare ~= "best_candidate",
				("seed=%d [%s]: leaked leg scratch %s/%s"):format(seed, label, leg_bare, sub_bare))
		end
	end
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
							text = engine.make_reply({
								{ type = "model_output", content = { { type = "text", text = "not valid json at all" } } },
							}, "completed", 120, 20),
						}
					elseif mode == 2 then
						return {
							latency_ticks = rng:int(2, 6),
							status = 200,
							text = engine.make_reply({
								{ type = "model_output", content = { { type = "text", text = '{"decision":"RESET","plateau_score":55,"reason":"below gate"}' } } },
							}, "completed", 120, 25),
						}
					elseif mode == 3 then
						return {
							latency_ticks = rng:int(2, 6),
							status = 200,
							text = engine.make_reply({
								{ type = "model_output", content = { { type = "text", text = '{"decision":"RESET","plateau_score":92,"reason":"stalled"}' } } },
							}, "completed", 120, 25),
						}
					end
					return {
						latency_ticks = rng:int(2, 6),
						status = 200,
						text = engine.make_reply({
							{ type = "model_output", content = { { type = "text", text = '{"decision":"CONTINUE","plateau_score":30,"reason":"progressing"}' } } },
						}, "completed", 120, 25),
					}
				end
				local target_val = if direction == "minimize" then rng:int(40, 85) else rng:int(115, 220)
				return {
					latency_ticks = rng:int(2, 5),
					status = 200,
					text = engine.make_reply({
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
					text = engine.make_reply({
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
				text = engine.make_reply({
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
					text = engine.make_reply({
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
					text = engine.make_reply({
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
				text = engine.make_reply({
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

		local wait = sim.host.wait
		local garbled = 0
		sim.host.wait = function(...: any): (any, any, any)
			local id, returned, text = wait(...)
			local payload: any = if returned == true and type(text) == "string" then real_json.decode(text) else nil
			if type(payload) == "table" and payload.turns ~= nil then
				garbled += 1
				return id, returned, "not json"
			end
			return id, returned, text
		end
		climb2.run({ workers = 1, swarm_mode = "isolated", max_legs = 1, referee = false, apply = false })
		sim.host.wait = wait
		assert(garbled == 1, ("seed=%d: expected one garbled worker result, got %d"):format(seed, garbled))
		assert(table.concat(sim.logs, "\n"):find("the worker's result is not JSON", 1, true) ~= nil,
			("seed=%d: a garbled worker result was not reported"):format(seed))
		local ok_opt, err_opt = pcall(climb2.run, { worker = 1 })
		assert(not ok_opt and tostring(err_opt):find('climb.run: unknown option "worker"', 1, true) ~= nil,
			("seed=%d: climb.run took an unknown option: %s"):format(seed, tostring(err_opt)))
		for _, bad_models in { 42 :: any, "", {}, { a = "m" } } do
			local ok_m, err_m = pcall(climb2.run, { models = bad_models })
			assert(not ok_m and tostring(err_m):find("models must be", 1, true) ~= nil,
				("seed=%d: climb.run took invalid models: %s"):format(seed, tostring(err_m)))
		end

		local saved_state = assert(sim.vfs.read("/sim/project/.hx/climb/state.json"))
		assert(sim.vfs.write("/sim/project/.hx/climb/state.json", '{"corrupt_state":', true))
		local ok_st, err_st = pcall(climb2.status)
		assert(not ok_st and tostring(err_st):find("corrupt JSON", 1, true) ~= nil,
			("seed=%d: corrupt state.json did not fail loudly"):format(seed))
		assert(sim.vfs.write("/sim/project/.hx/climb/state.json", saved_state, true))

		local saved_plan = assert(sim.vfs.read("/sim/project/.hx/climb/plan.json"))
		assert(sim.vfs.write("/sim/project/.hx/climb/plan.json", '{"corrupt_plan":', true))
		local ok_pl, err_pl = pcall(climb2.status)
		assert(not ok_pl and tostring(err_pl):find("corrupt JSON", 1, true) ~= nil,
			("seed=%d: corrupt plan.json did not fail loudly"):format(seed))
		assert(sim.vfs.write("/sim/project/.hx/climb/plan.json", saved_plan, true))

		return { legs = resumed.completed_legs, virtual_secs = sim.now() }
	end)

	if not ok then
		error(("climb_dst crash_resume failed on seed=%d: %s\n%s"):format(seed, tostring(result), sim.dump(40)), 0)
	end
	return { hash = sim.hash(), info = result }
end

local function run_isolated_budget_scenario(engine: any, sources: any, seed: number)
	local workers = if (seed % 4) < 2 then 2 else 3
	local direction = if seed % 2 == 0 then "minimize" else "maximize"
	local use_usd_budget = (seed % 2 == 1)
	local max_concurrent_evals = 1
	local live_evals = 0
	local peak_evals = 0
	local total_evals = 0
	local mktemp_seq = { n = 0 }
	local island_legs_seen: { [number]: number } = {}
	local proc_island: { [number]: number } = {}
	local proc_wave: { [number]: number } = {}
	local sim_ref: any = nil

	local sim = engine.new({
		seed = seed + 1337,
		max_ticks = 2000000,
		sources = sources,
		on_sh = function(_proc: any, command: any, opts: any, _rng: any): { [string]: any }?
			if type(command) == "string" then
				local cmd: string = command
				if cmd == "sim-eval" then
					live_evals += 1
					total_evals += 1
					if live_evals > peak_evals then
						peak_evals = live_evals
					end
					if live_evals > max_concurrent_evals then
						error(("seed=%d: isolated_budget concurrent evals %d > %d"):format(
							seed, live_evals, max_concurrent_evals), 0)
					end
					local vdir = tostring(opts.cwd or "")
					local raw_sol = sim_ref.vfs.read(vdir .. "/solution.txt") or "100"
					local score = tonumber(raw_sol:match("%-?%d+%.?%d*")) or 100
					local lat = if raw_sol:find("slow%-step") then 14 else 4
					local on_done = function()
						live_evals -= 1
					end
					return {
						latency_ticks = lat,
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
		on_post = function(proc: any, _endpoint: string, body: string, _opts: any, _rng: any): { [string]: any }
			local decoded: any = real_json.decode(body)
			local sys = tostring(decoded.system_instruction or "")
			local input_steps = if type(decoded) == "table" and type(decoded.input) == "table" then decoded.input else {}
			local results_so_far = count_function_results(input_steps)
			if sys == "Respond with ONLY valid JSON." then
				local target_val = if direction == "minimize" then 40 else 180
				return {
					latency_ticks = 2,
					status = 200,
					text = engine.make_reply({
						{
							type = "model_output",
							content = {
								{ type = "text", text = ('{"target": %d, "direction": "%s", "hint": "Push past %d."}'):format(
									target_val, if direction == "minimize" then "below" else "above", target_val) },
							},
						},
					}, "completed", 100, 20),
				}
			end

			local pid: number = proc.id
			local raw_sol = sim_ref.vfs.read(proc.cwd .. "/solution.txt") or "100 #island=1"
			local existing_isl = proc_island[pid]
			local isl_id: number
			if existing_isl == nil then
				isl_id = tonumber(raw_sol:match("#island=(%d+)")) or 1
				proc_island[pid] = isl_id
				local next_wave = (island_legs_seen[isl_id] or 0) + 1
				island_legs_seen[isl_id] = next_wave
				proc_wave[pid] = next_wave
			else
				isl_id = existing_isl
			end
			local wave: number = proc_wave[pid] or 1
			local cur_score = tonumber(raw_sol:match("%-?%d+%.?%d*")) or 100

			if wave == 1 and results_so_far >= 1 then
				return {
					latency_ticks = 2,
					status = 200,
					text = engine.make_reply({
						{ type = "model_output", content = { { type = "text", text = "wave 1 done" } } },
					}, "completed", 1000, 100),
				}
			end
			if results_so_far >= 5 then
				return {
					latency_ticks = 2,
					status = 200,
					text = engine.make_reply({
						{ type = "model_output", content = { { type = "text", text = "done" } } },
					}, "completed", 1000, 100),
				}
			end

			local next_val: number
			if isl_id == 1 then
				local step_delta = if results_so_far == 0 then 15 else 5
				next_val = if direction == "minimize"
					then math.max(10, cur_score - step_delta)
					else math.min(900, cur_score + step_delta)
			elseif isl_id == 2 then
				next_val = if direction == "minimize" then 105 + wave else 95 - wave
			else
				if wave == 1 then
					next_val = if direction == "minimize" then math.max(10, cur_score - 5) else math.min(900, cur_score + 5)
				else
					next_val = if direction == "minimize" then 102 else 98
				end
			end

			local tag = if wave >= 2 and results_so_far >= 1 then " slow-step" else ""
			local line = ("%d #island=%d%s"):format(next_val, isl_id, tag)
			local code = ("write('solution.txt', '%s\\n') local ok, r = pcall(climb_eval) return ok and tostring(r.score) or tostring(r)"):format(line)
			local lat = if wave >= 2 and results_so_far >= 1 then 12 else 3
			return {
				latency_ticks = lat,
				status = 200,
				text = engine.make_reply({
					{
						type = "function_call",
						id = ("ib-%d-%d"):format(pid, results_so_far + 1),
						name = "lua",
						arguments = { code = code },
					},
				}, "requires_action", 1000, 100),
			}
		end,
	})
	sim_ref = sim

	sim.vfs.write("/sim/project/solution.txt", "100\n", true)
	local seed_dirs: { string } = {}
	for k = 1, workers do
		local sdir = ("/sim/seeds/island-%d"):format(k)
		sim.vfs.write(sdir .. "/solution.txt", ("100 #island=%d\n"):format(k), true)
		table.insert(seed_dirs, sdir)
	end

	local ok, result = sim.run(function()
		local loop = sim.load_loop()
		local climb = load_climb(sim, loop)

		climb.init({
			goal = "Isolated swarm with budget cutoffs",
			keep = { "solution.txt" },
			eval = "sim-eval",
			direction = direction,
			min_score = 0,
			max_score = 1000,
			eval_timeout_secs = 15,
		})

		local run_opts: { [string]: any } = {
			workers = workers,
			swarm_mode = "isolated",
			seed_dirs = seed_dirs,
			max_concurrent_evals = max_concurrent_evals,
			referee = false,
			rates = { input = 1000.0, cached = 250.0, output = 4000.0 },
			apply = true,
		}
		if use_usd_budget then
			run_opts.budget_usd = 4.0 * workers
		else
			run_opts.max_requests = 5 * workers
		end

		local summary = climb.run(run_opts)
		local state_raw = assert(sim.vfs.read("/sim/project/.hx/climb/state.json"), "missing state.json")
		local state: any = real_json.decode(state_raw)
		assert(summary.completed_legs == #state.completed_legs,
			("seed=%d: isolated summary completed_legs mismatch"):format(seed))
		assert(#state.completed_legs >= workers * 2,
			("seed=%d: expected >= %d legs, got %d"):format(seed, workers * 2, #state.completed_legs))

		local prev_inc = 100
		local sum_reqs = 0
		local sum_out = 0
		local sum_usd = 0
		local budget_cutoffs = 0
		local isl2_stalled_start = false
		local isl2_independent_best = false
		for idx, rec in state.completed_legs do
			assert(rec.swarm_mode == "isolated",
				("seed=%d: leg %d expected isolated mode"):format(seed, idx))
			assert(is_not_worse(direction, rec.incumbent_after, prev_inc),
				("seed=%d: isolated incumbent regressed at leg %d"):format(seed, idx))
			prev_inc = rec.incumbent_after
			sum_reqs += rec.usage.requests
			sum_out += rec.usage.output
			sum_usd += rec.usage.usd
			if rec.stop_reason == "budget_reached" then
				budget_cutoffs += 1
			end
			if rec.island == 2 then
				assert(math.abs(rec.island_best_after - 100) < 1e-6,
					("seed=%d: stalled island 2 best changed to %s"):format(seed, tostring(rec.island_best_after)))
				if rec.consecutive_stalls_at_start >= 1 then
					isl2_stalled_start = true
				end
				if math.abs(rec.incumbent_after - 100) > 1e-6 then
					isl2_independent_best = true
				end
			end
		end

		assert(math.abs(prev_inc - state.incumbent_score) < 1e-6,
			("seed=%d: isolated final incumbent mismatch"):format(seed))
		assert(math.abs(summary.incumbent_score - state.incumbent_score) < 1e-6,
			("seed=%d: isolated summary incumbent mismatch"):format(seed))
		assert(math.abs(state.incumbent_score - 100) > 1e-6 and is_not_worse(direction, state.incumbent_score, 100),
			("seed=%d: isolated incumbent did not improve: %s"):format(seed, tostring(state.incumbent_score)))
		assert(state.islands[1].consecutive_stalls == 0 and state.islands[1].legs_completed >= 2,
			("seed=%d: improving island 1 had unexpected stall state"):format(seed))
		assert(math.abs(state.islands[2].best_score - 100) < 1e-6,
			("seed=%d: stalled island 2 final best mismatch"):format(seed))
		assert(state.islands[2].consecutive_stalls == state.islands[2].legs_completed and state.islands[2].consecutive_stalls >= 2,
			("seed=%d: stalled island 2 consecutive_stalls=%d legs=%d"):format(
				seed, state.islands[2].consecutive_stalls, state.islands[2].legs_completed))
		assert(isl2_stalled_start, ("seed=%d: island 2 never carried consecutive_stalls into a later leg"):format(seed))
		assert(isl2_independent_best, ("seed=%d: island 2 best was never verified independent from global incumbent"):format(seed))
		assert(budget_cutoffs >= workers,
			("seed=%d: expected >= %d budget_reached legs, got %d"):format(seed, workers, budget_cutoffs))
		assert(count_trace_kind(sim, "stop") >= workers,
			("seed=%d: expected >= %d host.stop cutoffs in trace"):format(seed, workers))
		for k = 1, workers do
			if use_usd_budget then
				assert(state.islands[k].usage.usd >= 4.0 - 1e-6,
					("seed=%d: island %d did not reach per-island USD cap"):format(seed, k))
			else
				assert(state.islands[k].usage.requests >= 5,
					("seed=%d: island %d did not reach per-island request cap"):format(seed, k))
			end
		end
		assert(state.total_usage.requests == sum_reqs,
			("seed=%d: isolated total_usage.requests %d ~= %d"):format(seed, state.total_usage.requests, sum_reqs))
		assert(state.total_usage.output == sum_out,
			("seed=%d: isolated total_usage.output %d ~= %d"):format(seed, state.total_usage.output, sum_out))
		assert(math.abs(state.total_usage.usd - sum_usd) < 1e-6,
			("seed=%d: isolated total_usage.usd %.6f ~= %.6f"):format(seed, state.total_usage.usd, sum_usd))

		local hist_raw = assert(sim.vfs.read("/sim/project/.hx/climb/history.jsonl"), "missing history.jsonl")
		local hist_recs: { any } = {}
		for ln in hist_raw:gmatch("[^\n]+") do
			if ln:find("%S") then
				local decoded_ln: any = real_json.decode(ln)
				table.insert(hist_recs, decoded_ln)
			end
		end
		assert(#hist_recs == #state.completed_legs,
			("seed=%d: isolated history.jsonl count %d ~= %d"):format(seed, #hist_recs, #state.completed_legs))
		for idx, hrec in hist_recs do
			local srec = state.completed_legs[idx]
			assert(hrec.leg == srec.leg and hrec.stop_reason == srec.stop_reason,
				("seed=%d: history.jsonl mismatch at index %d"):format(seed, idx))
		end

		local best_ev = climb.eval("best")
		assert(best_ev.ok and best_ev.score ~= nil and math.abs(best_ev.score - state.incumbent_score) < 1e-6,
			("seed=%d: isolated best eval mismatch"):format(seed))
		local ws_ev = climb.eval("workspace")
		assert(ws_ev.ok and ws_ev.score ~= nil and math.abs(ws_ev.score - state.incumbent_score) < 1e-6,
			("seed=%d: isolated workspace eval mismatch"):format(seed))

		assert(sim.stats().active_children == 0, ("seed=%d: isolated leaked active children"):format(seed))
		assert(live_evals == 0, ("seed=%d: isolated leaked live evals"):format(seed))
		assert(peak_evals <= max_concurrent_evals, ("seed=%d: isolated peak_evals exceeded limit"):format(seed))
		assert_clean_scratch(sim, seed, "isolated_budget")

		return {
			legs = #state.completed_legs,
			evals = total_evals,
			isolated_stalls = state.islands[2].consecutive_stalls,
			budget_cutoffs = budget_cutoffs,
			req_cutoffs = if use_usd_budget then 0 else budget_cutoffs,
			usd_cutoffs = if use_usd_budget then budget_cutoffs else 0,
			virtual_secs = sim.now(),
		}
	end)

	if not ok then
		error(("climb_dst isolated_budget failed on seed=%d: %s\n%s"):format(seed, tostring(result), sim.dump(40)), 0)
	end
	return { hash = sim.hash(), info = result }
end

local function run_timeout_cleanup_scenario(engine: any, sources: any, seed: number)
	local direction = if seed % 2 == 0 then "minimize" else "maximize"
	local force_coord_stop = (seed % 2 == 0)
	local max_concurrent_evals = 1
	local eval_timeout_secs = 1
	local leg_max_seconds = 2.8
	local live_evals = 0
	local peak_evals = 0
	local total_evals = 0
	local eval_timeouts_triggered = 0
	local worker_saw_eval_timeout = false
	local stopped_mid_eval = false
	local last_trace_idx = 0
	local mktemp_seq = { n = 0 }
	local proc_island: { [number]: number } = {}
	local sim_ref: any = nil

	local sim = engine.new({
		seed = seed + 2718,
		max_ticks = 2000000,
		sources = sources,
		on_tick = function(s: any)
			local tr = s.trace
			while last_trace_idx < #tr do
				last_trace_idx += 1
				if tr[last_trace_idx].kind == "stop" and live_evals > 0 then
					stopped_mid_eval = true
				end
			end
		end,
		on_sh = function(_proc: any, command: any, opts: any, _rng: any): { [string]: any }?
			if force_coord_stop and type(command) == "table" and command[1] == "mkdir" then
				local target = tostring(command[#command] or "")
				if target:find("/climb%-ipc$") then
					sim_ref.vfs.ensure_dir(target)
					return { out = "", code = 0, latency_ticks = 10 }
				end
			end
			if type(command) == "string" then
				local cmd: string = command
				if cmd == "sim-eval" then
					assert(opts ~= nil and opts.timeout == eval_timeout_secs,
						("seed=%d: expected eval timeout=%d, got %s"):format(seed, eval_timeout_secs, tostring(opts and opts.timeout)))
					live_evals += 1
					total_evals += 1
					if live_evals > peak_evals then
						peak_evals = live_evals
					end
					if live_evals > max_concurrent_evals then
						error(("seed=%d: timeout_cleanup concurrent evals %d > %d"):format(
							seed, live_evals, max_concurrent_evals), 0)
					end
					local vdir = tostring(opts.cwd or "")
					local raw_sol = sim_ref.vfs.read(vdir .. "/solution.txt") or "100"
					local score = tonumber(raw_sol:match("%-?%d+%.?%d*")) or 100
					local on_done = function()
						live_evals -= 1
					end
					if raw_sol:find("trigger%-eval%-timeout") then
						eval_timeouts_triggered += 1
						return {
							latency_ticks = 260,
							out = "still running...",
							err = "",
							code = 0,
							on_done = on_done,
						}
					end
					local lat = if raw_sol:find("long%-eval") then 75 else 5
					return {
						latency_ticks = lat,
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
		on_post = function(proc: any, _endpoint: string, body: string, _opts: any, _rng: any): { [string]: any }
			local decoded: any = real_json.decode(body)
			local input_steps = if type(decoded) == "table" and type(decoded.input) == "table" then decoded.input else {}
			local results_so_far = count_function_results(input_steps)
			local pid: number = proc.id
			local existing_isl = proc_island[pid]
			local isl_id: number
			if existing_isl == nil then
				local raw_sol = sim_ref.vfs.read(proc.cwd .. "/solution.txt") or "100 #island=1"
				isl_id = tonumber(raw_sol:match("#island=(%d+)")) or 1
				proc_island[pid] = isl_id
			else
				isl_id = existing_isl
			end

			if isl_id == 1 then
				if results_so_far == 0 then
					local val = if direction == "minimize" then 90 else 110
					local code = ("write('solution.txt', '%d #island=1 trigger-eval-timeout\\n') local ok, r = pcall(climb_eval) return ok and tostring(r.score) or tostring(r)"):format(val)
					return {
						latency_ticks = 3,
						status = 200,
						text = engine.make_reply({
							{ type = "function_call", id = ("tc-1-%d"):format(pid), name = "lua", arguments = { code = code } },
						}, "requires_action", 300, 40),
					}
				elseif results_so_far == 1 then
					local prev_out = last_function_result_text(input_steps)
					if prev_out:find("evaluator timed out after 1s", 1, true) then
						worker_saw_eval_timeout = true
					end
					local val = if direction == "minimize" then 70 else 130
					local code = ("write('solution.txt', '%d #island=1 fast\\n') local ok, r = pcall(climb_eval) return ok and tostring(r.score) or tostring(r)"):format(val)
					return {
						latency_ticks = 3,
						status = 200,
						text = engine.make_reply({
							{ type = "function_call", id = ("tc-2-%d"):format(pid), name = "lua", arguments = { code = code } },
						}, "requires_action", 400, 40),
					}
				end
				return {
					latency_ticks = 2,
					status = 200,
					text = engine.make_reply({
						{ type = "model_output", content = { { type = "text", text = "recovered after eval timeout" } } },
					}, "completed", 450, 25),
				}
			end

			if results_so_far == 0 then
				local val = if direction == "minimize" then 85 else 115
				local code = ("write('solution.txt', '%d #island=2\\n') local ok, r = pcall(climb_eval) return ok and tostring(r.score) or tostring(r)"):format(val)
				return {
					latency_ticks = 5,
					status = 200,
					text = engine.make_reply({
						{ type = "function_call", id = ("tc-3-%d"):format(pid), name = "lua", arguments = { code = code } },
					}, "requires_action", 300, 40),
				}
			end
			local val = if direction == "minimize" then 80 else 120
			local code = ("write('solution.txt', '%d #island=2 long-eval\\n') local ok, r = pcall(climb_eval) return ok and tostring(r.score) or tostring(r)"):format(val)
			return {
				latency_ticks = 80,
				status = 200,
				text = engine.make_reply({
					{ type = "function_call", id = ("tc-4-%d-%d"):format(pid, results_so_far), name = "lua", arguments = { code = code } },
				}, "requires_action", 400, 40),
			}
		end,
	})
	sim_ref = sim

	sim.vfs.write("/sim/project/solution.txt", "100\n", true)
	sim.vfs.write("/sim/seeds/island-1/solution.txt", "100 #island=1\n", true)
	sim.vfs.write("/sim/seeds/island-2/solution.txt", "100 #island=2\n", true)

	local ok, result = sim.run(function()
		local loop = sim.load_loop()
		local climb = load_climb(sim, loop)

		climb.init({
			goal = "Eval and leg timeout cleanup",
			keep = { "solution.txt" },
			eval = "sim-eval",
			direction = direction,
			min_score = 0,
			max_score = 1000,
			eval_timeout_secs = eval_timeout_secs,
		})

		local summary = climb.run({
			workers = 2,
			swarm_mode = "isolated",
			seed_dirs = { "/sim/seeds/island-1", "/sim/seeds/island-2" },
			max_legs = 2,
			leg_max_seconds = leg_max_seconds,
			max_concurrent_evals = max_concurrent_evals,
			referee = false,
			apply = true,
		})

		local state_raw = assert(sim.vfs.read("/sim/project/.hx/climb/state.json"), "missing state.json")
		local state: any = real_json.decode(state_raw)
		assert(summary.completed_legs == 2 and #state.completed_legs == 2,
			("seed=%d: timeout_cleanup expected 2 legs, got %d"):format(seed, #state.completed_legs))
		assert(eval_timeouts_triggered == 1,
			("seed=%d: expected 1 real eval timeout, got %d"):format(seed, eval_timeouts_triggered))
		assert(worker_saw_eval_timeout,
			("seed=%d: worker never received evaluator timed out error"):format(seed))

		local completed_count = 0
		local timed_out_count = 0
		for _, rec in state.completed_legs do
			if rec.island == 1 then
				assert(rec.stop_reason == "completed",
					("seed=%d: island 1 expected completed, got %s"):format(seed, tostring(rec.stop_reason)))
				completed_count += 1
			elseif rec.island == 2 then
				assert(rec.stop_reason == "timed_out",
					("seed=%d: island 2 expected timed_out, got %s"):format(seed, tostring(rec.stop_reason)))
				timed_out_count += 1
			end
		end
		assert(completed_count == 1 and timed_out_count == 1,
			("seed=%d: unexpected completed=%d timed_out=%d"):format(seed, completed_count, timed_out_count))

		if force_coord_stop then
			assert(count_trace_kind(sim, "stop") >= 1,
				("seed=%d: expected coordinator host.stop on leg timeout"):format(seed))
			assert(stopped_mid_eval,
				("seed=%d: expected host.stop to fire while eval was in flight"):format(seed))
		end

		local expected_best = if direction == "minimize" then 70 else 130
		assert(math.abs(state.incumbent_score - expected_best) < 1e-6,
			("seed=%d: timeout_cleanup incumbent=%s expected=%d"):format(seed, tostring(state.incumbent_score), expected_best))
		local hist_raw = assert(sim.vfs.read("/sim/project/.hx/climb/history.jsonl"), "missing history.jsonl")
		local hist_lines = 0
		for ln in hist_raw:gmatch("[^\n]+") do
			if ln:find("%S") then
				hist_lines += 1
			end
		end
		assert(hist_lines == #state.completed_legs,
			("seed=%d: timeout_cleanup history.jsonl lines %d ~= %d"):format(seed, hist_lines, #state.completed_legs))
		local best_ev = climb.eval("best")
		assert(best_ev.ok and best_ev.score ~= nil and math.abs(best_ev.score - state.incumbent_score) < 1e-6,
			("seed=%d: timeout_cleanup best eval mismatch"):format(seed))

		assert(sim.stats().active_children == 0, ("seed=%d: timeout_cleanup leaked active children"):format(seed))
		assert(live_evals == 0, ("seed=%d: timeout_cleanup leaked live evals"):format(seed))
		assert(peak_evals <= max_concurrent_evals, ("seed=%d: timeout_cleanup peak_evals exceeded limit"):format(seed))
		assert_clean_scratch(sim, seed, "timeout_cleanup")

		return {
			legs = #state.completed_legs,
			evals = total_evals,
			eval_timeouts = eval_timeouts_triggered,
			leg_timeouts = timed_out_count,
			mid_eval_stops = if stopped_mid_eval then 1 else 0,
			virtual_secs = sim.now(),
		}
	end)

	if not ok then
		error(("climb_dst timeout_cleanup failed on seed=%d: %s\n%s"):format(seed, tostring(result), sim.dump(40)), 0)
	end
	return { hash = sim.hash(), info = result }
end

local function run_referee_trigger_scenario(engine: any, sources: any, seed: number, mode: "token" | "wall")
	local direction = if seed % 2 == 0 then "minimize" else "maximize"
	local referee_calls = 0
	local referee_call_times: { number } = {}
	local worker_completed_turns = 0
	local live_evals = 0
	local total_evals = 0
	local mktemp_seq = { n = 0 }
	local sim_ref: any = nil

	local sim = engine.new({
		seed = seed + (if mode == "token" then 4111 else 5227),
		max_ticks = 2000000,
		sources = sources,
		on_sh = function(_proc: any, command: any, opts: any, _rng: any): { [string]: any }?
			if type(command) == "string" then
				local cmd: string = command
				if cmd == "sim-eval" then
					live_evals += 1
					total_evals += 1
					local vdir = tostring(opts.cwd or "")
					local raw_sol = sim_ref.vfs.read(vdir .. "/solution.txt") or "100"
					local score = tonumber(raw_sol:match("%-?%d+%.?%d*")) or 100
					local on_done = function()
						live_evals -= 1
					end
					return {
						latency_ticks = if mode == "token" then 6 else 30,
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
		on_post = function(proc: any, _endpoint: string, body: string, _opts: any, _rng: any): { [string]: any }
			local decoded: any = real_json.decode(body)
			local sys = tostring(decoded.system_instruction or "")
			local input_steps = if type(decoded) == "table" and type(decoded.input) == "table" then decoded.input else {}
			local results_so_far = count_function_results(input_steps)

			if sys == "Respond with ONLY valid JSON." then
				referee_calls += 1
				local now_t: number = sim_ref.now()
				table.insert(referee_call_times, now_t)
				if referee_calls == 1 then
					return {
						latency_ticks = 2,
						status = 200,
						text = engine.make_reply({
							{ type = "model_output", content = { { type = "text", text = '{"decision":"CONTINUE","plateau_score":25,"reason":"still exploring"}' } } },
						}, "completed", 120, 20),
					}
				end
				return {
					latency_ticks = 2,
					status = 200,
					text = engine.make_reply({
						{ type = "model_output", content = { { type = "text", text = '{"decision":"RESET","plateau_score":91,"reason":"stalled"}' } } },
					}, "completed", 120, 20),
				}
			end

			if results_so_far >= 16 then
				worker_completed_turns += 1
				return {
					latency_ticks = 2,
					status = 200,
					text = engine.make_reply({
						{ type = "model_output", content = { { type = "text", text = "fallback end" } } },
					}, "completed", 500, 20),
				}
			end

			local ctx_tokens = if mode == "token" then 400 + results_so_far * 600 else 500
			local lat = if mode == "token" then 6 else 45
			local cand = if direction == "minimize"
				then math.max(10, 100 - (results_so_far + 1) * 5)
				else math.min(900, 100 + (results_so_far + 1) * 5)
			local code = ("write('solution.txt', '%d\\n') local ok, r = pcall(climb_eval) return ok and tostring(r.score) or tostring(r)"):format(cand)
			return {
				latency_ticks = lat,
				status = 200,
				text = engine.make_reply({
					{
						type = "function_call",
						id = ("rt-%s-%d-%d"):format(mode, proc.id, results_so_far + 1),
						name = "lua",
						arguments = { code = code },
					},
				}, "requires_action", ctx_tokens, 35),
			}
		end,
	})
	sim_ref = sim

	sim.vfs.write("/sim/project/solution.txt", "100\n", true)

	local ok, result = sim.run(function()
		local loop = sim.load_loop()
		local climb = load_climb(sim, loop)

		climb.init({
			goal = "Explicit referee trigger " .. mode,
			keep = { "solution.txt" },
			eval = "sim-eval",
			direction = direction,
			min_score = 0,
			max_score = 1000,
			eval_timeout_secs = 15,
		})

		climb.run({
			workers = 1,
			swarm_mode = "greedy",
			max_legs = 1,
			leg_max_requests = 40,
			referee = true,
			plateau_threshold = 80,
			min_calls_before_referee = 2,
			referee_wall_secs = if mode == "token" then 99999 else 2,
			context_window = 20000,
			apply = true,
		})

		local state_raw = assert(sim.vfs.read("/sim/project/.hx/climb/state.json"), "missing state.json")
		local state: any = real_json.decode(state_raw)
		assert(#state.completed_legs == 1,
			("seed=%d [%s]: expected 1 completed leg"):format(seed, mode))
		local rec = state.completed_legs[1]
		assert(rec.stop_reason == "plateau_reset",
			("seed=%d [%s]: expected plateau_reset, got %s"):format(seed, mode, tostring(rec.stop_reason)))
		assert(rec.turns == 1 and worker_completed_turns == 0,
			("seed=%d [%s]: expected mid-turn trigger before turn completion (turns=%d completed=%d)"):format(
				seed, mode, rec.turns, worker_completed_turns))
		assert(#rec.referee_checks >= 2,
			("seed=%d [%s]: expected >= 2 referee checks, got %d"):format(seed, mode, #rec.referee_checks))
		local last_chk = rec.referee_checks[#rec.referee_checks]
		assert(last_chk.decision == "RESET" and last_chk.plateau_score >= 80,
			("seed=%d [%s]: final referee check was not a gated RESET"):format(seed, mode))

		if mode == "token" then
			assert(sim.now() < 100,
				("seed=%d [token]: virtual time %s unexpectedly large"):format(seed, tostring(sim.now())))
			assert(rec.referee_checks[1].live_context_tokens >= 1000,
				("seed=%d [token]: first referee ctx %d < 1000"):format(seed, rec.referee_checks[1].live_context_tokens))
			local ctx_delta = rec.referee_checks[2].live_context_tokens - rec.referee_checks[1].live_context_tokens
			assert(ctx_delta >= 1000,
				("seed=%d [token]: referee ctx delta %d < 1000"):format(seed, ctx_delta))
		else
			for idx, chk in rec.referee_checks do
				assert(chk.live_context_tokens == 500,
					("seed=%d [wall]: check %d ctx=%d expected flat 500"):format(seed, idx, chk.live_context_tokens))
			end
			local t1 = referee_call_times[1]
			local t2 = referee_call_times[2]
			assert(t1 ~= nil and t2 ~= nil and (t2 - t1) >= 2.0 - 1e-6,
				("seed=%d [wall]: referee wall interval too short"):format(seed))
		end

		local best_ev = climb.eval("best")
		assert(best_ev.ok and best_ev.score ~= nil and math.abs(best_ev.score - state.incumbent_score) < 1e-6,
			("seed=%d [%s]: best eval mismatch"):format(seed, mode))
		assert(sim.stats().active_children == 0, ("seed=%d [%s]: leaked active children"):format(seed, mode))
		assert(live_evals == 0, ("seed=%d [%s]: leaked live evals"):format(seed, mode))
		assert_clean_scratch(sim, seed, "referee_" .. mode)

		return {
			legs = #state.completed_legs,
			evals = total_evals,
			token_triggers = if mode == "token" then #rec.referee_checks else 0,
			wall_triggers = if mode == "wall" then #rec.referee_checks else 0,
			virtual_secs = sim.now(),
		}
	end)

	if not ok then
		error(("climb_dst referee_%s failed on seed=%d: %s\n%s"):format(mode, seed, tostring(result), sim.dump(40)), 0)
	end
	return { hash = sim.hash(), info = result }
end

local function run_hooks_and_suffixes_scenario(engine: any, sources: any, seed: number): { hash: string, virtual_secs: number }
	local mktemp_seq = { n = 0 }
	local seen_purposes: { [string]: number } = {}
	local saw_worker_suffix = false
	local saw_referee_suffix = false
	local sim_ref: any = nil

	local sim = engine.new({
		seed = seed + 4401,
		sources = sources,
		on_sh = function(_proc: any, command: any, opts: any): { [string]: any }?
			if type(command) ~= "string" then
				return nil
			end
			if command == "sim-eval" then
				local vdir = tostring((opts and opts.cwd) or "")
				local content = sim_ref.vfs.read(vdir .. "/solution.txt") or ""
				local score = tonumber(content:match("(%d+)")) or 0
				return { out = ("SCORE: %d\n"):format(score), err = "", code = 0, latency_ticks = 2 }
			end
			return handle_climb_plumbing_sh(sim_ref, command, mktemp_seq)
		end,
		on_post = function(proc: any, _ep: string, body: string)
			local decoded: any = real_json.decode(body)
			local steps = if type(decoded) == "table" and type(decoded.input) == "table" then decoded.input else {}
			local first_text = extract_first_user_text(steps)
			if first_text:find("Decide whether this autonomous problem-solving session should CONTINUE or RESET", 1, true) then
				if first_text:find("CUSTOM_REFEREE_HINT", 1, true) then
					saw_referee_suffix = true
				end
				return {
					latency_ticks = 1,
					status = 200,
					text = engine.make_reply({
						{ type = "model_output", content = { { type = "text", text = '{"decision":"RESET","plateau_score":95,"reason":"done"}' } } },
					}, "completed", 100, 20),
				}
			end
			if first_text:find("RUN_WORKER_HINT", 1, true) then
				saw_worker_suffix = true
			end
			local done = count_function_results(steps)
			if done == 0 then
				return {
					latency_ticks = 2,
					status = 200,
					text = engine.make_reply({
						{
							type = "function_call",
							id = "hk-" .. tostring(proc.id),
							name = "lua",
							arguments = {
								code = "local s = assert(read('solution.txt')) assert(not s:find('STRIP_ME', 1, true), 'seed not sanitized: ' .. s) write('solution.txt', '150\\nSTRIP_ME\\n') return climb_eval().score",
							},
						},
					}, "requires_action", 500, 30),
				}
			end
			return {
				latency_ticks = 2,
				status = 200,
				text = engine.make_reply({
					{ type = "model_output", content = { { type = "text", text = "finished" } } },
				}, "completed", 500, 20),
			}
		end,
	})
	sim_ref = sim
	sim.vfs.write("/sim/project/solution.txt", "100\nSTRIP_ME\n", true)

	local ok, err = sim.run(function()
		local loop = sim.load_loop()
		local bad_ok = pcall(load_climb, sim, loop, { unknown_opt = true })
		assert(not bad_ok, "climb.bind must reject unknown option")
		local climb = load_climb(sim, loop, {
			on_overlay = function(dest_root: string, keep: { string }, purpose: string)
				seen_purposes[purpose] = (seen_purposes[purpose] or 0) + 1
				if purpose == "seed" or purpose == "checkpoint" then
					for _, rel in keep do
						local p = dest_root .. "/" .. rel
						local raw = sim.host.read(p)
						if raw then
							sim.host.write(p, (raw:gsub("STRIP_ME\n?", "")))
						end
					end
				end
			end,
		})
		climb.init({
			goal = "Test hooks",
			keep = { "solution.txt" },
			eval = "sim-eval",
			direction = "maximize",
			worker_prompt_suffix = "INIT_WORKER_HINT",
			referee_prompt_suffix = "CUSTOM_REFEREE_HINT",
		})
		local best_after_init = assert(sim.vfs.read("/sim/project/.hx/climb/best/solution.txt"))
		assert(not best_after_init:find("STRIP_ME", 1, true), "checkpoint overlay hook did not run")
		local run_res = climb.run({
			workers = 1,
			max_legs = 1,
			leg_max_requests = 10,
			referee = true,
			min_calls_before_referee = 1,
			worker_prompt_suffix = "RUN_WORKER_HINT",
			apply = true,
		})
		assert(run_res.incumbent_score == 150)
		assert(saw_worker_suffix, "run worker_prompt_suffix missing from worker prompt")
		assert(saw_referee_suffix, "plan referee_prompt_suffix missing from referee prompt")
		assert((seen_purposes.stage or 0) > 0 and (seen_purposes.checkpoint or 0) > 0)
		assert((seen_purposes.seed or 0) > 0 and (seen_purposes.apply or 0) > 0)
		local applied = assert(sim.vfs.read("/sim/project/solution.txt"))
		assert(not applied:find("STRIP_ME", 1, true), "applied best should come from sanitized checkpoint")
	end)
	assert(ok, ("climb_dst hooks seed=%d: %s"):format(seed, tostring(err)))
	return { hash = sim.hash(), virtual_secs = sim.now() }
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
	local total_isolated_stalls = 0
	local total_budget_cutoffs = 0
	local total_req_cutoffs = 0
	local total_usd_cutoffs = 0
	local total_eval_timeouts = 0
	local total_leg_timeouts = 0
	local total_mid_eval_stops = 0
	local total_token_referee_triggers = 0
	local total_wall_referee_triggers = 0
	local total_virtual_secs = 0
	for i = 1, #seeds do
		local seed = seeds[i]
		local ref_mode: "token" | "wall" = if seed % 2 == 0 then "token" else "wall"
		local run_ib = i <= 3 or (i % 3 == 1)
		local run_tc = i <= 3 or (i % 3 == 2)
		local run_rt = i <= 3 or (i % 3 == 0)
		local g1 = run_greedy_swarm_scenario(engine, sources, seed)
		local c1 = run_crash_resume_scenario(engine, sources, seed)
		local ib1: any = if run_ib then run_isolated_budget_scenario(engine, sources, seed) else nil
		local tc1: any = if run_tc then run_timeout_cleanup_scenario(engine, sources, seed) else nil
		local rt1: any = if run_rt then run_referee_trigger_scenario(engine, sources, seed, ref_mode) else nil
		local hk1: any = if i <= 3 then run_hooks_and_suffixes_scenario(engine, sources, seed) else nil
		if i <= 3 then
			local g2 = run_greedy_swarm_scenario(engine, sources, seed)
			local c2 = run_crash_resume_scenario(engine, sources, seed)
			local ib2 = run_isolated_budget_scenario(engine, sources, seed)
			local tc2 = run_timeout_cleanup_scenario(engine, sources, seed)
			local rt2 = run_referee_trigger_scenario(engine, sources, seed, ref_mode)
			local hk2 = run_hooks_and_suffixes_scenario(engine, sources, seed)
			if hk1.hash ~= hk2.hash then
				error(("climb_dst hooks nondeterministic replay on seed=%d: %s ~= %s"):format(
					seed, hk1.hash, hk2.hash), 0)
			end
			if g1.hash ~= g2.hash then
				error(("climb_dst greedy nondeterministic replay on seed=%d: %s ~= %s"):format(
					seed, g1.hash, g2.hash), 0)
			end
			if c1.hash ~= c2.hash then
				error(("climb_dst crash_resume nondeterministic replay on seed=%d: %s ~= %s"):format(
					seed, c1.hash, c2.hash), 0)
			end
			if ib1.hash ~= ib2.hash then
				error(("climb_dst isolated_budget nondeterministic replay on seed=%d: %s ~= %s"):format(
					seed, ib1.hash, ib2.hash), 0)
			end
			if tc1.hash ~= tc2.hash then
				error(("climb_dst timeout_cleanup nondeterministic replay on seed=%d: %s ~= %s"):format(
					seed, tc1.hash, tc2.hash), 0)
			end
			if rt1.hash ~= rt2.hash then
				error(("climb_dst referee_%s nondeterministic replay on seed=%d: %s ~= %s"):format(
					ref_mode, seed, rt1.hash, rt2.hash), 0)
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
		if ib1 then
			total_legs += ib1.info.legs
			total_evals += ib1.info.evals
			total_isolated_stalls += ib1.info.isolated_stalls
			total_budget_cutoffs += ib1.info.budget_cutoffs
			total_req_cutoffs += ib1.info.req_cutoffs
			total_usd_cutoffs += ib1.info.usd_cutoffs
			total_virtual_secs += ib1.info.virtual_secs
		end
		if tc1 then
			total_legs += tc1.info.legs
			total_evals += tc1.info.evals
			total_faults += tc1.info.eval_timeouts
			total_eval_timeouts += tc1.info.eval_timeouts
			total_leg_timeouts += tc1.info.leg_timeouts
			total_mid_eval_stops += tc1.info.mid_eval_stops
			total_virtual_secs += tc1.info.virtual_secs
		end
		if rt1 then
			total_legs += rt1.info.legs
			total_evals += rt1.info.evals
			total_referee_calls += rt1.info.token_triggers + rt1.info.wall_triggers
			total_referee_resets += 1
			total_token_referee_triggers += rt1.info.token_triggers
			total_wall_referee_triggers += rt1.info.wall_triggers
			total_virtual_secs += rt1.info.virtual_secs
		end
	end
	if #seeds >= 10 then
		assert(total_referee_calls > 0, "climb_dst: referee was never invoked across seeds")
		assert(total_referee_resets > 0, "climb_dst: referee never triggered plateau_reset across seeds")
		assert(total_early_fails > 0, "climb_dst: startup-failure backoff retry was never triggered across seeds")
		assert(total_isolated_stalls > 0, "climb_dst: isolated multi-island stall was never exercised across seeds")
		assert(total_budget_cutoffs > 0, "climb_dst: budget_reached cutoff was never exercised across seeds")
		assert(total_req_cutoffs > 0, "climb_dst: max_requests budget cutoff was never exercised across seeds")
		assert(total_usd_cutoffs > 0, "climb_dst: budget_usd cutoff was never exercised across seeds")
		assert(total_eval_timeouts > 0, "climb_dst: real eval timeout was never exercised across seeds")
		assert(total_leg_timeouts > 0, "climb_dst: leg timed_out cleanup was never exercised across seeds")
		assert(total_mid_eval_stops > 0, "climb_dst: mid-eval host.stop cleanup was never exercised across seeds")
		assert(total_token_referee_triggers > 0, "climb_dst: token-interval referee trigger was never exercised across seeds")
		assert(total_wall_referee_triggers > 0, "climb_dst: wall-clock referee trigger was never exercised across seeds")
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
