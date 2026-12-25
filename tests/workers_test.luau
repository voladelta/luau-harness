local loop = assert(host.load(host.default_loop, "=loop"))()
local here = debug.info(1, "s"):gsub("[^/]*$", "")
local T = assert(host.load(assert(host.read(here .. "check.luau")), "=check"))()
local check, has, raises = T.check, T.has, T.raises

local function answer(text, output, thoughts, continuation)
	return 200, json.encode({
		status = if continuation then "requires_continuation" else "completed",
		steps = { { type = "model_output", content = { { type = "text", text = text } } } },
		usage = { total_input_tokens = 11, total_cached_tokens = 2, total_output_tokens = output,
			total_thought_tokens = thoughts },
		continuation_token = continuation,
	})
end

local calls = 0
host.sleep = function() end
host.post = function(_, body)
	calls += 1
	local request = json.decode(body)
	local task = request.input[1].content[1].text
	local cap = request.generation_config.max_output_tokens
	if task == "retry" and calls == 1 then
		return 503, "try again"
	elseif task == "segments" then
		if calls == 1 then
			assert(cap == 100)
			return answer("part", 70, 5, "more")
		end
		return answer("cap" .. cap, 25)
	elseif task == "bypass" then
		local output = loop.tools[1].run({ code = 'return host.post("session", "{}")' })
		return answer(output, 2)
	elseif task == "unknown" then
		return answer("unknown")
	elseif task == "negative" then
		return answer("bad", -5)
	elseif task == "fraction" then
		return answer("bad", 1.5)
	elseif task == "text" then
		return answer("bad", "oops")
	elseif task == "badthought" then
		return answer("bad", 5, -2)
	elseif task == "compact" then
		if calls == 1 then
			return 200, json.encode({
				status = "requires_action",
				steps = { { type = "function_call", id = "c1", name = "lua", arguments = { code = "return 1" } } },
				usage = { total_input_tokens = 11, total_cached_tokens = 2,
					total_output_tokens = 5, total_thought_tokens = 0 },
			})
		end
		return answer("summary")
	elseif task == "overflow" then
		return answer("excess", 101)
	elseif task == "auth" then
		return 401, "unauthorized"
	elseif task == "stall" then
		while true do end
	end
	return answer(tostring(#request.input), 7, 3)
end

local fresh = loop.agent("clean", { fresh = true, allowance = { requests = 2, output_tokens = 100 } })
for _ = 1, 2 do
	local result = fresh:send("count"):wait()
	check("fresh context", result.text, "1")
	check("usage includes reasoning", result.usage.output, 10)
	check("known usage", result.usage.complete, true)
	check("one request", result.usage.requests, 1)
	check("immutable", table.isfrozen(result.usage), true)
end
local split = fresh:send("segments"):wait()
check("continuation text stays joined", split.text, "partcap25")
check("segments charged once", split.usage.output, 100)
check("all inputs", split.usage.input, 22)
check("cached", split.usage.cached, 4)
local limited = loop.agent("one", { fresh = true, allowance = { requests = 1 } })
local denied = limited:send("retry"):wait()
check("no retry past allowance", denied.reason, "requests")
check("one attempted call", denied.usage.requests, 1)
check("unreported usage retained", denied.usage.complete, false)
local retry = loop.agent("two", { allowance = { requests = 2 } }):send("retry"):wait()
check("retry succeeds", retry.kind, "completed")
check("retry counted", retry.usage.requests, 2)
check("first call uncertain", retry.usage.complete, false)
has("tool calls cannot bypass allowance", fresh:send("bypass"):wait().text, "cannot call the session")
local bounded = fresh:send("retry"):wait()
check("unknown consumption blocks retry", bounded.reason, "unknown usage")
check("uncertain reservation", bounded.usage.complete, false)
local unknown = fresh:send("unknown"):wait()
check("missing usage fails closed", unknown.reason, "unknown usage")
check("missing usage", unknown.usage.complete, false)
for _, task in { "negative", "fraction", "text" } do
	local bad = fresh:send(task):wait()
	check("malformed output " .. task, bad.reason, "unknown usage")
	check("malformed output count " .. task, bad.usage.output, 0)
end
local bad_thought = fresh:send("badthought"):wait()
check("malformed reasoning", bad_thought.reason, "unknown usage")
check("valid visible count retained", bad_thought.usage.output, 5)
local exceeded = fresh:send("overflow"):wait()
check("provider overrun", exceeded.reason, "output_tokens")
check("actual usage retained", exceeded.usage.output, 101)
local auth = fresh:send("auth"):wait()
check("terminal error", auth.kind, "failed")
check("no retry", auth.usage.requests, 1)
local timeout = loop.agent("slow", { allowance = { seconds = 0.2 } }):send("stall"):wait()
check("deadline", timeout.reason, "timeout")
check("in-flight request", timeout.usage.complete, false)
raises("reject zero", "invalid allowance", loop.agent, "bad", { allowance = { requests = 0 } })
raises("require fresh", "fresh execution", loop.agent, "bad", { workspace = { files = {} }, fresh = false })
raises("artifacts stay inside", "invalid workspace path", loop.agent, "bad",
	{ workspace = { files = {} }, artifacts = { "../out" } })

local batch = {}
for i, cap in { 10, 12, 18 } do
	batch[i] = loop.agent("peer" .. i, { allowance = { output_tokens = cap } }):send("count")
end
local total = 0
for _, result in loop.wait.all(batch) do
	check("independent child succeeded", result.kind, "completed")
	total += result.usage.output
end
check("reconciled parallel output", total, 30)

local previous_compact = loop.compact_at
loop.compact_at = 1
local compacted = loop.agent("compact", { fresh = true, allowance = { requests = 2, output_tokens = 100 } })
	:send("compact"):wait()
loop.compact_at = previous_compact
check("compaction honors terminal allowance", compacted.reason, "unknown usage")
check("compaction request counted", compacted.usage.requests, 2)
check("compaction leaves reservation uncertain", compacted.usage.complete, false)

local original_tools, original_post = loop.tools, host.post
loop.tools = {{
	name = "submit",
	description = "Submit one result",
	finish_worker = true,
	parameters = { type = "object", properties = { value = { type = "string" } }, required = { "value" } },
	run = function(args)
		return "receipt " .. args.value, args.value == "reject"
	end,
}}
host.post = function(_, body)
	local request = json.decode(body)
	local input = request.input
	local last = input[#input]
	if last.type == "function_result" then
		return answer("continued", 3, 0)
	end
	local task = last.content[1].text
	if task == "follow" then
		assert(#input == 4 and input[3].type == "function_result")
		return answer(input[3].result[1].text, 3, 0)
	end
	local steps = {{ type = "function_call", id = "s1", name = "submit", arguments = { value = task } }}
	if task == "multiple" then
		table.insert(steps, { type = "function_call", id = "s2", name = "submit", arguments = { value = task } })
	end
	return 200, json.encode({
		status = if task == "truncated" then "incomplete" else "requires_action",
		steps = steps,
		usage = { total_input_tokens = 20, total_cached_tokens = 0, total_output_tokens = 7, total_thought_tokens = 3 },
	})
end
local submitter = loop.agent("submitter", { allowance = { requests = 1, output_tokens = 10 } })
local submitted = submitter:send("accepted"):wait()
check("submit completes without another request", submitted.kind, "completed")
check("tool text is the report", submitted.text, "receipt accepted")
check("submission charge", submitted.usage.output, 10)
check("submission requests", submitted.usage.requests, 1)
check("submission metered", submitted.usage.complete, true)
check("retained transcript ends in real tool result", submitter:send("follow"):wait().text, "receipt accepted")
local retrying = loop.agent("retrying", { fresh = true, allowance = { requests = 2 } })
for _, task in { "reject", "multiple", "truncated" } do
	local result = retrying:send(task):wait()
	check(task .. " requires another request", result.usage.requests, 2)
	check(task .. " did not finish locally", result.text, "continued")
end
local lead = loop.Conversation.new()
lead:say("lead")
loop.turn("system", lead)
check("lead still receives the final reply", lead.steps[#lead.steps].content[1].text, "continued")

check("agent_budget is nil outside a worker", loop.agent_budget(), nil)
local budget_file = host.env("TMPDIR") .. "/hx-budget-test.json"
loop.tools = {{
	name = "probe",
	description = "Inspect budget",
	parameters = { type = "object", properties = {}, required = {} },
	run = function()
		host.write(budget_file, json.encode(loop.agent_budget()))
		return "ok"
	end,
}}
local budget_step = 0
host.post = function()
	budget_step += 1
	if budget_step == 1 then
		return 200, json.encode({
			status = "requires_action",
			steps = {{ type = "function_call", id = "b1", name = "probe", arguments = {} }},
			usage = { total_input_tokens = 10, total_cached_tokens = 0, total_output_tokens = 11, total_thought_tokens = 4 },
		})
	end
	return answer("done", 5, 0)
end
local budgeted = loop.agent("budgeted", { fresh = true, allowance = { requests = 3, output_tokens = 50 } })
	:send("check"):wait()
check("budgeted worker completes", budgeted.kind, "completed")
local seen_budget = json.decode(assert(host.read(budget_file)))
check("budget tracks used requests", seen_budget.requests_used, 1)
check("budget tracks left requests", seen_budget.requests_left, 2)
check("budget tracks used output", seen_budget.output_used, 15)
check("budget tracks left output", seen_budget.output_left, 35)
loop.tools, host.post = original_tools, original_post

if host.sandboxed then
	local parent = host.cwd
	assert(host.write(".hx/prompt.md", "PARENT_CANARY"))
	assert(host.write("hidden.txt", "secret"))
	assert(host.write("src/example", "selected"))
	assert(host.write("notes", "hello"))
	assert(host.sh("ln -sf hidden.txt link").code == 0)
	loop.tools[1].run({ code = "parent_secret = 'inherited'" })
	loop.request = function(system, steps)
		assert(not system:find("PARENT_CANARY", 1, true))
		assert(not system:find("hidden.txt", 1, true))
		assert(not host.read(parent .. "/hidden.txt"))
		assert(not host.read(here .. "check.luau"), "inherited --ro grant")
		assert(host.sh({ "cat", parent .. "/hidden.txt" }).code ~= 0)
		assert(not host.read("notes", { beneath = true, max_bytes = 4 }))
		assert(not host.read(host.cwd .. "/notes", { beneath = true }))
		assert(not host.read("hidden.txt"))
		assert(host.read("src/example") == "selected")
		assert(loop.tools[1].run({ code = "return tostring(parent_secret)" }) == "nil")
		local action = steps[1].content[1].text
		if action == "nested" then
			assert(host.sh("ln -s src result").code == 0)
		elseif action == "locked" then
			assert(host.sh({ "mkdir", "locked" }).code == 0)
			assert(host.write("locked/file", "x"))
			assert(host.sh({ "chmod", "000", "locked" }).code == 0)
		elseif action == "link" then
			assert(host.sh("ln -s notes result").code == 0)
		elseif action == "write" then
			assert(host.write("result", host.read("notes")))
		end
		return { status = "completed", steps = { { type = "model_output",
			content = { { type = "text", text = host.cwd } } } } }
	end
	local files = { "src", "notes" }
	local staged = loop.agent("staged", { workspace = { files = files }, artifacts = { "result" } })
	files[2] = "hidden.txt"
	check("same settings reuse the worker", loop.agent("staged", {
		workspace = { files = { "src", "notes" } }, artifacts = { "result" }
	}), staged)
	raises("reject changing files", "paths already set", loop.agent, "staged", { workspace = { files = {} } })
	local result = staged:send("write"):wait()
	check("scoped run", result.kind, "completed")
	check("declared artifact", result.artifacts and result.artifacts.result, "hello")
	check("staging removed", host.stat(result.text), nil)
	check("missing required file", staged:send("missing"):wait().kind, "failed")
	check("artifact link", staged:send("link"):wait().kind, "failed")
	local nested = loop.agent("nested", { workspace = { files = { "src", "notes" } },
		artifacts = { "result/example" } })
	check("link in artifact directory", nested:send("nested"):wait().kind, "failed")
	local locked = loop.agent("locked", { workspace = { files = { "src", "notes" } } }):send("locked"):wait()
	check("read-only workspace run", locked.kind, "completed")
	check("read-only workspace removed", host.stat(locked.text), nil)
	local link = loop.agent("link", { workspace = { files = { "link" } } }):send("write"):wait()
	has("input link refused", link.error, "workspace link")
else
	local result = loop.agent("unsafe", { workspace = { files = {} } }):send("write"):wait()
	has("sandbox required", result.error, "requires the sandbox")
end
T.done("workers")
