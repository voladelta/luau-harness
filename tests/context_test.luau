local loop = assert(host.load(host.default_loop, "=loop"))()
local context = assert(host.load(host.extensions._context, "=context"))()
local gemini = assert(host.load(host.extensions._provider_gemini, "=gemini"))()
local vertex = assert(host.load(host.extensions._provider_vertex, "=vertex"))()
local deepseek = assert(host.load(host.extensions._provider_deepseek, "=deepseek"))()

local here = (debug.info(1, "s"):gsub("[^/]*$", ""))
local T = assert(host.load(assert(host.read(here .. "check.luau")), "=" .. here .. "check.luau"))()

local talk = loop.Conversation.new()
talk:say("Investigate the build failure in src/main.cpp.")
local thought1 = { type = "thought", signature = "sig-1", vertexPart = { thought = true, thoughtSignature = "sig-1" }, reasoning = { { type = "reasoning_text", text = "check file" } } }
local call1 = { type = "function_call", id = "c1", name = "lua", arguments = { code = "return read('src/main.cpp')" }, raw_arguments = '{"code":"return read(\'src/main.cpp\')"}', signature = "call-sig-1" }
talk:reply({ thought1, call1 })
talk:answer(function()
	return string.rep("line of source code\n", 80), false
end)
local call2 = { type = "function_call", id = "c2", name = "lua", arguments = { code = "return bash('make test')" } }
talk:reply({ call2 })
talk:answer(function()
	return string.rep("passing test output line\n", 60), false
end)
local call3 = { type = "function_call", id = "c3", name = "lua", arguments = { code = "return 'tail'" } }
talk:reply({ call3 })
talk:answer(function()
	return "tail ok", false
end)

local turns = talk:turns()
T.check("four turns indexed", #turns, 4)
T.check("turn 1 is user", turns[1].kind, "user")
T.check("turn 2 is model with 1 result", #turns[2].results, 1)
T.check("turn ids are monotonic", turns[1].id < turns[2].id and turns[2].id < turns[3].id and turns[3].id < turns[4].id, true)
T.has("turn list tostring renders ids", tostring(turns), "#" .. tostring(turns[2].results[1].id) .. " result lua")

local res1_id = turns[2].results[1].id
local turn3_id = turns[3].id
local turn4_id = turns[4].id
local res3_id = turns[4].results[1].id

local fork_before = talk:fork()
local saved = talk:replace_result(res1_id, "Read src/main.cpp: missing header on line 14.")
T.check("replace_result saves bytes", saved > 1000, true)
T.check("conversation stays valid after replace_result", talk:problem(), nil)
T.check("thought step kept byte-for-byte", talk.steps[2], thought1)
T.check("function_call kept byte-for-byte", talk.steps[3], call1)
T.check("fork keeps original unedited result", #fork_before.steps[4].result[1].text > 1000, true)

local turns_after_replace = talk:turns()
T.check("replaced result keeps permanent id", turns_after_replace[2].results[1].id, res1_id)
T.check("later turn keeps permanent id", turns_after_replace[4].id, turn4_id)
T.check("later result keeps permanent id", turns_after_replace[4].results[1].id, res3_id)

T.raises("replace_result rejects turn id", "is a turn, not a tool result", talk.replace_result, talk, turns[2].id, "short")
T.raises("replace_result enforces shrink gate", "not shorter", talk.replace_result, talk, res1_id, string.rep("x", 500))

local saved_collapse = talk:collapse(turns[2].id, turn3_id, "Read src/main.cpp (line 14 missing header) and ran make test (all 60 lines passed).")
T.check("collapse saves bytes", saved_collapse > 1000, true)
T.check("conversation stays valid after collapse", talk:problem(), nil)
local turns_after_collapse = talk:turns()
T.check("collapse merged into user turn leaving 2 turns", #turns_after_collapse, 2)
T.check("untouched tail turn keeps permanent id after earlier collapse", turns_after_collapse[2].id, turn4_id)
T.check("untouched tail result keeps permanent id after earlier collapse", turns_after_collapse[2].results[1].id, res3_id)

for _, provider in { gemini, vertex, deepseek } do
	local built = provider.request({ model = "m", system = "sys", steps = talk.steps, tools = {}, effort = "high" })
	T.check("provider accepts edited history", type(built), "table")
end

local read_tail, read_err = context.read_entry(talk.steps, talk.ids, res3_id)
T.check("read_entry returns result text", read_tail, "tail ok")
T.check("read_entry error is nil", read_err, nil)
local read_str, read_str_err = context.read_entry(talk.steps, talk.ids, "#" .. tostring(res3_id))
T.check("read_entry accepts #N string id", read_str, "tail ok")
T.check("read_entry #N error is nil", read_str_err, nil)
local _, _, missing_err = context.collapse_turns(talk.steps, talk.ids, 999, 999, "x")
T.has("missing turn error lists current turn ids", missing_err, "current turn ids:")
local _, _, missing_res_err = context.replace_result(talk.steps, talk.ids, 999, "x")
T.has("missing result error lists current result ids", missing_res_err, "current result ids:")

local owing_talk = talk:fork()
owing_talk:reply({ { type = "function_call", id = "c4", name = "lua", arguments = { code = "return 1" } } })
T.raises("replace_result forbidden while owing", "cannot edit while owing", owing_talk.replace_result, owing_talk, 1, "x")
T.raises("collapse forbidden while owing", "cannot edit while owing", owing_talk.collapse, owing_talk, 1, 1, "x")

local stage = context.begin_stage(owing_talk.steps)
local stage_turns = context.index_turns(stage.draft, owing_talk.ids)
T.check("stage excludes open owing turn", #stage_turns, 2)
local staged_steps, staged_saved, stage_err = context.collapse_turns(stage.draft, owing_talk.ids, stage_turns[1].id, stage_turns[1].id, "Short task note.")
T.check("stage collapse succeeds", stage_err, nil)
T.check("stage collapse saves bytes", (staged_saved or 0) > 0, true)
stage.draft = staged_steps
stage.status = "dirty"
owing_talk:answer(function()
	return "active answer", false
end)
local committed, changed = context.commit_stage(owing_talk.steps, stage)
T.check("commit_stage reports modified", changed, true)
owing_talk.steps = committed
T.check("committed conversation stays valid", owing_talk:problem(), nil)
T.check("active turn result preserved after commit", owing_talk.steps[#owing_talk.steps].result[1].text, "active answer")

local overflow_talk = loop.Conversation.new()
overflow_talk:say("run big")
overflow_talk:reply({ { type = "function_call", id = "big", name = "lua", arguments = { code = "bash('big')" } } })
overflow_talk:answer(function()
	return string.rep("A", 4000) .. "\n[... 50000 bytes omitted; the whole output is in /tmp/hx-output-1.txt ...]\n" .. string.rep("B", 1000), false
end)
local trimmed, trim_saved = context.shrink_tail_results(overflow_talk.steps, overflow_talk.ids)
T.check("shrink_tail_results saves bytes", trim_saved > 4000, true)
overflow_talk.steps = trimmed
T.check("overflow trim preserves validity", overflow_talk:problem(), nil)
T.has("overflow trim preserves spill path", overflow_talk.steps[#overflow_talk.steps].result[1].text, "/tmp/hx-output-1.txt")

local budget = context.new_budget()
T.check("uncalibrated estimate is nil", context.estimate_tokens(budget, 10000), nil)
context.observe_usage(budget, 10000, 30000)
T.check("initial calibration tracks exact ratio", math.abs(budget.bytes_per_token - 3.0) < 0.01, true)
T.check("next estimate tracks delta bytes", context.estimate_tokens(budget, 36000), 12000)
context.observe_usage(budget, 12500, 36000)
T.check("max_turn_growth updated", budget.max_turn_growth, 2500)

local d_warn = context.evaluate_budget(budget, 37500, 20000, "edit", 0.6, 0.8, 3)
T.check("warn band fires once", d_warn.action, "warn")
T.has("warn notice mentions ctx", d_warn.notice, "ctx.list()")
local d_warn_again = context.evaluate_budget(budget, 37500, 20000, "edit", 0.6, 0.8, 3)
T.check("warn band does not repeat before hysteresis", d_warn_again.action, "none")

local d_urgent1 = context.evaluate_budget(budget, 50000, 20000, "edit", 0.6, 0.8, 2)
T.check("urgent band fires nudge 1", d_urgent1.action, "urgent")
T.has("urgent notice shows nudge 1/2", d_urgent1.notice, "nudge 1/2")
local d_urgent2 = context.evaluate_budget(budget, 52000, 20000, "edit", 0.6, 0.8, 2)
T.check("urgent band fires nudge 2", d_urgent2.action, "urgent")
local d_fallback = context.evaluate_budget(budget, 55000, 20000, "edit", 0.6, 0.8, 2)
T.check("urgent band falls back to compact after nudges", d_fallback.action, "compact")

context.mark_reduced(budget, false)
T.check("mark_reduced transitions observation to stale", budget.observation.kind, "stale")
local d_after_prune = context.evaluate_budget(budget, 24000, 20000, "edit", 0.6, 0.8, 2)
T.check("stale edit below warn does not false trigger", d_after_prune.action, "none")
T.check("dropping below urgent leaves urgent band", budget.band.kind ~= "urgent", true)

local b_notices = context.new_budget()
context.observe_usage(b_notices, 13000, 39000)
local dn = context.evaluate_budget(b_notices, 39000, 20000, "notices", 0.6, 0.8, 3)
T.check("notices mode warns without mentioning ctx", dn.action, "warn")
T.lacks("notices mode omits ctx api", dn.notice, "ctx.list()")

local b_off = context.new_budget()
context.observe_usage(b_off, 17000, 51000)
local doff = context.evaluate_budget(b_off, 51000, 20000, "off", 0.6, 0.8, 3)
T.check("off mode emits no notices below compact_at", doff.action, "none")

local pstate = context.new_prefix()
local step_a = { type = "user_input", content = { { type = "text", text = string.rep("task ", 200) } } }
local step_b = { type = "model_output", content = { { type = "text", text = string.rep("reply ", 200) } } }
local step_c = { type = "user_input", content = { { type = "text", text = "next" } } }
local r1, t1 = context.record_prefix(pstate, "sys", {}, { step_a })
T.check("first request reuses 0 bytes", r1, 0)
T.check("first request has positive total", t1 > 0, true)
local r2, t2 = context.record_prefix(pstate, "sys", {}, { step_a, step_b })
T.check("append-only request reuses whole prior prefix", r2, t1)
local r3, _ = context.record_prefix(pstate, "sys", {}, { { type = "user_input", content = { { type = "text", text = "edited" } } }, step_b, step_c })
T.check("editing step 1 only reuses header", r3 < t1, true)
local ps = context.prefix_summary(pstate)
T.check("prefix summary tracks request count", ps.requests, 3)
T.check("prefix ratio is bounded", ps.ratio > 0 and ps.ratio < 1, true)

T.check("gemini detects context overflow", gemini.is_context_overflow(400, '{"error":{"message":"The input token count exceeds the maximum number of tokens allowed"}}'), true)
T.check("gemini ignores normal 400", gemini.is_context_overflow(400, '{"error":{"message":"no such model"}}'), false)
T.check("vertex detects context overflow", vertex.is_context_overflow(400, '[{"error":{"message":"Request payload size exceeds the limit"}}]') , true)
T.check("vertex ignores 500", vertex.is_context_overflow(500, '{"error":{"message":"context length"}}'), false)
T.check("deepseek detects code context_length_exceeded", deepseek.is_context_overflow(400, '{"error":{"code":"context_length_exceeded","message":"bad"}}'), true)
T.check("deepseek detects fireworks prompt too long", deepseek.is_context_overflow(400, '{"error":{"message":"Prompt is too long: 140000 tokens exceeds the model maximum context length"}}'), true)
T.check("deepseek ignores auth error", deepseek.is_context_overflow(401, '{"error":{"message":"invalid key"}}'), false)

local function check_provider_invariants(label, steps)
	if #steps == 0 then
		return
	end
	for i = 2, #steps do
		if steps[i].type == "user_input" and steps[i - 1].type == "user_input" then
			T.check(label .. ": adjacent user_input at " .. i, false, true)
		end
	end
	local req = { model = "m", system = "sys", steps = steps, tools = {}, effort = "high" }
	local g = gemini.request(req)
	T.check(label .. ": gemini builds table", type(g), "table")
	local v = vertex.request(req)
	for i, turn in v.contents do
		if #turn.parts == 0 then
			T.check(label .. ": vertex empty parts at " .. i, false, true)
		end
		if i > 1 and turn.role == v.contents[i - 1].role then
			T.check(label .. ": vertex consecutive same role at " .. i, false, true)
		end
	end
	local d = deepseek.request(req)
	local seen_calls = {}
	for i, item in d.input do
		if item.type == "function_call" then
			seen_calls[item.call_id] = true
		elseif item.type == "function_call_output" and not seen_calls[item.call_id] then
			T.check(label .. ": deepseek orphan output at " .. i, false, true)
		end
	end
end

math.randomseed(20261226)
local fuzz = loop.Conversation.new()
local call_seq = 0
local stats = { replace = 0, collapse = 0, staged = 0, evict = 0, drop = 0 }
for iter = 1, 3000 do
	local st = fuzz:state()
	local roll = math.random()
	if st == "idle" then
		fuzz:say(string.rep("task detail ", math.random(3, 40)))
	elseif st == "owing" then
		if roll < 0.35 then
			local stage = context.begin_stage(fuzz.steps)
			local sturns = context.index_turns(stage.draft, fuzz.ids)
			if #sturns >= 2 then
				local from_i = math.random(1, #sturns)
				local to_i = math.random(from_i, #sturns)
				local updated = context.collapse_turns(stage.draft, fuzz.ids, sturns[from_i].id, sturns[to_i].id, "s")
				if updated then
					stage.draft = updated
					stage.status = "dirty"
					stats.staged += 1
				end
			end
			fuzz:answer(function(c)
				return string.rep("res_" .. tostring(c.id) .. " ", math.random(2, 60)), math.random() < 0.2
			end)
			local merged, changed = context.commit_stage(fuzz.steps, stage)
			if changed then
				fuzz.steps = merged
			end
		elseif roll < 0.45 then
			fuzz:abandon("stopped")
		else
			fuzz:answer(function(c)
				local imgs = if math.random() < 0.1 then { { type = "image", data = string.rep("A", 32), mime_type = "image/png" } } else nil
				return string.rep("payload_" .. tostring(c.id) .. " ", math.random(2, 80)), math.random() < 0.2, imgs
			end)
		end
	else
		if roll < 0.45 then
			local steps = {}
			if math.random() < 0.6 then
				table.insert(steps, { type = "thought", signature = "s" .. iter, vertexPart = { thought = true, thoughtSignature = "s" .. iter }, reasoning = { { type = "reasoning_text", text = "think" } } })
			end
			if math.random() < 0.4 then
				table.insert(steps, { type = "model_output", content = { { type = "text", text = string.rep("words ", math.random(1, 20)) } } })
			end
			local ncalls = math.random(0, 3)
			for _ = 1, ncalls do
				call_seq += 1
				table.insert(steps, {
					type = "function_call",
					id = "fc_" .. call_seq,
					name = "lua",
					arguments = { code = "return " .. call_seq },
					raw_arguments = '{"code":"return ' .. call_seq .. '"}',
					signature = "cs_" .. call_seq,
				})
			end
			if #steps > 0 then
				fuzz:reply(steps)
			end
		elseif roll < 0.65 then
			local fturns = fuzz:turns()
			local results = {}
			for _, t in fturns do
				for _, r in t.results do
					table.insert(results, r.id)
				end
			end
			if #results > 0 then
				local rid = results[math.random(#results)]
				local snap = fuzz:fork()
				local before_fork = json.encode(snap.steps)
				local ok = pcall(fuzz.replace_result, fuzz, if math.random() < 0.3 then "#" .. rid else rid, "ok")
				if ok then
					stats.replace += 1
					if json.encode(snap.steps) ~= before_fork then
						T.check("fuzz iter " .. iter .. ": fork mutated on replace", false, true)
					end
				end
			end
		elseif roll < 0.82 then
			local fturns = fuzz:turns()
			if #fturns >= 1 then
				local i1 = math.random(1, #fturns)
				local i2 = math.random(i1, #fturns)
				local ok = pcall(fuzz.collapse, fuzz, fturns[i1].id, fturns[i2].id, "c")
				if ok then
					stats.collapse += 1
				end
			end
		elseif roll < 0.88 then
			local evicted, saved = context.evict_bulky_results(fuzz.steps, fuzz.ids, 0.5)
			if evicted and saved > 0 then
				fuzz.steps = evicted
				stats.evict += 1
			end
		elseif roll < 0.94 then
			local dropped, saved = context.drop_oldest_turns(fuzz.steps, fuzz.ids)
			if dropped and saved > 0 then
				fuzz.steps = dropped
				stats.drop += 1
			end
		elseif roll < 0.98 then
			fuzz:say(string.rep("followup ", math.random(2, 20)))
		else
			fuzz:restart("checkpoint " .. iter)
		end
	end
	local prob = fuzz:problem()
	if prob ~= nil then
		T.check("fuzz iter " .. iter .. ": invalid conversation", prob, nil)
		break
	end
	if fuzz:state() ~= "owing" then
		check_provider_invariants("fuzz_" .. iter, fuzz.steps)
	end
end
T.check("fuzz exercised replace_result", stats.replace > 50, true)
T.check("fuzz exercised collapse", stats.collapse > 50, true)
T.check("fuzz exercised staged edits", stats.staged > 20, true)
T.check("fuzz exercised evict_bulky_results", stats.evict > 10, true)
T.check("fuzz exercised drop_oldest_turns", stats.drop > 10, true)

T.done("context")
