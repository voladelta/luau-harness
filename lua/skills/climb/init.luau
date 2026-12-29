--!strict
return function(M: any)
	local load_climb: () -> any = assert(host.load(host.extensions._climb, "=hx/ext/_climb"))
	local climb_mod = load_climb()
	local api = climb_mod.bind(M)
	M.call_seconds = math.max(M.call_seconds or 600, 86400)
	table.insert(M.functions, {
		name = "climb",
		lead = true,
		usage = "climb.init({keep, eval, direction, goal?, unit?, hint_first_leg?, targets?, min_score?, max_score?, eval_timeout_secs?, eval_network?, eval_env?, state_dir?, ...}), "
			.. "climb.run({workers?, swarm_mode?, models?, effort?, referee_model?, referee_effort?, max_legs?, max_requests?, "
			.. "leg_max_requests?, max_output_tokens?, leg_max_output_tokens?, max_seconds?, leg_max_seconds?, budget_usd?, "
			.. "leg_budget_usd?, rates?, referee?, plateau_threshold?, referee_wall_secs?, min_calls_before_referee?, "
			.. "context_window?, seed_dirs?, eval_network?, eval_env?, max_concurrent_evals?, apply?, state_dir?}), "
			.. "climb.eval(target?, state_dir?), climb.status(state_dir?): clean-reset relay and parallel swarm hill-climbing harness.",
		run = api,
	})
end
