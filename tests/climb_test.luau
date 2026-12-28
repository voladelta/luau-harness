local loop = assert(host.load(host.default_loop, "=loop"))()
host.quiet = true

local here = (debug.info(1, "s"):gsub("[^/]*$", ""))
local checks = assert(host.load(assert(host.read(here .. "check.luau")), "=" .. here .. "check.luau"))()
local check, has = checks.check, checks.has

local climb = assert(host.load(host.extensions._climb, "=hx/ext/_climb"))()

check("parse_direction min", climb.parse_direction("min"), "minimize")
check("parse_direction MAXIMIZE", climb.parse_direction(" MAXIMIZE "), "maximize")
check("parse_direction bad", pcall(climb.parse_direction, "sideways"), false)
check("parse_swarm_mode greedy", climb.parse_swarm_mode("greedy"), "greedy")
check("parse_swarm_mode isolated", climb.parse_swarm_mode("isolated"), "isolated")
check("parse_swarm_mode bad", pcall(climb.parse_swarm_mode, "chatty"), false)
check("comparator minimize", climb.comparator_phrase("minimize"), "below")
check("comparator maximize", climb.comparator_phrase("maximize"), "above")

check("is_better min true", climb.is_better("minimize", 99.5, 100), true)
check("is_better min tie", climb.is_better("minimize", 100, 100), false)
check("is_better max true", climb.is_better("maximize", 100.5, 100), true)
check("is_better max false", climb.is_better("maximize", 99, 100), false)
check("is_better nan", climb.is_better("minimize", 0 / 0, 100), false)

check("format_score int", climb.format_score(448.0), "448")
check("format_score frac", climb.format_score(12.345000), "12.345")

check("validate_keep_path normalizes", climb.validate_keep_path("./src/sched.py"), "src/sched.py")
check("validate_keep_path rejects abs", pcall(climb.validate_keep_path, "/etc/passwd"), false)
check("validate_keep_path rejects parent", pcall(climb.validate_keep_path, "../a.py"), false)
check("validate_keep_path rejects .git", pcall(climb.validate_keep_path, ".git/config"), false)
check("validate_keep_path rejects .hx", pcall(climb.validate_keep_path, ".hx/plan.json"), false)

check("parse_score SCORE:", climb.parse_score("ok\nSCORE: 448\n"), 448)
check("parse_score CLIMB_SCORE=", climb.parse_score("CLIMB_SCORE=12.5,\n"), 12.5)
check("parse_score NANOCLIMB_SCORE=", climb.parse_score("NANOCLIMB_SCORE=873\n"), 873)
check("parse_score json", climb.parse_score('info\n{"score": 91.25}\n'), 91.25)
check("parse_score bare last line", climb.parse_score("line1\n42.5\n"), 42.5)
check("parse_score prefers last tagged", climb.parse_score("SCORE: 100\nSCORE: 88\n"), 88)
check("parse_score rejects text", climb.parse_score("no numbers here\n"), nil)

local obj = climb.extract_json_object('prefix {"a": 1} middle ```json\n{"target": 400, "direction": "below"}\n```')
check("extract_json_object picks last valid", obj and obj.target, 400)
check("extract_json_object nil on garbage", climb.extract_json_object("no braces"), nil)

check("tier serial fresh", climb.select_hint_tier(1, 1, 0, false), "medium")
check("tier serial stalled", climb.select_hint_tier(1, 2, 1, false), "tight")
check("tier parallel slot 1 wave 1", climb.select_hint_tier(1, 1, 0, true), "medium")
check("tier parallel slot 2 wave 1", climb.select_hint_tier(2, 1, 0, true), "bold")
check("tier parallel slot 3 wave 1", climb.select_hint_tier(3, 1, 0, true), "tight")
check("tier parallel stall 1 slot 1", climb.select_hint_tier(1, 1, 1, true), "tight")
check("tier parallel stall 1 slot 2", climb.select_hint_tier(2, 1, 1, true), "medium")
check("tier parallel stall 2 always tight", climb.select_hint_tier(2, 1, 2, true), "tight")

local sample_plan = {
	goal = "Minimize cycles",
	keep = { "schedule.py" },
	eval_command = "python3 eval.py",
	direction = "minimize",
	unit = "cycles",
	baseline_score = 448,
	hint_first_leg = false,
	targets = { 300, 200 },
	eval_timeout_secs = 60,
}
check("select_target leg 0 unhinted", climb.select_target(sample_plan, 0, 448).kind, "unhinted")
sample_plan.hint_first_leg = true
local milestone = climb.select_target(sample_plan, 0, 448)
check("select_target milestone kind", milestone.kind, "milestone")
check("select_target milestone value", milestone.value, 300)
check("select_target skips near rung (<25% left)", climb.select_target(sample_plan, 1, 310).value, 200)
check("select_target past all rungs -> dynamic", climb.select_target(sample_plan, 2, 180).kind, "dynamic")

check("fallback min tight", climb.fallback_stretch_target("minimize", 100, "tight"), 98)
check("fallback min medium", climb.fallback_stretch_target("minimize", 100, "medium"), 95)
check("fallback min bold", climb.fallback_stretch_target("minimize", 100, "bold"), 91)
check("fallback max medium", climb.fallback_stretch_target("maximize", 100, "medium"), 105)

check("headroom 0", climb.min_context_tokens_before_referee(200000, 0), 0)
check("headroom 1", climb.min_context_tokens_before_referee(200000, 1), 20000)
check("headroom 4", climb.min_context_tokens_before_referee(200000, 4), 80000)
check("headroom capped at 4", climb.min_context_tokens_before_referee(200000, 9), 80000)

local many_evals = {}
for i = 1, 20 do
	table.insert(many_evals, { score = 500 - i * 5, improved = (i % 4 == 0), elapsed_secs = i * 30 })
end
local steps = {}
for i = 1, 22 do
	table.insert(steps, {
		note = "note " .. tostring(i),
		tool = "lua",
		command_summary = if i % 3 == 0 then "write('schedule.py', '...')" else "bash('run')",
		output_summary = "ok " .. tostring(i),
		is_code_write = (i % 3 == 0),
		at_secs = i * 10,
		duration_secs = if i == 22 then nil else 2.5,
	})
end
local ref_prompt = climb.build_referee_prompt(sample_plan, 448, many_evals, steps, 400)
has("referee prompt gate 1", ref_prompt, "Beyond initial exploration")
has("referee prompt gate 2", ref_prompt, "Locked into local tuning")
has("referee prompt keeps NEW BEST", ref_prompt, "[NEW BEST]")
has("referee prompt shows earlier milestones", ref_prompt, "Step 3 @")
has("referee prompt shows running step", ref_prompt, "running ")
has("referee prompt shows Thought", ref_prompt, "Thought: note 22")

local hint_prompt = climb.build_stretch_hint_prompt(sample_plan, { 448, 350 }, 350, "bold")
has("hint prompt bold tier", hint_prompt, "BOLD PARADIGM-SHIFT STRETCH")
has("hint prompt zero prose rule", hint_prompt, "NO algorithmic advice")

local worker_prompt = climb.build_worker_prompt(sample_plan, 350, 310)
has("worker prompt mentions target", worker_prompt, "below 310 cycles")
has("worker prompt mentions climb_eval", worker_prompt, "climb_eval()")

local orig_eval_py = [==[import os, sys
assert os.environ.get("CLIMB_VERIFY") == "1"
import solution
val = solution.value()
assert isinstance(val, (int, float)) and val >= 10
print(f"SCORE: {val}")
]==]

assert(host.write("eval.py", orig_eval_py))
assert(host.write("solution.py", "def value():\n    return 100\n"))
assert(host.write(".git/HEAD", "ref: refs/heads/main\n"))
assert(host.write(".hx/secret.txt", "do not leak"))

check("hash ignores whitespace",
	climb.hash_keep_files(".", { "solution.py" }) ~= "",
	true)
local h_base = climb.hash_keep_files(".", { "solution.py" })
assert(host.write("solution.py", "def  value():\n\n    return   100\n"))
check("hash identical after whitespace change", climb.hash_keep_files(".", { "solution.py" }), h_base)
assert(host.write("solution.py", "def value():\n    return 100\n"))

local api = climb.bind(loop)
local init_res = api.init({
	goal = "Minimize value() in solution.py",
	keep = { "solution.py" },
	eval = "python3 eval.py",
	direction = "minimize",
	unit = "pts",
	hint_first_leg = false,
	state_dir = ".hx/climb-test",
})
check("init baseline", init_res.plan.baseline_score, 100)
check("base strips .git", host.stat(".hx/climb-test/base/.git"), nil)
check("base strips .hx", host.stat(".hx/climb-test/base/.hx"), nil)

assert(host.write("helper_tmp.py", "X = 50\n"))
assert(host.write("solution.py", "import helper_tmp\ndef value():\n    return helper_tmp.X\n"))
local bad_eval = api.eval("workspace", ".hx/climb-test")
check("clean eval rejects non-keep helper dependency", bad_eval.ok, false)
assert(host.write("solution.py", "def value():\n    return 100\n"))
host.sh({ "rm", "-f", "helper_tmp.py" })

local good_cand = (host.env("TMPDIR") or "/tmp") .. "/climb-good-cand.py"
assert(host.write(good_cand, "def value():\n    return 55\n"))
local cand_eval = api.eval(good_cand, ".hx/climb-test")
check("clean eval scores external candidate file", cand_eval.ok and cand_eval.score == 55, true)
host.sh({ "rm", "-f", good_cand })

local function script_model_for_relay()
	local call_no = 0
	return function(system: string, req_steps: { any })
		local first = req_steps[1] and req_steps[1].content and req_steps[1].content[1] and req_steps[1].content[1].text or ""
		if system == "Respond with ONLY valid JSON." then
			if first:find("numeric stretch goal", 1, true) then
				return {
					status = "completed",
					steps = { { type = "model_output", content = { { type = "text", text = '{"target": 50, "direction": "below", "hint": "Push below 50."}' } } } },
					usage = { total_input_tokens = 120, total_cached_tokens = 0, total_output_tokens = 25, total_thought_tokens = 0 },
				}
			end
			return {
				status = "completed",
				steps = { { type = "model_output", content = { { type = "text", text = '{"plateau_score": 88, "decision": "RESET", "reason": "Locked into minor tuning."}' } } } },
				usage = { total_input_tokens = 200, total_cached_tokens = 0, total_output_tokens = 30, total_thought_tokens = 0 },
			}
		end
		call_no += 1
		local is_leg2 = first:find("current verified score: 70", 1, true) ~= nil
		if not is_leg2 then
			if call_no == 1 then
				return {
					status = "requires_action",
					steps = {
						{ type = "model_output", content = { { type = "text", text = "Trying initial improvement and leaving scratch file." } } },
						{
							type = "function_call",
							id = "c1",
							name = "lua",
							arguments = {
								code = [==[
write("sa_sweep.py", "print('leftover')")
write("solution.py", "def value():\n    return 70\n")
return climb_eval()
]==],
							},
						},
					},
					usage = { initial_input_tokens = 4000, total_input_tokens = 4000, total_cached_tokens = 0, total_output_tokens = 60, total_thought_tokens = 10 },
				}
			elseif call_no == 2 then
				return {
					status = "completed",
					steps = { { type = "model_output", content = { { type = "text", text = "Stopping early after one eval." } } } },
					usage = { initial_input_tokens = 4500, total_input_tokens = 4500, total_cached_tokens = 2000, total_output_tokens = 20, total_thought_tokens = 0 },
				}
			elseif call_no == 3 then
				return {
					status = "requires_action",
					steps = {
						{ type = "model_output", content = { { type = "text", text = "Continuing after host nudge." } } },
						{
							type = "function_call",
							id = "c3",
							name = "lua",
							arguments = { code = "return 'sweeping constants'" },
						},
					},
					usage = { initial_input_tokens = 16000, total_input_tokens = 16000, total_cached_tokens = 4000, total_output_tokens = 30, total_thought_tokens = 0 },
				}
			else
				return {
					status = "completed",
					steps = { { type = "model_output", content = { { type = "text", text = "Done leg 1." } } } },
					usage = { initial_input_tokens = 17000, total_input_tokens = 17000, total_cached_tokens = 4000, total_output_tokens = 20, total_thought_tokens = 0 },
				}
			end
		else
			if call_no == 1 then
				return {
					status = "requires_action",
					steps = {
						{ type = "model_output", content = { { type = "text", text = "Checking amnesia and improving to 40." } } },
						{
							type = "function_call",
							id = "l2c1",
							name = "lua",
							arguments = {
								code = [==[
assert(host.stat("sa_sweep.py") == nil, "amnesia violated: sa_sweep.py survived reset")
assert(host.stat(".git") == nil, "amnesia violated: .git present")
assert(host.stat(".hx") == nil, "amnesia violated: .hx present")
write("solution.py", "def value():\n    return 40\n")
return climb_eval()
]==],
							},
						},
					},
					usage = { initial_input_tokens = 5000, total_input_tokens = 5000, total_cached_tokens = 0, total_output_tokens = 50, total_thought_tokens = 0 },
				}
			elseif call_no == 2 then
				return {
					status = "requires_action",
					steps = {
						{
							type = "function_call",
							id = "l2c2",
							name = "lua",
							arguments = { code = "return 'second step'" },
						},
					},
					usage = { initial_input_tokens = 16000, total_input_tokens = 16000, total_cached_tokens = 0, total_output_tokens = 20, total_thought_tokens = 0 },
				}
			else
				return {
					status = "completed",
					steps = { { type = "model_output", content = { { type = "text", text = "Done leg 2." } } } },
					usage = { initial_input_tokens = 17000, total_input_tokens = 17000, total_cached_tokens = 0, total_output_tokens = 20, total_thought_tokens = 0 },
				}
			end
		end
	end
end

loop.request = script_model_for_relay()
local relay_res = api.run({
	state_dir = ".hx/climb-test",
	workers = 1,
	max_legs = 2,
	min_calls_before_referee = 2,
	context_window = 20000,
	plateau_threshold = 80,
	apply = true,
})
check("relay reached 40", relay_res.incumbent_score, 40)
check("relay ran 2 legs", relay_res.completed_legs, 2)
local best_eval = api.eval("workspace", ".hx/climb-test")
check("relay applied best to workspace", best_eval.ok and best_eval.score == 40, true)

local state_data = json.decode(assert(host.read(".hx/climb-test/state.json")))
check("leg 1 was continued past early exit", state_data.completed_legs[1].turns >= 2, true)
check("leg 1 stopped by plateau_reset", state_data.completed_legs[1].stop_reason, "plateau_reset")
check("leg 2 received dynamic stretch target 50", state_data.completed_legs[2].target_hint, 50)
check("leg 2 tier medium", state_data.completed_legs[2].hint_tier, "medium")

assert(host.write("solution.py", "def value():\n    return 100\n"))
api.init({
	goal = "Minimize value() in solution.py",
	keep = { "solution.py" },
	eval = "python3 eval.py",
	direction = "minimize",
	unit = "pts",
	state_dir = ".hx/climb-swarm",
})

local swarm_calls = 0
loop.request = function(system: string, req_steps: { any })
	local first = req_steps[1] and req_steps[1].content and req_steps[1].content[1] and req_steps[1].content[1].text or ""
	if system == "Respond with ONLY valid JSON." then
		if first:find("numeric stretch goal", 1, true) then
			return {
				status = "completed",
				steps = { { type = "model_output", content = { { type = "text", text = '{"target": 30, "direction": "below", "hint": "Go lower."}' } } } },
				usage = { total_input_tokens = 100, total_cached_tokens = 0, total_output_tokens = 15, total_thought_tokens = 0 },
			}
		end
		return {
			status = "completed",
			steps = { { type = "model_output", content = { { type = "text", text = '{"plateau_score": 90, "decision": "RESET", "reason": "Done."}' } } } },
			usage = { total_input_tokens = 100, total_cached_tokens = 0, total_output_tokens = 15, total_thought_tokens = 0 },
		}
	end
	swarm_calls += 1
	local inherited_60 = first:find("current verified score: 60", 1, true) ~= nil
	if swarm_calls == 1 then
		local target_val = if inherited_60 then 35 else 60
		return {
			status = "requires_action",
			steps = {
				{
					type = "function_call",
					id = "sc1",
					name = "lua",
					arguments = {
						code = ('write("solution.py", "def value():\\n    return %d\\n"); return climb_eval()'):format(target_val),
					},
				},
			},
			usage = { initial_input_tokens = 5000, total_input_tokens = 5000, total_cached_tokens = 0, total_output_tokens = 30, total_thought_tokens = 0 },
		}
	end
	return {
		status = "completed",
		steps = { { type = "model_output", content = { { type = "text", text = "Finished." } } } },
		usage = { initial_input_tokens = 6000, total_input_tokens = 6000, total_cached_tokens = 0, total_output_tokens = 10, total_thought_tokens = 0 },
	}
end

local swarm_res = api.run({
	state_dir = ".hx/climb-swarm",
	workers = 2,
	swarm_mode = "greedy",
	max_legs = 4,
	referee = false,
	apply = true,
})
check("greedy swarm propagated 60 -> 35", swarm_res.incumbent_score, 35)
check("greedy swarm ran 4 legs", swarm_res.completed_legs, 4)

local swarm_state = json.decode(assert(host.read(".hx/climb-swarm/state.json")))
local saw_tiers: { [string]: boolean } = {}
for _, rec in swarm_state.completed_legs do
	if rec.hint_tier then
		saw_tiers[rec.hint_tier] = true
	end
end
check("greedy swarm assigned hint tiers on post-leg1 legs", next(saw_tiers) ~= nil, true)

assert(host.write("solution.py", "def value():\n    return 100\n"))
api.init({
	goal = "Minimize value() in solution.py",
	keep = { "solution.py" },
	eval = "python3 eval.py",
	direction = "minimize",
	unit = "pts",
	state_dir = ".hx/climb-iso",
})
local iso_leg = 0
loop.request = function(system: string, req_steps: { any })
	if system == "Respond with ONLY valid JSON." then
		return {
			status = "completed",
			steps = { { type = "model_output", content = { { type = "text", text = '{"target": 50, "direction": "below", "hint": "Go lower."}' } } } },
			usage = { total_input_tokens = 80, total_cached_tokens = 0, total_output_tokens = 15, total_thought_tokens = 0 },
		}
	end
	iso_leg += 1
	if iso_leg == 1 then
		local first = req_steps[1] and req_steps[1].content and req_steps[1].content[1] and req_steps[1].content[1].text or ""
		local val = if first:find("current verified score: 100", 1, true) then 80 else 75
		return {
			status = "requires_action",
			steps = {
				{
					type = "function_call",
					id = "ic1",
					name = "lua",
					arguments = {
						code = ('write("solution.py", "def value():\\n    return %d\\n"); return climb_eval()'):format(val),
					},
				},
			},
			usage = { initial_input_tokens = 3000, total_input_tokens = 3000, total_cached_tokens = 0, total_output_tokens = 25, total_thought_tokens = 0 },
		}
	end
	return {
		status = "completed",
		steps = { { type = "model_output", content = { { type = "text", text = "Done." } } } },
		usage = { initial_input_tokens = 3200, total_input_tokens = 3200, total_cached_tokens = 0, total_output_tokens = 10, total_thought_tokens = 0 },
	}
end
local iso_res = api.run({
	state_dir = ".hx/climb-iso",
	workers = 2,
	swarm_mode = "isolated",
	max_legs = 2,
	referee = false,
	apply = false,
})
check("isolated mode ran 2 legs", iso_res.completed_legs, 2)
check("isolated mode tracked 2 islands", #iso_res.islands, 2)
check("apply=false left workspace at baseline", api.eval("workspace", ".hx/climb-iso").score, 100)
check("apply=false still saved best", api.eval("best", ".hx/climb-iso").score, 80)

assert(host.write("solution.py", "def value():\n    return 100\n"))
api.init({
	goal = "Minimize value() in solution.py",
	keep = { "solution.py" },
	eval = "python3 eval.py",
	direction = "minimize",
	unit = "pts",
	state_dir = ".hx/climb-stall",
})
loop.request = function(system: string)
	if system == "Respond with ONLY valid JSON." then
		return {
			status = "completed",
			steps = { { type = "model_output", content = { { type = "text", text = '{"target": 80, "direction": "below", "hint": "Go lower."}' } } } },
			usage = { total_input_tokens = 50, total_cached_tokens = 0, total_output_tokens = 10, total_thought_tokens = 0 },
		}
	end
	return {
		status = "completed",
		steps = { { type = "model_output", content = { { type = "text", text = "No change." } } } },
		usage = { initial_input_tokens = 2000, total_input_tokens = 2000, total_cached_tokens = 0, total_output_tokens = 10, total_thought_tokens = 0 },
	}
end
local stall_res = api.run({
	state_dir = ".hx/climb-stall",
	workers = 1,
	max_legs = 2,
	referee = false,
	apply = false,
})
local stall_state = json.decode(assert(host.read(".hx/climb-stall/state.json")))
check("stall test ran 2 legs", stall_res.completed_legs, 2)
check("stalled leg 1 increments pool_consecutive_stalls", stall_state.completed_legs[2].consecutive_stalls_at_start, 1)
check("stalled leg 2 steps down to tight tier", stall_state.completed_legs[2].hint_tier, "tight")
check("total stalls after 2 stalled legs", stall_state.pool_consecutive_stalls, 2)

assert(host.write("solution.py", "def value():\n    return 100\n"))
api.init({
	goal = "Minimize value() in solution.py",
	keep = { "solution.py" },
	eval = "python3 eval.py",
	direction = "minimize",
	unit = "pts",
	state_dir = ".hx/climb-empty-exit",
})
loop.request = function()
	return {
		status = "completed",
		steps = { { type = "model_output", content = { { type = "text", text = "Already optimal." } } } },
		usage = { initial_input_tokens = 2000, total_input_tokens = 2000, total_cached_tokens = 0, total_output_tokens = 10, total_thought_tokens = 0 },
	}
end
local empty_res = api.run({
	state_dir = ".hx/climb-empty-exit",
	workers = 1,
	max_legs = 1,
	leg_max_requests = 10,
	referee = true,
	apply = false,
})
check("empty consecutive exits stop early without burning leg_max_requests", empty_res.total_usage.requests, 2)

assert(host.write("solution.py", "def value():\n    return 100\n"))
api.init({
	goal = "Minimize value() in solution.py",
	keep = { "solution.py" },
	eval = "python3 eval.py",
	direction = "minimize",
	unit = "pts",
	state_dir = ".hx/climb-budget",
})
local budget_calls = 0
loop.request = function()
	budget_calls += 1
	return {
		status = "requires_action",
		steps = {
			{
				type = "function_call",
				id = "bc" .. tostring(budget_calls),
				name = "lua",
				arguments = { code = "host.sleep(0.15); return 'step'" },
			},
		},
		usage = { initial_input_tokens = 2000, total_input_tokens = 2000, total_cached_tokens = 0, total_output_tokens = 500, total_thought_tokens = 0 },
	}
end
local budget_res = api.run({
	state_dir = ".hx/climb-budget",
	workers = 1,
	max_legs = 5,
	leg_max_requests = 2,
	max_requests = 2,
	referee = false,
	apply = false,
})
local budget_state = json.decode(assert(host.read(".hx/climb-budget/state.json")))
check("budget cap stops after 1 leg", budget_res.completed_legs, 1)
check("budget cap records budget_reached", budget_state.completed_legs[1].stop_reason, "budget_reached")

assert(host.write("a.py", "A = 60\n"))
assert(host.write("b.py", "B = 40\n"))
assert(host.write("eval_multi.py", "import a, b\nprint('SCORE:', a.A + b.B)\n"))
local multi_init = api.init({
	goal = "Minimize A + B",
	keep = { "a.py", "b.py" },
	eval = "python3 eval_multi.py",
	direction = "minimize",
	state_dir = ".hx/climb-multi",
})
check("multi-file init baseline", multi_init.plan.baseline_score, 100)
local alt_b = (host.env("TMPDIR") or "/tmp") .. "/b.py"
assert(host.write(alt_b, "B = 15\n"))
local multi_ev = api.eval(alt_b, ".hx/climb-multi")
check("multi-file eval matches basename", multi_ev.ok and multi_ev.score == 75, true)
host.sh({ "rm", "-f", alt_b, "a.py", "b.py", "eval_multi.py" })

local leftovers = host.list(host.copies) or {}
local stray_legs = 0
for _, name in leftovers do
	if name:find("^climb%-leg%-") then
		stray_legs += 1
	end
end
check("no leftover leg directories in host.copies", stray_legs, 0)

host.sh({ "rm", "-rf", ".hx", ".git", "eval.py", "solution.py" })
checks.done("climb")
