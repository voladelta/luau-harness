local loop = assert(host.load(host.default_loop, "=loop"))()
local dir = host.env("TMPDIR") .. "/"

local here = (debug.info(1, "s"):gsub("[^/]*$", ""))
local checks = assert(host.load(assert(host.read(here .. "check.luau")), "=" .. here .. "check.luau"))()
local check, has, lacks, raises = checks.check, checks.has, checks.lacks, checks.raises

local agents
for _, fn in loop.functions do
	if fn.name == "agents" then
		agents = fn.run
	end
end

mark = "nobody's"
local systems = {}
loop.system_prompt = function()
	table.insert(systems, "built")
	return "the session's prompt"
end
local function call(steps, code)
	return { status = "requires_action", steps = { { type = "function_call", id = "c" .. #steps, name = "lua", arguments = { code = code } } } }
end
local function says(words)
	return { status = "completed", steps = { { type = "model_output", content = { { type = "text", text = words } } } } }
end
loop.request = function(system, steps, model)
	local last = steps[#steps]
	if last.type == "function_result" then
		return says("ran: " .. last.result[1].text)
	end
	local told: string = last.content[#last.content].text
	local command = told:match("^run: (.*)$")
	if command then
		local code = ("return bash(%q)"):format(command)
		return call(steps, code)
	end
	local code = told:match("^lua: (.*)$")
	if code then
		return call(steps, code)
	end
	local words = told:match("^say: (.*)$")
	if told == "count" then
		words = ("%d steps"):format(#steps)
	elseif told == "functions" then
		local names = {}
		for name in loop.tools[1].description():gmatch("\n%- ([%w_]+)%(") do
			table.insert(names, name)
		end
		words = table.concat(names, " ") .. " on " .. tostring(model) .. " under: " .. system
	elseif told == "global" then
		words = "mark was " .. tostring(mark)
		mark = "the agent's"
	elseif told == "fail" then
		error("the model request failed (500): no", 0)
	end
	return says(words or "what?")
end

check("with no agents, it says so", agents(), "You have no agents yet: give agents a list of tasks.")

raises("tasks that are no table", "argument 1 (tasks) must be a table, not string", agents, "do it")
raises("a table that is no list", "tasks is a list", agents, { parser = "do it" })
raises("a task without a name", 'task 2 must be a table { name = "...", task = "..." }', agents,
	{ { name = "a", task = "say: a" }, { task = "say: b" } })
raises("a name that is no name", "a name is up to 40 letters, digits, _ and -", agents, { { name = "a b", task = "say: a" } })
raises("an empty task", "the task for a is empty", agents, { { name = "a", task = " \n" } })
raises("one name twice", "a is given two tasks in one call", agents, { { name = "a", task = "say: 1" }, { name = "a", task = "say: 2" } })
raises("a gap cannot launch a partial batch", "tasks is a list", agents,
	{ [1] = { name = "first", task = "count" }, [3] = { name = "last", task = "count" } })
check("a call that fails sends nothing", agents(), "You have no agents yet: give agents a list of tasks.")

host.sh({ "mkfifo", dir .. "meet" })
loop.agent_seconds = 5
local reports = agents({
	{ name = "first", task = ("run: cat %smeet; echo one > %sone.txt; echo made one"):format(dir, dir) },
	{ name = "second", task = ("run: echo two > %stwo.txt; : > %smeet; echo made two"):format(dir, dir) },
})
loop.agent_seconds = 1800
lacks("two agents that meet at a fifo work side by side", reports, "stopped at")
check("their reports come back in the order they were named", (reports:gsub("in %d+ s", "in N s")),
	"[agent first: done in N s]\nran: made one\n[exit 0]\n\n[agent second: done in N s]\nran: made two\n[exit 0]")
check("the first did its work", host.read(dir .. "one.txt"), "one\n")
check("and the second", host.read(dir .. "two.txt"), "two\n")
check("the agents' prompt was built once", #systems, 1)

reports = agents({ { name = "first", task = "count" }, { name = "third", task = "count" } })
has("the agent sent more has what it did", reports, "[agent first: done in 0 s]\n5 steps")
has("a new one starts empty", reports, "[agent third: done in 0 s]\n1 steps")
has("one task alone", agents({ name = "third", task = "say: again" }), "again")
check("a report is given once", agents(),
	"No agent is at work, and you have every report. Your agents so far: first, second, third.")

loop.agent_model = "some-model"
local told = agents({ { name = "first", task = "functions" } })
has("an agent has the functions", told, "bash read write edit see skill ext on some-model")
lacks("but not agents", told, "ext agents")
has("its prompt is the session's and the agents' paragraph", told,
	"under: the session's prompt\n\n# Working beside other agents\n\nYou are one of several agents at work in this directory")
check("the lead keeps its model", loop.model, host.model)
check("and its functions", loop.functions[#loop.functions].name, "agents")
loop.agent_model = nil
loop.workflow = "RPI"
assert(host.load(host.initializers.rpi, "=rpi"))()(loop)
has("the rpi initializer selects the worker model",
	agents({ { name = "first", task = "functions" } }), "on gemini-4-helium")
loop.workflow = nil
loop.agent_model = "some-model"

mark = "the lead's"
has("an agent sees the lead's globals", agents({ { name = "first", task = "global" } }), "mark was the lead's")
check("and does not change them", mark, "the lead's")
has("nor does its next run see what its last one set", agents({ { name = "first", task = "global" } }), "mark was the lead's")

local failed = agents({ { name = "second", task = "fail" } })
has("a failed turn says why", failed, "[agent second: failed after 0 s: the model request failed (500): no]\n(it said nothing)")
has("and the agent goes on from there", agents({ { name = "second", task = "count" } }), "5 steps")

loop.agent_seconds = 1
local late = agents({ { name = "slow", task = "run: sleep 20; echo never" } })
has("a run past its time is stopped", late, "[agent slow: stopped at the 1 s one run may take]")
loop.agent_seconds = 1800
has("and the agent can still be sent more", agents({ { name = "slow", task = "count" } }), "4 steps")

local killed = agents({ { name = "slow", task = "run: kill -9 $PPID" } })
has("a killed agent is reported", killed, "[agent slow: stopped after 0 s (the child ended without a result")
has("and has the conversation it had before", agents({ { name = "slow", task = "count" } }), "6 steps")

host.write(dir .. "lead.txt", "the lead's")
host.write(dir .. "kept.txt", "old")
local wrote = agents({
	{ name = "writer", task = ("lua: write(%q, 'a') edit(%q, 'a', 'b') write(%q, 'new') return 'ok'"):format(dir .. "w1.txt", dir .. "w1.txt", dir .. "kept.txt") },
	{ name = "raw", task = ("lua: host.sleep(0.05) assert(host.write(%q, 'own')) return write(%q, 'next')"):format(dir .. "own.txt", dir .. "own.txt") },
	{ name = "clasher", task = ("lua: host.sleep(0.05) run({'tee', %q}, {input='theirs'}) return write(%q, 'mine')"):format(dir .. "other.txt", dir .. "other.txt") },
	{ name = "reader", task = ("lua: host.sleep(0.05) run({'tee', %q}, {input='theirs'}) read(%q) return write(%q, 'mine')"):format(dir .. "read.txt", dir .. "read.txt", dir .. "read.txt") },
})
has("a report names the files written, each once", wrote, ("[agent writer: done in 0 s]\n[wrote, with write and edit: %sw1.txt, %skept.txt]\nran: ok"):format(dir, dir))
check("raw writes by the same agent refresh its revision", host.read(dir .. "own.txt"), "next")
has("a file written since the task began, by another, is not overwritten", wrote, "other.txt was written while agents share this directory, and not by your write or edit")
check("and stays as it was", host.read(dir .. "other.txt"), "theirs")
has("once read, it can be", wrote, ("ran: wrote 4 bytes to %sread.txt"):format(dir))
check("a file from before the task is the agent's to overwrite", host.read(dir .. "kept.txt"), "new")
host.write(dir .. "w1.txt", "changed between its tasks")
has("an agent sent back still knows what it wrote, and does not overwrite a change made since",
	agents({ name = "writer", task = ("lua: return write(%q, 'stale')"):format(dir .. "w1.txt") }),
	"w1.txt has changed since you last read or wrote it")
check("so the change stays", host.read(dir .. "w1.txt"), "changed between its tasks")
lacks("a report of an agent that wrote nothing names no files", agents({ name = "writer", task = "say: idle" }), "[wrote")

host.sh({ "mkdir", "-p", ".hx" })
local logged = agents({ name = "logged", task = "say: hello" })
host.sh({ "rm", "-rf", ".hx" })
lacks("outside a turn there is no conversation file to name", logged, "[its conversation:")

local began = os.clock()
local patience = loop.agent_wait
loop.agent_wait = 0.3
agents({ { name = "long", task = "run: sleep 30; echo never" } })
loop.agent_wait = 10
local stopped = agents({ { name = "long", stop = true } })
has("an agent at work can be stopped", stopped, "[agent long: stopped as you asked, after")
check("without waiting for its command", os.clock() - began < 10, true)
has("and has the conversation it had before", agents({ { name = "long", task = "count" } }), "1 steps")
raises("an idle agent has nothing to stop", "long is not at work, so there is nothing to stop", agents, { { name = "long", stop = true } })
raises("nor has one that does not exist", "nobody is not at work", agents, { name = "nobody", stop = true })
loop.agent_wait = patience
raises("a stop takes no task", "task 1 has a task and stop = true", agents, { { name = "long", stop = true, task = "count" } })

loop.agent_limit = 1
loop.agent_wait = 0.3
local busy = agents({ { name = "first", task = "run: sleep 1; echo a" }, { name = "second", task = "run: sleep 1; echo b" } })
has("the first is at work", busy, "[agent first: still at work, 0 s so far]")
has("the second waits for its place", busy, "[agent second: waiting for one of the 1 places at work]")
has("and the lead is told how to wait", busy, "agents() with no tasks waits for the agents still at work.")
raises("an agent at work takes no second task", "first is still at work on its last task", agents, { { name = "first", task = "count" } })
raises("nor does one that waits", "second is still at work on its last task", agents, { { name = "second", task = "count" } })
has("one that waits is stopped before it begins", agents({ { name = "second", stop = true } }), "[agent second: stopped as you asked, before it began]")
agents({ { name = "second", task = "run: sleep 1; echo b" } })
loop.agent_wait = 10
local rest = agents()
has("waiting gives the first report", rest, "ran: a\n[exit 0]")
has("and the second, which ran after it", rest, "ran: b\n[exit 0]")
lacks("with nobody left at work", rest, "still at work")

local previous_request = loop.request
local previous_seconds = loop.agent_seconds
host.sh({ "mkdir", "-p", ".hx" })
loop.agent_seconds = 0.2
loop.request = function(system, steps, model)
	if steps[#steps].type == "user_input" and steps[#steps].content[1].text == "sleepy-task" then
		host.sleep(5)
	end
	return previous_request(system, steps, model)
end
local lead_talk = loop.Conversation.new()
lead_talk:say('lua: return agents({ name = "sleepy", task = "sleepy-task" })')
loop.turn("the session's prompt", lead_talk)
loop.agent_seconds = previous_seconds
loop.request = previous_request
local final_text = lead_talk.steps[#lead_talk.steps].content[1].text
local saved_log = final_text:match("%[its conversation: (%.hx/log/[^%]]+%.json)%]")
check("a timed-out agent inside a turn names its conversation file", saved_log ~= nil, true)
local saved = saved_log and json.decode(host.read(saved_log) or "{}")
check("and its log holds the message it timed out on", saved and saved.steps and saved.steps[1] and saved.steps[1].content[1].text, "sleepy-task")
host.sh({ "rm", "-rf", ".hx" })

local raw = host.spawn(function() return "raw" end)
loop.agent_limit = 2
local worker = loop.agent("block")
local blocked = worker:send("run: sleep 30")
local ready = loop.agent("ready"):send("say: first")
check("a zero wait polls", blocked:wait(0), nil)
raises("a busy agent refuses a concurrent request", "still at work", worker.send, worker, "count")
local first = loop.wait.any({ blocked, ready }, 5)
check("wait.any returns before the blocked job", first.name, "ready")
check("the result names its request", first.id, ready.id)
check("a completed request is reusable", ready:wait(0), first)
check("a finished request cannot be cancelled", ready:cancel(), false)
check("a wait.all deadline leaves completed results available", loop.wait.all({ ready, blocked }, 0), nil)
check("request cancellation is accepted", blocked:cancel(), true)
check("request cancellation is idempotent", blocked:cancel(), false)
local both = loop.wait.all({ blocked, ready }, 5)
check("wait.all preserves the input order", both[1].kind, "cancelled")
check("wait.any leaves the result in wait.all", both[2], first)
check("no other child was consumed", host.wait(2), raw)
local again = worker:send("count")
check("an old handle cannot stop a new run", blocked:cancel(), false)
check("follow-up after cancellation", again:wait().text, "1 steps")
check("a new request does not invalidate the old one", blocked:wait(0), both[1])
check("an empty group is complete", #loop.wait.all({}), 0)
raises("any needs a request", "list of requests", loop.wait.any, {})
raises("a fake handle never waits", "unknown request", loop.wait.any, { { name = "ready" } })
raises("a result is immutable", "readonly", function() first.kind = "failed" end)
raises("invalid model", "invalid agent model", loop.agent, "bad", { model = "" })
raises("invalid effort", "invalid agent effort", loop.agent, "bad", { effort = "max" })
loop.agent_limit = 1
local hold = worker:send("run: sleep 30")
local queued = loop.agent("queued"):send("count")
local after = loop.agent("after"):send("say: after")
check("queued cancellation", queued:cancel(), true)
check("queued requests cancel immediately", queued:wait(0).kind, "cancelled")
check("queued request spent nothing", queued:wait(0).usage.complete, true)
hold:cancel()
check("collection fills a slot past a cancelled entry", after:wait(5).text, "after")
check("a queued cancellation never reached the conversation", loop.agent("queued"):send("count"):wait().text, "1 steps")
local broken = loop.agent("broken"):send("fail"):wait()
check("a failure is terminal", broken.kind, "failed")
has("a failure carries the reason", broken.error, "model request failed")
local previous = loop.before_finish
local calls = 0
local function reject()
	calls += 1
	return "retry"
end
local check_finish = loop.checks(previous, function() return nil end, reject, reject)
check("composition returns the first rejection", check_finish({}, ""), "retry")
check("no later check runs", calls, 1)

local holding = worker:send("run: sleep 30")
local waiting = loop.agent("mixed"):send("count")
loop.agent_wait = 0
local mixed = agents({ name = "mixed", stop = true })
has("agents can cancel queued handles", mixed, "stopped as you asked, before it began")
check("collecting the text leaves the handle intact", waiting:wait().kind, "cancelled")
lacks("the queued cancellation is reported once", agents(), "before it began")
holding:cancel()
loop.agent_wait = patience
has("the text interface still collects the active handle", agents(), "stopped as you asked")
check("the handle retains its cancellation result", holding:wait().kind, "cancelled")
check("interrupted worker has no final usage", holding:wait().usage.complete, false)
check("lookup preserves worker identity", loop.agent("block"), worker)

local stolen = worker:send("say: lost")
check("raw wait can collect any child", host.wait(5) ~= nil, true)
check("a missing child fails instead of leaving its worker busy", stolen:wait(0).kind, "failed")
check("the worker can run again", worker:send("say: back"):wait().text, "back")

local function broken_start()
	error("cannot fork", 0)
end
local schedule = assert(host.load(host.extensions._agents, "=scheduler"))()(loop, broken_start, error, function() end)
local request = schedule.send("failed", "count")
check("a startup failure settles the request", request:wait(0).kind, "failed")
has("startup error is visible", request:wait().error, "cannot fork")
check("a startup failure frees its slot", schedule.current("failed"), nil)

local gate = dir .. "release"
host.sh({ "mkfifo", gate })
loop.agent_wait = 0
has("the text call returns before its worker", agents({ name = "reuse", task = "run: cat " .. gate }), "still at work")
loop.agent_wait = patience
local next_job = loop.agent("next"):send("say: next")
host.sh("echo original > " .. gate, { timeout = 5 })
check("another wait collects the original worker", next_job:wait().text, "next")
local reused = agents({ name = "reuse", task = "say: replacement" })
has("the older report survives reuse of the worker", reused, "ran: original")
has("the same call delivers the newer report", reused, "replacement")
lacks("the old report is delivered once", agents(), "original")

local starts = {}
local function start(name)
	table.insert(starts, name)
	return #starts
end
local function finish(name)
	return { kind = "completed", text = name, report = name,
		usage = { requests = 1, input = 10, cached = 0, output = 1, complete = true } }
end
local function ready_child(seconds, children)
	for id in children do
		return id, true, "done"
	end
	error("waited with no children")
end
local env = setmetatable({ host = { wait = ready_child } }, { __index = getfenv() })
local factory = assert(host.load(host.extensions._agents, "=scheduler", env))()
local fifo = factory({agent_limit = 1, agent_wait = 5}, start, finish, function() end)
local x = fifo.send("x", "task")
local y = fifo.send("y", "task")
local z = fifo.send("z", "task")
check("poll collects the ready request", x:wait(0).name, "x")
check("poll never starts a queued job", #starts, 1)
check("polling the queue returns nil", y:wait(0), nil)
check("poll all leaves queued work alone", fifo.wait.all({x, y, z}, 0), nil)
check("wait.any prefers a stored result", fifo.wait.any({y, x}).name, "x")
check("a ready result avoids unrelated startup", #starts, 1)
check("a positive wait advances the queue", y:wait().name, "y")
check("collection checks its result before dispatching again", #starts, 2)
check("the whole batch can still be joined", #fifo.wait.all({z, y, x}), 3)
check("dispatch order follows submission order", table.concat(starts), "xyz")
check("duplicate handles keep both positions", #fifo.wait.all({z, z}, 0), 2)

checks.done("agents")
