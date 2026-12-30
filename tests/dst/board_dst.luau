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

local function all_result_texts(input_steps: { any }): { string }
	local out: { string } = {}
	for _, st in input_steps do
		if st.type == "function_result" and type(st.result) == "table" and #st.result > 0 then
			table.insert(out, tostring(st.result[1].text or ""))
		end
	end
	return out
end

local function load_board_ext(sim: any, sources: any): any
	local chunk: () -> any = assert(sim.host.load(sources.extensions._board, "=lua/ext/_board.luau"))
	return chunk()
end

local function attach_identity_probe(loop: any)
	table.insert(loop.functions, {
		name = "probe_identity",
		lead = false,
		usage = "probe_identity()",
		run = function()
			return loop.agent_identity()
		end,
	})
end

local function count_board_functions(loop: any): number
	local n = 0
	for _, fn in loop.functions do
		if type(fn) == "table" and fn.name == "board" then
			n += 1
		end
	end
	return n
end

local function write_raw_msg(sim: any, dir: string, id: string, author: string, text: string)
	local payload = real_json.encode({
		v = 1,
		id = id,
		seq = 1,
		author = author,
		run = 1,
		ts_sec = 1767000000,
		ts_nsec = 0,
		text = text,
	})
	sim.vfs.write(dir .. "/msgs/" .. id .. ".json", payload, true)
end

local function make_peer_post_handler(engine: any, worker_results: { [string]: { string } }, fault_counter: { n: number })
	return function(proc: any, _ep: string, body: string, _opts: any, rng: any)
		local decoded: any = real_json.decode(body)
		local steps = if type(decoded) == "table" and type(decoded.input) == "table" then decoded.input else {}
		local prompt = extract_last_text(steps)
		local done = count_results(steps)
		local name = prompt:match("PEER:(%w+)") or ("p" .. tostring(proc.id))
		if done == 0 and rng:chance(0.25) and fault_counter.n < 2 then
			fault_counter.n += 1
			return { latency_ticks = 2, status = 502, text = '{"error":{"message":"transient"}}' }
		end
		if done == 0 then
			local extra = if name == "p1"
				then "assert(not pcall(board.post, 'self', { to = 'p1' })) "
					.. "board.post('dm-for-p2', { to = 'p2', topic = 'dm' }) "
				else ""
			local code = ("local id = assert(probe_identity(), 'missing identity') "
				.. "assert(id.name == %q and id.isolated == false and id.run == 1) "
				.. "board.post('finding-from-%s', { topic = 'work' }) "
				.. "%s"
				.. "return 'posted'"):format(name, name, extra)
			return {
				latency_ticks = rng:int(2, 10),
				status = 200,
				text = engine.make_reply({
					{ type = "function_call", id = ("p-%d-1"):format(proc.id), name = "lua", arguments = { code = code } },
				}, "requires_action", 80, 20),
			}
		elseif done == 1 then
			local wait_code = "for _ = 1, 100 do "
				.. "if #board.read({ mark_seen = false }) >= 4 then break end "
				.. "host.sleep(0.2) end return 'idle'"
			return {
				latency_ticks = rng:int(2, 8),
				status = 200,
				text = engine.make_reply({
					{ type = "function_call", id = ("p-%d-2"):format(proc.id), name = "lua", arguments = { code = wait_code } },
				}, "requires_action", 90, 20),
			}
		end
		worker_results[name] = all_result_texts(steps)
		return {
			latency_ticks = 2,
			status = 200,
			text = engine.make_reply({
				{ type = "model_output", content = { { type = "text", text = "done " .. name } } },
			}, "completed", 100, 15),
		}
	end
end

local function assert_worker_peer_delivery(worker_results: { [string]: { string } })
	for _, name in { "p1", "p2", "p3" } do
		local joined = table.concat(worker_results[name] or {}, "\n")
		assert(not joined:find("finding-from-" .. name, 1, true), "self-echo in " .. name)
		for _, other in { "p1", "p2", "p3" } do
			if other ~= name then
				assert(joined:find("finding-from-" .. other, 1, true),
					("worker %s missed peer %s"):format(name, other))
			end
		end
		if name == "p2" then
			assert(joined:find("dm-for-p2", 1, true), "worker p2 missed targeted message")
		else
			assert(not joined:find("dm-for-p2", 1, true), "worker " .. name .. " leaked p2 targeted message")
		end
	end
end

local function scenario_concurrent_peers(engine: any, sources: any, seed: number): (number, number, number, string)
	local worker_results: { [string]: { string } } = {}
	local fault_counter = { n = 0 }
	local posts = 0
	local sh_calls = 0

	local sim = engine.new({
		seed = seed,
		sources = sources,
		on_sh = function()
			sh_calls += 1
			return { out = "", code = 0, latency_ticks = 0 }
		end,
		on_post = make_peer_post_handler(engine, worker_results, fault_counter),
	})

	local ok, info = sim.run(function()
		local loop = sim.load_loop()
		loop.agent_limit = 4
		loop.agent_wait = 20
		loop.agent_seconds = 20
		assert(loop.agent_identity() == nil, "lead identity must be nil")
		attach_identity_probe(loop)
		local api = load_board_ext(sim, sources).bind(loop, { nudge_after_calls = 0 })

		local names = { "p1", "p2", "p3" }
		local handles: { any } = {}
		for _, n in names do
			local handle: any = loop.agent(n):send("PEER:" .. n)
			table.insert(handles, handle)
		end
		local res = loop.wait.all(handles, 30)
		assert(res ~= nil and #res == 3, "wait.all failed")
		for _, r in res do
			assert(r.kind == "completed", "peer failed: " .. tostring(r.error))
		end

		sh_calls = 0
		local first_lead_out = loop.tools[1].run({ code = "return 'lead-1'" })
		assert(first_lead_out:find("[board: 3 new]", 1, true), "lead missed 3 broadcast posts: " .. first_lead_out)
		assert(not first_lead_out:find("dm-for-p2", 1, true), "lead auto-injected message addressed to p2")
		for _, n in names do
			assert(first_lead_out:find("finding-from-" .. n, 1, true), "lead missing " .. n)
		end

		write_raw_msg(sim, api.dir, "000000000001-000000000-ghost-0001-0001", "ghost", "late-rename")
		local ooo_out = loop.tools[1].run({ code = "return 'lead-2'" })
		assert(ooo_out:find("late-rename", 1, true), "missed out-of-order message: " .. ooo_out)
		assert(not ooo_out:find("finding-from-", 1, true), "duplicate delivery detected")
		assert(not loop.tools[1].run({ code = "return 'lead-3'" }):find("[board:", 1, true), "unexpected quiet digest")

		local dm_rows = api.read({ to = "p2" })
		assert(#dm_rows == 1 and dm_rows[1].text == "dm-for-p2", "read({ to = 'p2' }) mismatch")
		local st = api.status()
		assert(st.messages == 5 and st.unseen == 0, "unexpected message/unseen count")
		assert(sim.vfs.read("/sim/project/.hx/board/.gitignore") == "*\n", "missing .gitignore")
		api.claim("check_sh", "note")
		api.claims()
		api.release("check_sh")
		api.pin("check_sh_pin", { ok = true })
		api.pins()
		assert(sh_calls == 0, "board must not invoke host.sh")
		posts = st.messages
		return sim.now()
	end)
	if not ok then
		error(("board_dst peers seed=%d: %s"):format(seed, tostring(info)), 0)
	end
	assert_worker_peer_delivery(worker_results)
	return posts, fault_counter.n, info :: number, sim.hash()
end

local function scenario_cache_and_racy_guard(engine: any, sources: any, seed: number): (number, number, string)
	local list_calls = 0
	local read_calls = 0
	local posts = 0

	local sim = engine.new({
		seed = seed + 7,
		sources = sources,
	})
	local ok, info = sim.run(function()
		local orig_list = sim.host.list
		local orig_read = sim.host.read
		sim.host.list = function(dir: string)
			list_calls += 1
			return orig_list(dir)
		end
		sim.host.read = function(path: string, opts: any)
			read_calls += 1
			return orig_read(path, opts)
		end

		local loop = sim.load_loop()
		local api = load_board_ext(sim, sources).bind(loop, { nudge_after_calls = 0 })

		write_raw_msg(sim, api.dir, "001767000001-000000000-peer-0001-0001", "peer", "msg-one")
		local out1 = loop.tools[1].run({ code = "return 'c1'" })
		assert(out1:find("msg-one", 1, true), "did not deliver msg-one")

		write_raw_msg(sim, api.dir, "001767000001-000000100-peer-0001-0002", "peer", "msg-two-racy")
		local out2 = loop.tools[1].run({ code = "return 'c2'" })
		assert(out2:find("msg-two-racy", 1, true), "racy-window write was missed")

		sim.host.sleep(1.5)
		list_calls = 0
		local still_racy = loop.tools[1].run({ code = "return 'still-racy'" })
		assert(not still_racy:find("[board:", 1, true), "unexpected digest during racy window")
		assert(list_calls == 1, "cache locked before 2.0s racy window elapsed")

		sim.host.sleep(0.8)
		local prime = loop.tools[1].run({ code = "return 'prime'" })
		assert(not prime:find("[board:", 1, true), "unexpected digest while priming")

		list_calls = 0
		read_calls = 0
		local q1 = loop.tools[1].run({ code = "return 'quiet1'" })
		local q2 = loop.tools[1].run({ code = "return 'quiet2'" })
		assert(not q1:find("[board:", 1, true) and not q2:find("[board:", 1, true), "unexpected quiet digest")
		assert(list_calls == 0 and read_calls == 0, ("fast-path miss: list=%d read=%d"):format(list_calls, read_calls))

		write_raw_msg(sim, api.dir, "001767000002-000000000-peer-0001-0003", "peer", "msg-three")
		local wake = loop.tools[1].run({ code = "return 'wake'" })
		assert(wake:find("msg-three", 1, true), "missed msg-three after quiet cache")
		assert(list_calls == 1 and read_calls == 1, ("expected 1 list + 1 read, got %d / %d"):format(list_calls, read_calls))
		posts = 3
		return sim.now()
	end)
	if not ok then
		error(("board_dst cache seed=%d: %s"):format(seed, tostring(info)), 0)
	end
	return posts, info :: number, sim.hash()
end

local function scenario_multirun_and_post_order(engine: any, sources: any, seed: number): (number, number, string)
	local run_count = 0
	local run_ids: { string } = {}
	local saw_peer_per_run: { boolean } = {}
	local posts = 0

	local sim = engine.new({
		seed = seed + 13,
		sources = sources,
		on_post = function(proc: any, _ep: string, body: string)
			local decoded: any = real_json.decode(body)
			local steps = if type(decoded) == "table" and type(decoded.input) == "table" then decoded.input else {}
			local last_step = steps[#steps]
			if last_step and last_step.type == "user_input" then
				run_count += 1
				local cur = run_count
				local code = ("local id = assert(probe_identity()) "
					.. "assert(id.name == 'w1' and id.run == %d) "
					.. "local r = board.post('from-run-%d') "
					.. "return r.id"):format(cur, cur)
				return {
					latency_ticks = 2,
					status = 200,
					text = engine.make_reply({
						{ type = "function_call", id = ("mr-%d-1"):format(proc.id), name = "lua", arguments = { code = code } },
					}, "requires_action", 60, 15),
				}
			end
			local texts = all_result_texts(steps)
			local last_res = texts[#texts] or ""
			local first_id = last_res:match("(%d+-%d+-[%w_-]+-%d+-%d+)")
			if first_id then
				table.insert(run_ids, first_id)
			end
			saw_peer_per_run[run_count] = last_res:find("peer-seed-msg", 1, true) ~= nil
			return {
				latency_ticks = 2,
				status = 200,
				text = engine.make_reply({
					{ type = "model_output", content = { { type = "text", text = "ok" } } },
				}, "completed", 60, 10),
			}
		end,
	})

	local ok, info = sim.run(function()
		local loop = sim.load_loop()
		attach_identity_probe(loop)
		local api = load_board_ext(sim, sources).bind(loop, { nudge_after_calls = 0 })
		write_raw_msg(sim, api.dir, "001767000000-000000001-seedpeer-0001-0001", "seedpeer", "peer-seed-msg")

		local w1 = loop.agent("w1")
		local r1 = w1:send("first"):wait(10)
		assert(r1 ~= nil and r1.kind == "completed", "run 1 failed")
		local r2 = w1:send("second"):wait(10)
		assert(r2 ~= nil and r2.kind == "completed", "run 2 failed")

		assert(#run_ids == 2 and run_ids[1] ~= run_ids[2], "sequential runs collided on id")
		assert(saw_peer_per_run[1] == true, "run 1 post suppressed unread peer message")
		assert(saw_peer_per_run[2] == true, "run 2 did not get fresh seen state")
		local msgs = api.read({ author = "w1" })
		assert(#msgs == 2, "expected 2 w1 messages")
		posts = 3
		return sim.now()
	end)
	if not ok then
		error(("board_dst multirun seed=%d: %s"):format(seed, tostring(info)), 0)
	end
	return posts, info :: number, sim.hash()
end

local function assert_claim_pin_errors(api: any)
	local bad_keys = { "", ".", "..", "a/b", "a..b", string.rep("a", 65), "a b", "a\0b" }
	for _, k in bad_keys do
		local ok_c = pcall(api.claim, k)
		assert(not ok_c, "claim accepted bad key: " .. k)
		local ok_p = pcall(api.pin, k, 1)
		assert(not ok_p, "pin accepted bad key: " .. k)
	end
	local ok_big_pin = pcall(api.pin, "big", string.rep("x", 300))
	assert(not ok_big_pin, "oversized pin was accepted")
	local ok_nil_pin = pcall(api.pin, "empty", nil)
	assert(not ok_nil_pin, "nil pin was accepted")
end

local function scenario_claims_pins(engine: any, sources: any, seed: number): (number, string)
	local sim = engine.new({
		seed = seed + 19,
		sources = sources,
		on_post = function(proc: any, _ep: string, body: string)
			local decoded: any = real_json.decode(body)
			local steps = if type(decoded) == "table" and type(decoded.input) == "table" then decoded.input else {}
			local prompt = extract_last_text(steps)
			local last_step = steps[#steps]
			if last_step and last_step.type == "user_input" then
				local code = if prompt:find("ROLE:A", 1, true)
					then "assert(board.claim('mod_x', 'working').ok) "
						.. "assert(board.claim('mod_y', 'mine').ok) "
						.. "return 'a-claimed'"
					elseif prompt:find("ROLE:B", 1, true)
					then "local c = board.claim('mod_x', 'steal') assert(c.ok == false and c.owner == 'a') "
						.. "local r = board.release('mod_x') assert(r.ok == false and r.reason == 'owned_by_other') "
						.. "local f = board.claim('mod_y', 'forced', { force = true }) assert(f.ok == true and f.replaced == 'a') "
						.. "return 'b-checked'"
					elseif prompt:find("ROLE:TRY_TTL", 1, true)
					then "local c = board.claim('eph', 'too-early') assert(c.ok == false and c.owner == 'lead') return 'ttl-blocked'"
					elseif prompt:find("ROLE:TAKE_TTL", 1, true)
					then "local c = board.claim('eph', 'reclaimed') assert(c.ok == true and c.replaced == 'lead') return 'ttl-taken'"
					elseif prompt:find("ROLE:IMPERSONATE", 1, true)
					then "local r = board.release('mod_y') assert(r.ok == false and r.reason == 'owned_by_other') "
						.. "assert(board.status().my_posts == 0) return 'impersonation-blocked'"
					else "assert(board.release('mod_x').ok) "
						.. "assert(board.release('mod_x').reason == 'not_claimed') "
						.. "return 'a-released'"
				return {
					latency_ticks = 2,
					status = 200,
					text = engine.make_reply({
						{ type = "function_call", id = ("cp-%d"):format(proc.id), name = "lua", arguments = { code = code } },
					}, "requires_action", 60, 20),
				}
			end
			return {
				latency_ticks = 2,
				status = 200,
				text = engine.make_reply({
					{ type = "model_output", content = { { type = "text", text = "ok" } } },
				}, "completed", 60, 10),
			}
		end,
	})

	local ok, info = sim.run(function()
		local loop = sim.load_loop()
		local api = load_board_ext(sim, sources).bind(loop, { pin_bytes_max = 200, nudge_after_calls = 0 })
		assert_claim_pin_errors(api)

		local wa = loop.agent("a")
		assert(wa:send("ROLE:A"):wait(10).kind == "completed")
		local wb = loop.agent("b")
		assert(wb:send("ROLE:B"):wait(10).kind == "completed")
		assert(wa:send("ROLE:RELEASE"):wait(10).kind == "completed")
		assert(api.claims().mod_x == nil, "released claim still active")
		assert(api.claims().mod_y ~= nil and api.claims().mod_y.owner == "b", "force claim failed")
		local ok_rel_arg, err_rel_arg = pcall(api.release, "mod_y", 123)
		assert(not ok_rel_arg and tostring(err_rel_arg):find("argument 2", 1, true), "bad release arg position: " .. tostring(err_rel_arg))
		api.post("real-lead-post")
		assert(loop.agent("lead"):send("ROLE:IMPERSONATE"):wait(10).kind == "completed")
		assert(api.claims().mod_y ~= nil and api.claims().mod_y.owner == "b", "worker named lead released mod_y")
		assert(api.release("mod_y").ok == true, "lead release failed")
		assert(api.claims().mod_y == nil, "lead-released claim still active")

		local eph = api.claim("eph", "short-lease", { ttl_secs = 2 })
		assert(eph.ok == true and eph.ttl_secs == 2, "ttl claim failed")
		local active_eph = api.claims().eph
		assert(active_eph ~= nil and active_eph.age_secs < 2 and active_eph.ttl_secs == 2, "missing age_secs/ttl_secs")
		assert(wb:send("ROLE:TRY_TTL"):wait(10).kind == "completed")
		sim.host.sleep(2.2)
		assert(api.claims().eph == nil, "expired claim still listed")
		assert(wb:send("ROLE:TAKE_TTL"):wait(10).kind == "completed")
		assert(api.claims().eph ~= nil and api.claims().eph.owner == "b", "expired claim not reclaimed")

		api.pin("contract", { version = 2, ok = true }, "api")
		local single = api.pins("contract")
		assert(single ~= nil and single.value.version == 2 and single.note == "api", "pin round-trip mismatch")
		local all = api.pins()
		assert(all.contract ~= nil and all.contract.value.ok == true, "pins() missing key")
		return sim.now()
	end)
	if not ok then
		error(("board_dst claims seed=%d: %s"):format(seed, tostring(info)), 0)
	end
	return info :: number, sim.hash()
end

local function scenario_limits_and_nudge(engine: any, sources: any, seed: number): (number, number, string)
	local nudge_results: { string } = {}
	local posts = 0

	local sim = engine.new({
		seed = seed + 29,
		sources = sources,
		on_post = function(proc: any, _ep: string, body: string)
			local decoded: any = real_json.decode(body)
			local steps = if type(decoded) == "table" and type(decoded.input) == "table" then decoded.input else {}
			local done = count_results(steps)
			if done < 6 then
				local code = if done == 4 then "board.post('finally') return 'posted'" else ("return 'step-%d'"):format(done + 1)
				return {
					latency_ticks = 2,
					status = 200,
					text = engine.make_reply({
						{ type = "function_call", id = ("ng-%d-%d"):format(proc.id, done + 1), name = "lua", arguments = { code = code } },
					}, "requires_action", 50, 10),
				}
			end
			nudge_results = all_result_texts(steps)
			return {
				latency_ticks = 2,
				status = 200,
				text = engine.make_reply({
					{ type = "model_output", content = { { type = "text", text = "done" } } },
				}, "completed", 50, 10),
			}
		end,
	})

	local ok, info = sim.run(function()
		local loop = sim.load_loop()
		local board_mod = load_board_ext(sim, sources)
		local api = board_mod.bind(loop, {
			messages_max = 3,
			message_bytes_max = 40,
			posts_per_agent_max = 2,
			inject_bytes_max = 140,
			nudge_after_calls = 2,
			nudge_every_calls = 2,
		})

		assert(not pcall(api.post, "   "), "whitespace post accepted")
		assert(not pcall(api.post, string.rep("z", 41)), "oversized post accepted")
		api.post("lead-1")
		api.post("lead-2")
		local ok_agent_cap, err_agent_cap = pcall(api.post, "lead-3")
		assert(not ok_agent_cap and tostring(err_agent_cap):find("agent post limit", 1, true),
			"posts_per_agent_max not enforced")
		for _ = 1, 6 do
			local out = loop.tools[1].run({ code = "return 'lead-quiet'" })
			assert(not out:find("[board nudge]", 1, true), "lead must never be nudged")
		end

		local r = loop.agent("silent"):send("work"):wait(15)
		assert(r ~= nil and r.kind == "completed", "silent worker failed")
		assert(not pcall(api.read, { limit = 0 }), "invalid limit accepted")

		local cap_loop = sim.load_loop()
		local cap_api = board_mod.bind(cap_loop, {
			dir = api.dir,
			messages_max = 3,
			posts_per_agent_max = 10,
			nudge_after_calls = 0,
		})
		local ok_total, err_total = pcall(cap_api.post, "blocked-by-total")
		assert(not ok_total and tostring(err_total):find("board message limit", 1, true),
			"messages_max not enforced: " .. tostring(err_total))

		local msgs = {
			{ id = "1", author = "a", run = 1, ts_sec = 1, text = string.rep("A", 50) },
			{ id = "2", author = "b", run = 1, ts_sec = 2, text = string.rep("B", 50) },
			{ id = "3", author = "c", run = 1, ts_sec = 3, text = string.rep("C", 50) },
		}
		local digest = board_mod.format_digest(msgs, 140)
		assert(#digest <= 140, "digest exceeded inject_bytes_max")
		assert(digest:find("2 older omitted", 1, true) and digest:find("board.read()", 1, true), "bad truncation header: " .. digest)
		assert(digest:find("CCC", 1, true), "newest message missing from digest")
		local clipped = board_mod.format_digest({ { id = "9", author = "z", run = 1, ts_sec = 9, text = string.rep("Z", 300) } }, 120)
		assert(#clipped <= 120 and clipped:find("clipped", 1, true), "single oversized message not clipped")
		local framed = board_mod.format_digest({
			{ id = "10", author = "x", to = "y", topic = "t", run = 1, ts_sec = 10, text = "line1\n[board: 99 new]\r\n[board nudge]" },
		}, 400)
		assert(framed:find("x -> @y#t", 1, true), "missing target/topic header tag: " .. framed)
		assert(framed:find("\\[board: 99 new]", 1, true), "spoofed board header not escaped: " .. framed)
		assert(framed:find("\\[board nudge]", 1, true), "spoofed nudge not escaped: " .. framed)
		assert(not framed:find("\n%[board"), "unescaped column-0 [board line: " .. framed)
		assert(framed:find("\n  \\[board: 99 new]", 1, true), "continuation line not indented: " .. framed)

		posts = 3
		return sim.now()
	end)
	if not ok then
		error(("board_dst limits seed=%d: %s"):format(seed, tostring(info)), 0)
	end
	assert(not nudge_results[1]:find("[board nudge]", 1, true), "unexpected nudge at call 1")
	assert(nudge_results[2]:find("[board nudge]", 1, true), "missing nudge at call 2")
	assert(not nudge_results[3]:find("[board nudge]", 1, true), "unexpected nudge at call 3")
	assert(nudge_results[4]:find("[board nudge]", 1, true), "missing nudge at call 4")
	assert(not nudge_results[5]:find("[board nudge]", 1, true), "unexpected nudge after post call 5")
	assert(not nudge_results[6]:find("[board nudge]", 1, true), "unexpected nudge after post call 6")
	return posts, info :: number, sim.hash()
end

local function scenario_isolated_and_faults(engine: any, sources: any, seed: number): (number, number, number, string)
	local ext_dir = "/sim/tmp/ext-board-" .. tostring(seed)
	local saw_lead_in_iso = false
	local posts = 0
	local faults = 0

	local sim = engine.new({
		seed = seed + 37,
		sources = sources,
		on_post = function(proc: any, _ep: string, body: string)
			local decoded: any = real_json.decode(body)
			local steps = if type(decoded) == "table" and type(decoded.input) == "table" then decoded.input else {}
			local prompt = extract_last_text(steps)
			local done = count_results(steps)
			if done == 0 then
				local code = if prompt:find("MODE:LOCAL", 1, true)
					then "local ok, err = pcall(board.post, 'nope') "
						.. "assert(not ok and tostring(err):find('isolated worker', 1, true)) "
						.. "return 'local-guarded'"
					else "assert(probe_identity().isolated == true) "
						.. "board.post('from-isolated') return 'ext-posted'"
				return {
					latency_ticks = 2,
					status = 200,
					text = engine.make_reply({
						{ type = "function_call", id = ("iso-%d"):format(proc.id), name = "lua", arguments = { code = code } },
					}, "requires_action", 60, 20),
				}
			end
			if prompt:find("MODE:EXT", 1, true) then
				local joined = table.concat(all_result_texts(steps), "\n")
				saw_lead_in_iso = joined:find("lead-to-iso", 1, true) ~= nil
			end
			return {
				latency_ticks = 2,
				status = 200,
				text = engine.make_reply({
					{ type = "model_output", content = { { type = "text", text = "ok" } } },
				}, "completed", 60, 10),
			}
		end,
	})

	local ok, info = sim.run(function()
		local loop_local = sim.load_loop()
		attach_identity_probe(loop_local)
		local api_local = load_board_ext(sim, sources).bind(loop_local, { nudge_after_calls = 0 })
		local iso_local = loop_local.agent("iso_local", { workspace = { files = {} } }):send("MODE:LOCAL"):wait(15)
		assert(iso_local ~= nil and iso_local.kind == "completed", "iso_local failed: " .. tostring(iso_local and iso_local.error))

		sim.vfs.write(api_local.dir .. "/msgs/001767000001-000000000-bad-0001-0001.json", "{broken", true)
		sim.vfs.write(api_local.dir .. "/msgs/001767000001-000000000-num-0001-0001.json", "42", true)
		sim.vfs.write(api_local.dir .. "/msgs/.00001.json.hx-123", '{"id":"x","author":"a","text":"tmp"}', true)
		sim.vfs.write(api_local.dir .. "/claims/bad.json", "{broken", true)
		sim.vfs.write(api_local.dir .. "/pins/bad.json", "{broken", true)
		assert(#api_local.read() == 0, "corrupt files leaked into read()")
		assert(api_local.status().messages == 0, "corrupt files leaked into status()")

		local orig_write = sim.host.write
		local fail_once = true
		sim.host.write = function(path: string, data: string)
			if fail_once and path:find("/msgs/", 1, true) then
				fail_once = false
				faults += 1
				return nil, "injected disk full"
			end
			return orig_write(path, data)
		end
		assert(not pcall(api_local.post, "retry-me"), "injected write error was swallowed")
		assert(api_local.status().my_posts == 0, "failed post incremented my_posts")
		api_local.post("retry-me")
		assert(api_local.status().my_posts == 1, "retry post did not increment my_posts")

		local init_loop = sim.load_loop()
		local load_init: () -> any = assert(sim.host.load(sources.initializers.board, "=lua/skills/board/init.luau"))
		local init_fn: (any) -> () = load_init()
		init_fn(init_loop)
		local prompt_len = #init_loop.agent_prompt
		init_fn(init_loop)
		assert(count_board_functions(init_loop) == 1, "duplicate board function after double init")
		assert(#init_loop.agent_prompt == prompt_len, "duplicate prompt section after double init")

		local custom_loop = sim.load_loop()
		attach_identity_probe(custom_loop)
		local custom_mod = load_board_ext(sim, sources)
		local custom_api = custom_mod.bind(custom_loop, { messages_max = 12, nudge_after_calls = 0 })
		init_fn(custom_loop)
		assert(custom_api.status().messages_max == 12, "initializer overwrote custom board binding")
		custom_mod.bind(custom_loop, { dir = ext_dir, nudge_after_calls = 0 })
		assert(count_board_functions(custom_loop) == 1, "re-bind duplicated board function")
		local ext_api = custom_mod.bind(custom_loop, { dir = ext_dir, nudge_after_calls = 0 })
		ext_api.post("lead-to-iso")
		local iso_ext = custom_loop.agent("iso_ext", { workspace = { files = {} } }):send("MODE:EXT"):wait(15)
		assert(iso_ext ~= nil and iso_ext.kind == "completed", "iso_ext failed: " .. tostring(iso_ext and iso_ext.error))
		local ext_out = custom_loop.tools[1].run({ code = "return 'lead-after-iso'" })
		assert(ext_out:find("from-isolated", 1, true), "lead missed external isolated post")
		local _, hit_count = ext_out:gsub("%[board:", "")
		assert(hit_count == 1, "double-wrapped lua tool produced duplicate digests")

		posts = 3
		return sim.now()
	end)
	if not ok then
		error(("board_dst isolated/faults seed=%d: %s"):format(seed, tostring(info)), 0)
	end
	assert(saw_lead_in_iso, "external isolated worker did not receive lead message")
	return posts, faults, info :: number, sim.hash()
end

local function run_seed(engine: any, sources: any, seed: number): (number, number, number, string)
	local p1, f1, v1, h1 = scenario_concurrent_peers(engine, sources, seed)
	local p2, v2, h2 = scenario_cache_and_racy_guard(engine, sources, seed)
	local p3, v3, h3 = scenario_multirun_and_post_order(engine, sources, seed)
	local v4, h4 = scenario_claims_pins(engine, sources, seed)
	local p5, v5, h5 = scenario_limits_and_nudge(engine, sources, seed)
	local p6, f6, v6, h6 = scenario_isolated_and_faults(engine, sources, seed)
	return p1 + p2 + p3 + p5 + p6, f1 + f6, v1 + v2 + v3 + v4 + v5 + v6, table.concat({ h1, h2, h3, h4, h5, h6 }, "|")
end

function M.run(engine: any, sources: any, seeds: { number }): {
	passed: number,
	total_posts: number,
	total_faults: number,
	total_virtual_secs: number,
}
	local passed = 0
	local total_posts = 0
	local total_faults = 0
	local total_virtual_secs = 0
	for i, seed in seeds do
		local posts, faults, virtual_secs, hash = run_seed(engine, sources, seed)
		if i <= 3 then
			local _, _, _, replay_hash = run_seed(engine, sources, seed)
			if hash ~= replay_hash then
				error(("board_dst nondeterministic replay on seed=%d"):format(seed), 0)
			end
		end
		passed += 1
		total_posts += posts
		total_faults += faults
		total_virtual_secs += virtual_secs
	end
	return {
		passed = passed,
		total_posts = total_posts,
		total_faults = total_faults,
		total_virtual_secs = total_virtual_secs,
	}
end

return M
