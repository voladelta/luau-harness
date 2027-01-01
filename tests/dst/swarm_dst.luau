--!strict

local real_json = json

local M = {}

local function extract_role_id(system: string): string
	return system:match("# Role: ([a-z0-9%-]+)") or "unknown"
end

local function extract_last_user_text(steps: { any }): string
	for i = #steps, 1, -1 do
		local st = steps[i]
		if st.type == "user_input" and type(st.content) == "table" then
			local parts: { string } = {}
			for _, p in st.content do
				if type(p) == "table" and type(p.text) == "string" then
					table.insert(parts, p.text)
				end
			end
			return table.concat(parts, "\n")
		end
	end
	return ""
end

local function count_fn_results(steps: { any }): number
	local n = 0
	for _, st in steps do
		if st.type == "function_result" then
			n += 1
		end
	end
	return n
end

local function last_fn_result_text(steps: { any }): string
	for i = #steps, 1, -1 do
		local st = steps[i]
		if st.type == "function_result" and type(st.result) == "table" and #st.result > 0 then
			return tostring(st.result[1].text or "")
		end
	end
	return ""
end

local function gemini_text(engine: any, text: string, in_tok: number?, out_tok: number?): { status: number, text: string, latency_ticks: number }
	return {
		status = 200,
		latency_ticks = 1,
		text = engine.make_reply({
			{ type = "model_output", content = { { type = "text", text = text } } },
		}, "completed", in_tok or 120, out_tok or 30),
	}
end

local function gemini_lua(engine: any, call_id: string, code: string, in_tok: number?, out_tok: number?): { status: number, text: string, latency_ticks: number }
	return {
		status = 200,
		latency_ticks = 1,
		text = engine.make_reply({
			{
				type = "function_call",
				id = call_id,
				name = "lua",
				arguments = { code = code },
			},
		}, "requires_action", in_tok or 150, out_tok or 40),
	}
end

local function load_swarm(sim: any, sources: any): any
	local chunk: () -> any = assert(sim.host.load(sources.extensions._swarm, "=lua/ext/_swarm.luau"))
	return chunk()
end

local function test_single_and_resume(engine: any, sources: any, seed: number): number
	local turns_seen = 0
	local saw_send_in_schema = false
	local saw_write_in_schema = false
	local ro_denied = false
	local tmp_allowed = false

	local sim = engine.new({
		seed = seed,
		sources = sources,
		sandboxed = true,
		on_post = function(_proc: any, _ep: string, body: string)
			local req = real_json.decode(body)
			local tool_desc = tostring((req.tools and req.tools[1] and req.tools[1].description) or "")
			if tool_desc:find("send_message", 1, true) then
				saw_send_in_schema = true
			end
			if tool_desc:find("- write(", 1, true) then
				saw_write_in_schema = true
			end
			local steps = req.input or {}
			local user_txt = extract_last_user_text(steps)
			local fn_count = count_fn_results(steps)
			if user_txt:find("follow-up", 1, true) then
				turns_seen += 1
				return gemini_text(engine, "FOLLOWUP_OK")
			end
			if fn_count == 0 then
				turns_seen += 1
				return gemini_lua(engine, "c1", [==[
					local ok1, err1 = host.write("src/app.py", "mutated")
					local ok2 = host.write((host.env("TMPDIR") or "/tmp") .. "/scratch.txt", "ok")
					return { ro_ok = ok1 ~= nil, ro_err = tostring(err1), tmp_ok = ok2 == true, has_send = send_message ~= nil, has_write = write ~= nil }
				]==])
			end
			local res = last_fn_result_text(steps)
			if res:find("Permission denied", 1, true) then
				ro_denied = true
			end
			if res:find('"tmp_ok":true', 1, true) or res:find('"tmp_ok": true', 1, true) then
				tmp_allowed = true
			end
			assert(res:find('"has_send":false', 1, true) or res:find('"has_send": false', 1, true), "1-role had send_message")
			assert(res:find('"has_write":false', 1, true) or res:find('"has_write": false', 1, true), "read-only had write")
			return gemini_text(engine, "AUDIT_DONE")
		end,
	})
	sim.vfs.write("src/app.py", "x = 1\n", true)

	local ok, err = sim.run(function()
		local loop = sim.load_loop()
		local swarm = load_swarm(sim, sources).bind(loop)
		local spec = swarm.single({
			name = "audit-ro",
			write = "none",
			shell_network = false,
			allowance = { requests = 6, output_tokens = 2000, turns = 4 },
			prompt = "Audit src/app.py without editing files.",
		})
		local r1 = swarm.run(spec, "Review src/app.py")
		assert(r1.stop_reason == "quiescent", "single stop_reason: " .. tostring(r1.stop_reason) .. " err=" .. tostring(r1.roles["audit-ro"].error))
		assert(r1.output == "AUDIT_DONE", "unexpected output: " .. r1.output)
		assert(not saw_send_in_schema, "single role exposed send_message in schema")
		assert(not saw_write_in_schema, "read-only role exposed write in schema")
		assert(ro_denied, "read-only write was not denied")
		assert(tmp_allowed, "TMPDIR write should succeed")

		local r2 = swarm.resume("last", { to = "audit-ro", text = "follow-up check" })
		assert(r2.stop_reason == "quiescent", "resume stop_reason: " .. tostring(r2.stop_reason))
		assert(r2.output == "FOLLOWUP_OK", "resume output: " .. r2.output)
		assert(r2.roles["audit-ro"].turns == 2, "expected 2 turns after resume")
		assert(sim.vfs.read("src/app.py") == "x = 1\n", "src/app.py was modified")

		local st_path = r2.run_dir .. "/state.json"
		local st_obj = real_json.decode(assert(sim.host.read(st_path)))
		st_obj.roles["audit-ro"].state = "running"
		assert(sim.host.write(st_path, real_json.encode(st_obj)))
		local r3 = swarm.resume(r2.run_dir, { to = "audit-ro", text = "follow-up after crash" })
		assert(r3.stop_reason == "quiescent", "crash-recovery resume stop_reason: " .. tostring(r3.stop_reason))
		assert(r3.roles["audit-ro"].turns == 3, "expected 3 turns after crash-recovery resume")
	end)
	assert(ok, "single_and_resume failed: " .. tostring(err))
	return turns_seen
end

local function test_builder_reviewer_loop(engine: any, sources: any, seed: number): number
	local rounds = 0
	local dup_rejected = false
	local reviewer_ro_denied = false

	local sim = engine.new({
		seed = seed,
		sources = sources,
		sandboxed = true,
		on_post = function(_proc: any, _ep: string, body: string)
			local req = real_json.decode(body)
			local role = extract_role_id(tostring(req.system_instruction or ""))
			local steps = req.input or {}
			local user_txt = extract_last_user_text(steps)
			local fn_count = count_fn_results(steps)

			if role == "builder" then
				if user_txt:find("LGTM", 1, true) then
					return gemini_text(engine, "SHIPPED_CLEAN")
				end
				if user_txt:find("BUG_FOUND", 1, true) then
					if fn_count == 1 then
						return gemini_lua(engine, "b2", [==[
							write("app.py", "def f(x): return x + 1\n")
							return send_message("reviewer", "Fixed bug, please re-check.", { expect_reply = true })
						]==])
					end
					return gemini_text(engine, "Sent round 2 to reviewer.")
				end
				if fn_count == 0 then
					return gemini_lua(engine, "b1", [==[
						write("app.py", "def f(x): return x\n")
						local a = send_message("reviewer", "Please review app.py", { expect_reply = true })
						local ok_dup, err_dup = pcall(send_message, "reviewer", "ping again", { expect_reply = true })
						return { first = a, dup_ok = ok_dup, dup_err = tostring(err_dup) }
					]==])
				end
				local res = last_fn_result_text(steps)
				if res:find("already waiting", 1, true) then
					dup_rejected = true
				end
				return gemini_text(engine, "Waiting for reviewer.")
			elseif role == "reviewer" then
				rounds += 1
				if user_txt:find("Please review", 1, true) then
					if fn_count == 0 then
						return gemini_lua(engine, "r1", [==[
							local ok_w, err_w = host.write("app.py", "hack")
							local msg = send_message("builder", "BUG_FOUND: missing + 1", { in_reply_to = 1 })
							return { ok_w = ok_w ~= nil, err_w = tostring(err_w), msg = msg }
						]==])
					end
					if last_fn_result_text(steps):find("Permission denied", 1, true) then
						reviewer_ro_denied = true
					end
					return gemini_text(engine, "Sent defect report.")
				end
				if user_txt:find("Fixed bug", 1, true) then
					if fn_count == 1 then
						return gemini_lua(engine, "r2", [==[
							local content = assert(host.read("app.py"))
							assert(content:find("x + 1", 1, true), "expected fix")
							return send_message("builder", "LGTM: fix verified.", { in_reply_to = 3 })
						]==])
					end
					return gemini_text(engine, "Approved.")
				end
			end
			return gemini_text(engine, "unexpected")
		end,
	})
	sim.vfs.write("app.py", "", true)

	local ok, err = sim.run(function()
		local loop = sim.load_loop()
		local swarm = load_swarm(sim, sources).bind(loop)
		local spec = {
			name = "build-review",
			start = { "builder" },
			pool = { requests = 40, output_tokens = 10000 },
			policies = {
				builder = { send = { "reviewer" }, write = "project", shell_network = false },
				reviewer = { send = {}, write = "none", shell_network = false },
			},
			roles = {
				{ id = "builder", policy = "builder", prompt = "Build and fix.", allowance = { requests = 20, turns = 8 } },
				{ id = "reviewer", policy = "reviewer", prompt = "Review read-only.", allowance = { requests = 20, turns = 8 } },
			},
		}
		local res = swarm.run(spec, "Implement f(x) = x + 1")
		assert(res.stop_reason == "quiescent", "builder-reviewer stop: " .. tostring(res.stop_reason))
		assert(res.output == "SHIPPED_CLEAN", "output: " .. res.output)
		assert(res.roles.builder.turns == 3, "expected 3 builder turns, got " .. tostring(res.roles.builder.turns))
		assert(res.roles.reviewer.turns == 2, "expected 2 reviewer turns, got " .. tostring(res.roles.reviewer.turns))
		assert(dup_rejected, "duplicate expect_reply was not rejected")
		assert(reviewer_ro_denied, "reviewer write was not denied")
		assert(sim.vfs.read("app.py") == "def f(x): return x + 1\n", "final file mismatch")
	end)
	assert(ok, "builder_reviewer_loop failed: " .. tostring(err))
	return rounds
end

local function test_chain_and_dormant(engine: any, sources: any, seed: number): number
	local calls = 0
	local sim = engine.new({
		seed = seed,
		sources = sources,
		sandboxed = true,
		on_post = function(_proc: any, _ep: string, body: string)
			calls += 1
			local req = real_json.decode(body)
			local role = extract_role_id(tostring(req.system_instruction or ""))
			local steps = req.input or {}
			local user_txt = extract_last_user_text(steps)
			local fn_count = count_fn_results(steps)

			if role == "a" then
				if user_txt:find("FINAL_FROM_B", 1, true) then
					return gemini_text(engine, "CHAIN_COMPLETE")
				end
				if fn_count == 0 then
					return gemini_lua(engine, "a1", [==[return send_message("b", "need answer", { expect_reply = true })]==])
				end
				return gemini_text(engine, "waiting on b")
			elseif role == "b" then
				if user_txt:find("DATA_FROM_C", 1, true) then
					if fn_count == 1 then
						return gemini_lua(engine, "b2", [==[return send_message("a", "FINAL_FROM_B", { in_reply_to = 1 })]==])
					end
					return gemini_text(engine, "replied to a")
				end
				if fn_count == 0 then
					return gemini_lua(engine, "b1", [==[return send_message("c", "fetch data", { expect_reply = true })]==])
				end
				return gemini_text(engine, "waiting on c")
			elseif role == "c" then
				if fn_count == 0 then
					return gemini_lua(engine, "c1", [==[return send_message("b", "DATA_FROM_C", { in_reply_to = 2 })]==])
				end
				return gemini_text(engine, "sent to b")
			end
			error("unexpected role woken: " .. role)
		end,
	})

	local ok, err = sim.run(function()
		local loop = sim.load_loop()
		local swarm = load_swarm(sim, sources).bind(loop)
		local spec = {
			name = "chain",
			start = { "a" },
			policies = {
				a = { send = { "b", "d" }, write = "none" },
				b = { send = { "c" }, write = "none" },
				c = { send = {}, write = "none" },
				d = { send = {}, write = "none" },
			},
			roles = {
				{ id = "a", policy = "a", prompt = "role a" },
				{ id = "b", policy = "b", prompt = "role b" },
				{ id = "c", policy = "c", prompt = "role c" },
				{ id = "d", policy = "d", prompt = "role d" },
			},
		}
		local res = swarm.run(spec, "run chain")
		assert(res.stop_reason == "quiescent", "chain stop: " .. tostring(res.stop_reason))
		assert(res.output == "CHAIN_COMPLETE", "chain output: " .. res.output)
		assert(res.roles.d.state == "dormant" and res.roles.d.turns == 0, "unused role d should remain dormant at 0 turns")
	end)
	assert(ok, "chain_and_dormant failed: " .. tostring(err))
	return calls
end

local function test_broken_promise_and_budget_resume(engine: any, sources: any, seed: number)
	local receipt_seen = false
	local sim = engine.new({
		seed = seed,
		sources = sources,
		sandboxed = true,
		on_post = function(_proc: any, _ep: string, body: string)
			local req = real_json.decode(body)
			local role = extract_role_id(tostring(req.system_instruction or ""))
			local steps = req.input or {}
			local user_txt = extract_last_user_text(steps)
			local fn_count = count_fn_results(steps)

			if role == "asker" then
				if user_txt:find("ended its turn without replying", 1, true) then
					receipt_seen = true
					return gemini_text(engine, "GOT_RECEIPT")
				end
				if user_txt:find("wake again", 1, true) then
					return gemini_text(engine, "RESUMED_OK")
				end
				if fn_count == 0 then
					return gemini_lua(engine, "k1", [==[return send_message("silent", "answer me", { expect_reply = true })]==])
				end
				return gemini_text(engine, "waiting")
			elseif role == "silent" then
				return gemini_text(engine, "I forgot to call send_message.")
			end
			return gemini_text(engine, "done")
		end,
	})

	local ok, err = sim.run(function()
		local loop = sim.load_loop()
		local swarm = load_swarm(sim, sources).bind(loop)
		local spec = {
			name = "receipts",
			start = { "asker" },
			policies = {
				asker = { send = { "silent" }, write = "none" },
				silent = { send = {}, write = "none" },
			},
			roles = {
				{ id = "asker", policy = "asker", prompt = "ask", allowance = { requests = 3, turns = 2 } },
				{ id = "silent", policy = "silent", prompt = "silent", allowance = { requests = 2, turns = 2 } },
			},
		}
		local r1 = swarm.run(spec, "start")
		assert(r1.stop_reason == "quiescent", "receipt stop: " .. tostring(r1.stop_reason))
		assert(receipt_seen, "expected broken-promise receipt")
		assert(r1.output == "GOT_RECEIPT", "output: " .. r1.output)
		assert(r1.roles.asker.state == "exhausted", "asker should be exhausted at turns=2")

		local r2 = swarm.resume(r1.run_dir, { to = "asker", text = "wake again" }, { add_requests = 4, add_turns = 2 })
		assert(r2.stop_reason == "quiescent", "resumed stop: " .. tostring(r2.stop_reason))
		assert(r2.output == "RESUMED_OK", "resumed output: " .. r2.output)
	end)
	assert(ok, "broken_promise_and_budget_resume failed: " .. tostring(err))
end

local function test_deadlock_and_scoped_write(engine: any, sources: any, seed: number)
	local sim_dl = engine.new({
		seed = seed,
		sources = sources,
		sandboxed = true,
		on_post = function(_proc: any, _ep: string, body: string)
			local req = real_json.decode(body)
			local role = extract_role_id(tostring(req.system_instruction or ""))
			local fn_count = count_fn_results(req.input or {})
			if fn_count == 0 then
				local peer = if role == "a" then "b" else "a"
				return gemini_lua(engine, "dl-" .. role, ("return send_message(%q, 'need you', { expect_reply = true })"):format(peer))
			end
			return gemini_text(engine, "waiting on peer")
		end,
	})
	local ok_dl, err_dl = sim_dl.run(function()
		local loop = sim_dl.load_loop()
		local swarm = load_swarm(sim_dl, sources).bind(loop)
		local spec = {
			name = "dl",
			start = { "a", "b" },
			policies = {
				p = { send = { "*" }, write = "none" },
			},
			roles = {
				{ id = "a", policy = "p", prompt = "a" },
				{ id = "b", policy = "p", prompt = "b" },
			},
		}
		local res = swarm.run(spec, "deadlock test")
		assert(res.stop_reason == "deadlocked", "expected deadlocked, got " .. tostring(res.stop_reason))
	end)
	assert(ok_dl, "deadlock test failed: " .. tostring(err_dl))

	local scoped_ok = false
	local scoped_denied = false
	local sim_sc = engine.new({
		seed = seed + 1,
		sources = sources,
		sandboxed = true,
		on_post = function(_proc: any, _ep: string, body: string)
			local req = real_json.decode(body)
			local steps = req.input or {}
			if count_fn_results(steps) == 0 then
				return gemini_lua(engine, "sc1", [==[
					local ok_doc = host.write("docs/out.md", "updated")
					local ok_src, err_src = host.write("src/app.py", "nope")
					return { ok_doc = ok_doc == true, ok_src = ok_src ~= nil, err_src = tostring(err_src) }
				]==])
			end
			local txt = last_fn_result_text(steps)
			scoped_ok = txt:find('"ok_doc":true', 1, true) ~= nil or txt:find('"ok_doc": true', 1, true) ~= nil
			scoped_denied = txt:find("Permission denied", 1, true) ~= nil
			return gemini_text(engine, "SCOPED_DONE")
		end,
	})
	sim_sc.vfs.write("docs/keep.md", "a", true)
	sim_sc.vfs.write("src/app.py", "b", true)
	local ok_sc, err_sc = sim_sc.run(function()
		local loop = sim_sc.load_loop()
		local swarm = load_swarm(sim_sc, sources).bind(loop)
		local spec = swarm.single({
			name = "docs-writer",
			write = { "docs" },
			prompt = "Update docs only.",
		})
		local res = swarm.run(spec, "update docs")
		assert(res.stop_reason == "quiescent")
		assert(scoped_ok, "docs write should succeed")
		assert(scoped_denied, "src write should be denied")
		assert(sim_sc.vfs.read("docs/out.md") == "updated")
		assert(sim_sc.vfs.read("src/app.py") == "b")
	end)
	assert(ok_sc, "scoped write test failed: " .. tostring(err_sc))
end

local function test_pool_cap(engine: any, sources: any, seed: number)
	local sim = engine.new({
		seed = seed,
		sources = sources,
		sandboxed = true,
		on_post = function(_proc: any, _ep: string, body: string)
			local req = real_json.decode(body)
			local role = extract_role_id(tostring(req.system_instruction or ""))
			local fn_count = count_fn_results(req.input or {})
			local peer = if role == "a" then "b" else "a"
			if fn_count % 2 == 0 then
				return gemini_lua(engine, "p-" .. tostring(fn_count), ("return send_message(%q, 'ping', { wake = true })"):format(peer))
			end
			return gemini_text(engine, "pinged")
		end,
	})
	local ok, err = sim.run(function()
		local loop = sim.load_loop()
		local swarm = load_swarm(sim, sources).bind(loop)
		local spec = {
			name = "pool-cap",
			start = { "a" },
			pool = { requests = 4 },
			policies = { p = { send = { "*" }, write = "none" } },
			roles = {
				{ id = "a", policy = "p", prompt = "a" },
				{ id = "b", policy = "p", prompt = "b" },
			},
		}
		local res = swarm.run(spec, "ping pong")
		assert(res.stop_reason == "pool_budget_reached", "expected pool_budget_reached, got " .. tostring(res.stop_reason))
		assert(res.usage.requests <= 4, "pool requests exceeded: " .. tostring(res.usage.requests))
	end)
	assert(ok, "pool_cap failed: " .. tostring(err))
end

local function assert_invalid_swarm(swarm: any, spec: any, needle: string)
	local v = swarm.validate(spec)
	assert(not v.ok, "expected invalid spec for " .. needle)
	local joined = table.concat(v.errors, "\n")
	assert(joined:find(needle, 1, true) ~= nil, "expected error containing " .. needle .. ", got: " .. joined)
end

local function test_hooks_functions_and_board_options(engine: any, sources: any, seed: number): number
	local saw_alpha_in_a = false
	local saw_beta_in_a = false
	local saw_beta_in_b = false
	local saw_alpha_in_b = false
	local finish_checks = 0
	local board_guard_ok = false
	local sim = engine.new({
		seed = seed,
		sources = sources,
		sandboxed = true,
		on_post = function(_proc: any, _ep: string, body: string)
			local req = real_json.decode(body)
			local role = extract_role_id(tostring(req.system_instruction or ""))
			local desc = tostring((req.tools and req.tools[1] and req.tools[1].description) or "")
			local steps = req.input or {}
			local user_txt = extract_last_user_text(steps)
			local fn_count = count_fn_results(steps)
			if role == "a" then
				saw_alpha_in_a = saw_alpha_in_a or (desc:find("- alpha(", 1, true) ~= nil)
				saw_beta_in_a = saw_beta_in_a or (desc:find("- beta(", 1, true) ~= nil)
				if user_txt:find("MISSING_MARKER", 1, true) then
					if fn_count == 1 then
						return gemini_lua(engine, "a-fix", "return write('marker.txt', 'ok')")
					end
					return gemini_text(engine, "A_FIXED")
				end
				if user_txt:find("follow-up", 1, true) then
					return gemini_text(engine, "A_RESUMED")
				end
				if fn_count == 0 then
					return gemini_lua(engine, "a1", [==[
						local a_val = alpha()
						local ok_pin, pin_err = pcall(board.pin, "best", { s = 1 })
						local ok_other = pcall(board.pin, "note", { s = 2 })
						send_message("b", "check:" .. tostring(a_val), { expect_reply = true })
						return { ok_pin = ok_pin, pin_err = tostring(pin_err), ok_other = ok_other }
					]==])
				end
				local last_txt = last_fn_result_text(steps)
				if last_txt:find('"ok_pin":false', 1, true) or last_txt:find('"ok_pin": false', 1, true) then
					if last_txt:find('"ok_other":true', 1, true) or last_txt:find('"ok_other": true', 1, true) then
						board_guard_ok = true
					end
				end
				return gemini_text(engine, "A_TRY_FINISH")
			end
			saw_beta_in_b = saw_beta_in_b or (desc:find("- beta(", 1, true) ~= nil)
			saw_alpha_in_b = saw_alpha_in_b or (desc:find("- alpha(", 1, true) ~= nil)
			if fn_count == 0 then
				return gemini_lua(engine, "b1", "return send_message('a', 'b:' .. tostring(beta()), { in_reply_to = 1 })")
			end
			return gemini_text(engine, "B_DONE")
		end,
	})
	local ok, err = sim.run(function()
		local loop = sim.load_loop()
		table.insert(loop.functions, { name = "alpha", lead = false, usage = "alpha() -> string", run = function() return "A" end })
		table.insert(loop.functions, { name = "beta", lead = false, usage = "beta() -> string", run = function() return "B" end })
		local swarm = load_swarm(sim, sources).bind(loop)
		assert_invalid_swarm(swarm, {
			name = "bad-board-write", start = { "a" },
			policies = { p = { write = "none", board = true } },
			roles = { { id = "a", policy = "p", prompt = "a" } },
		}, 'board = true requires write = "project"')
		assert_invalid_swarm(swarm, {
			name = "bad-board-opt", start = { "a" },
			board_options = { dir = "/tmp/x" },
			policies = { p = { write = "project", board = true } },
			roles = { { id = "a", policy = "p", prompt = "a" } },
		}, "dir is managed by swarm")
		assert_invalid_swarm(swarm, {
			name = "bad-board-val", start = { "a" },
			board_options = { messages_max = 0 },
			policies = { p = { write = "project", board = true } },
			roles = { { id = "a", policy = "p", prompt = "a" } },
		}, "messages_max must be an integer")
		assert_invalid_swarm(swarm, {
			name = "bad-board-unused", start = { "a" },
			board_options = { trusted_keys = { "best" } },
			policies = { p = { write = "project" } },
			roles = { { id = "a", policy = "p", prompt = "a" } },
		}, "requires at least one policy with board = true")
		assert_invalid_swarm(swarm, {
			name = "bad-fn", start = { "a" },
			policies = { p = { write = "none", functions = { "agents" } } },
			roles = { { id = "a", policy = "p", prompt = "a" } },
		}, "not allowed")
		local check_a = function(_reply: any, _text: string): string?
			finish_checks += 1
			if not sim.host.read("marker.txt") then
				return "MISSING_MARKER: write marker.txt first"
			end
			return nil
		end
		local spec = {
			name = "hooks-test",
			start = { "a" },
			board_options = { trusted_keys = { "best" }, nudge_after_calls = 0 },
			policies = {
				pa = { send = { "b" }, write = "project", board = true, functions = { "alpha", "write" } },
				pb = { send = {}, write = "none", functions = { "beta" } },
			},
			roles = {
				{ id = "a", policy = "pa", prompt = "role a", before_finish = check_a },
				{ id = "b", policy = "pb", prompt = "role b" },
			},
		}
		local res = swarm.run(spec, "start")
		assert(res.stop_reason == "quiescent", "expected quiescent, got " .. tostring(res.stop_reason) .. " roles=" .. real_json.encode(res.roles))
		assert(saw_alpha_in_a and not saw_beta_in_a, "role a function filter mismatch")
		assert(saw_beta_in_b and not saw_alpha_in_b, "role b function filter mismatch")
		assert(board_guard_ok, "board_options.trusted_keys was not enforced")
		assert(finish_checks >= 2, "before_finish should reject then accept, got " .. tostring(finish_checks))
		assert(sim.vfs.read("marker.txt") == "ok")
		local resumed = swarm.resume(res.run_id, { to = "a", text = "follow-up" }, { before_finish = { a = check_a } })
		assert(resumed.stop_reason == "quiescent" and finish_checks >= 3, "resume should reattach before_finish")
	end)
	assert(ok, "hooks_functions_and_board_options failed: " .. tostring(err))
	return 3
end

function M.run(engine: any, sources: any, seeds: { number }): { passed: number, total_turns: number, total_virtual_secs: number }
	local passed = 0
	local total_turns = 0
	for _, seed in seeds do
		total_turns += test_single_and_resume(engine, sources, seed + 11)
		total_turns += test_builder_reviewer_loop(engine, sources, seed + 23)
		total_turns += test_chain_and_dormant(engine, sources, seed + 37)
		test_broken_promise_and_budget_resume(engine, sources, seed + 53)
		test_deadlock_and_scoped_write(engine, sources, seed + 71)
		test_pool_cap(engine, sources, seed + 97)
		total_turns += test_hooks_functions_and_board_options(engine, sources, seed + 113)
		passed += 1
	end
	return { passed = passed, total_turns = total_turns, total_virtual_secs = passed * 1.0 }
end

return M
