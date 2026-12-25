local dir = host.env("TMPDIR") .. "/"

local here = (debug.info(1, "s"):gsub("[^/]*$", ""))
local checks = assert(host.load(assert(host.read(here .. "check.luau")), "=" .. here .. "check.luau"))()
local check, has, raises = checks.check, checks.has, checks.raises

local function wait_all(seconds: number): { [number]: { ok: boolean, text: string } }
	local done = {}
	while true do
		local id, ok, text = host.wait(seconds)
		if not id then
			return done
		end
		done[id] = { ok = ok, text = text }
	end
end

check("with no child, wait returns nil and none running", select("#", host.wait(0)), 2)
check("nil", (host.wait(0)), nil)
check("none running", select(2, host.wait()), 0)

shared = "the parent's"
local returns = host.spawn(function(a, b)
	shared = "the child's"
	return a .. " and " .. b
end, "one", "two")
local nothing = host.spawn(function() end)
local raises_text = host.spawn(function()
	error("boom", 0)
end)
local raises_table = host.spawn(function()
	error({})
end)
local returns_number = host.spawn(function()
	return 5
end)
local big = host.spawn(function()
	return string.rep("x", 3000000)
end)
check("ids count up from 1", returns, 1)
local done = wait_all(10)
check("a returned string", done[returns].text, "one and two")
check("counts as returned", done[returns].ok, true)
check("nothing returned is the empty string", done[nothing].text, "")
check("and is no error", done[nothing].ok, true)
check("an error is its message", done[raises_text].text, "boom")
check("and not a return", done[raises_text].ok, false)
check("an error that is no string says so", done[raises_table].text, "(error is not a string)")
has("a value that is no string is refused", done[returns_number].text, "returned a number")
check("as an error", done[returns_number].ok, false)
check("a long result comes back whole", #done[big].text, 3000000)
check("the parent's globals are its own", shared, "the parent's")

local oversized = host.spawn(function()
	return string.rep("x", 256 * 1024 * 1024 + 1)
end)
local over_id, over_ok, over_text = host.wait(30)
check("an oversized result identifies the child", over_id, oversized)
check("an oversized result is an error", over_ok, false)
has("the error names the limit", over_text, "256 MiB")

local began = os.clock()
for _ = 1, 4 do
	host.spawn(function()
		host.sleep(1)
	end)
end
check("wait gives up after its seconds", (host.wait(0.1)), nil)
check("and says how many still run", select(2, host.wait(0)), 4)
wait_all(10)
check("four children that sleep a second take about one", os.clock() - began < 3, true)

local ok, inner = host.timed(0.3, function()
	local id = host.spawn(function()
		host.sleep(1)
		local finished, why = host.timed(0.2, function()
			while true do
			end
		end)
		return ("outlived the parent's limit; its own: %s %s"):format(tostring(finished), tostring(why))
	end)
	return id
end)
check("spawned inside a limit", ok, true)
done = wait_all(10)
check("the parent's limit does not end the child, and the child's own limits work", done[inner].text,
	"outlived the parent's limit; its own: false timeout")
local lone = host.spawn(function()
	local spawned, why = pcall(host.spawn, function() end)
	return ("%s|%s|%s"):format(tostring((host.input())), tostring(spawned), tostring(why))
end)
done = wait_all(10)
check("a child reads no stdin and cannot spawn", done[lone].text, "nil|false|host.spawn: a spawned child cannot spawn")

local slow = host.spawn(function()
	host.sleep(4)
end)
began = os.clock()
local in_time, waited, running = host.timed(3, function()
	return host.wait()
end)
check("a wait inside a limit ends before it", in_time, true)
check("with nothing", waited, nil)
check("and the child still running", running, 1)
check("two seconds before the limit", os.clock() - began < 2, true)

local killed = host.spawn(function()
	host.sh("kill -9 $PPID")
	host.sleep(10)
end)
local leaves = host.spawn(function()
	host.sh(("(sleep 300 & echo $! > %sleft.pid) > /dev/null 2>&1"):format(dir))
	return "left one running"
end)
done = wait_all(10)
check("the slow one ended too", done[slow].ok, true)
check("a killed child is not a return", done[killed].ok, false)
has("and says what happened", done[killed].text, "ended without a result")
check("the other returned", done[leaves].text, "left one running")
local pid = (host.read(dir .. "left.pid") or ""):match("%d+")
check("it had started a process", pid ~= nil, true)
check("which is gone", host.sh(("kill -0 %s 2>&1"):format(pid or "0")).code ~= 0, true)

local quick = host.spawn(function()
	host.sh(("echo $PPID > %squick.pid"):format(dir))
	return "done"
end)
local lasting = host.spawn(function()
	host.sleep(30)
end)
local function ended(): boolean
	local quick_pid = (host.read(dir .. "quick.pid") or ""):match("%d+")
	local stat: string? = quick_pid and host.read(("/proc/%s/stat"):format(quick_pid))
	return stat ~= nil and stat:match("^%d+ %(.*%) (%a)") == "Z"
end
began = os.clock()
while not ended() and os.clock() - began < 10 do
	host.sleep(0.01)
end
check("a child that has ended is not there to stop", host.stop(quick), false)
check("one at work is", host.stop(lasting), true)
done = wait_all(10)
check("the one that had ended still returns", done[quick].text, "done")
check("the stopped one does not", done[lasting].ok, false)
check("and says why", done[lasting].text, "terminated")
check("a child that was waited for is gone", host.stop(lasting), false)

raises("spawn takes a function", "function expected", host.spawn, "not a function")

math.randomseed(42)
local rand_ids = {}
for i = 1, 6 do
	rand_ids[i] = host.spawn(function()
		local draws = {}
		for j = 1, 4 do
			draws[j] = ("%.17g"):format(math.random())
		end
		return table.concat(draws, ",")
	end)
end
local parent_draws = {}
for j = 1, 4 do
	parent_draws[j] = ("%.17g"):format(math.random())
end
local parent_seq = table.concat(parent_draws, ",")
done = wait_all(10)
local seen_seqs: { [string]: boolean } = {}
for _, id in rand_ids do
	check("random child succeeded", done[id].ok, true)
	check("child random sequence differs from parent", done[id].text ~= parent_seq, true)
	check("child random sequence is distinct", seen_seqs[done[id].text] == nil, true)
	seen_seqs[done[id].text] = true
end

local saved_math = _G.math
local real_random = math.random
math.randomseed(99)
_G.math = nil
local without_math = host.spawn(function(a, b)
	return ("%s:%s:%.17g"):format(a, b, real_random())
end, "left", "right")
local without_math_two = host.spawn(function()
	return ("%.17g"):format(real_random())
end)
local parent_without_math = ("%.17g"):format(real_random())
_G.math = saved_math
done = wait_all(10)
check("spawn succeeds when math global is cleared", done[without_math].ok, true)
local prefix, child_draw = done[without_math].text:match("^(left:right):(.+)$")
check("and keeps arguments intact", prefix, "left:right")
check("and still reseeds child PRNG without _G.math",
	child_draw ~= parent_without_math and child_draw ~= done[without_math_two].text, true)

local project = host.cwd
local apart = dir .. "apart"
host.sh({ "mkdir", "-p", apart })
host.write("kept.txt", "the project's\n")
local moved = host.spawn({ cwd = apart }, function()
	local inside = host.write("here.txt", "mine\n")
	local outside, why = host.write(project .. "/kept.txt", "the child's\n")
	local pwd = host.sh("pwd").out:gsub("\n$", "")
	return table.concat({ host.cwd, pwd, tostring(inside), tostring(outside), tostring(why),
		tostring(host.read(project .. "/kept.txt")) }, "|")
end)
done = wait_all(10)
local real = host.sh({ "realpath", apart }).out:gsub("\n$", "")
local cwd, pwd, inside, outside, why, kept = table.unpack(done[moved].text:split("|"))
check("a child given a cwd has it as host.cwd", cwd, real)
check("and as its directory", pwd, real)
check("where it writes", inside, "true")
check("and finds it there", host.read(apart .. "/here.txt"), "mine\n")
check("but it cannot write the project", outside, "nil")
has("refused by the wall", why, "Permission denied")
check("nor read it", kept, "nil")
check("and which stays as it was", host.read("kept.txt"), "the project's\n")
local resolver = host.stat("/etc/resolv.conf")
if resolver and resolver.target == "/mnt/wsl/resolv.conf" then
	local dns = host.spawn({ cwd = apart }, function()
		return tostring(host.read("/etc/resolv.conf") ~= nil)
	end)
	check("a child can read the WSL resolver", wait_all(10)[dns].text, "true")
end
local parent_tmp = host.env("TMPDIR") :: string
local before_invalid = #host.list(parent_tmp)
raises("a missing child function", "function expected", host.spawn, { cwd = apart }, 42)
check("invalid spawn leaves no scratch directory", #host.list(parent_tmp), before_invalid)
local own_tmp = host.spawn({ cwd = apart }, function()
	local mine = host.env("TMPDIR") :: string
	return table.concat({ tostring(mine ~= parent_tmp), tostring(mine:sub(1, #parent_tmp) == parent_tmp),
		tostring(host.write(mine .. "/scratch", "x")), tostring((host.write(parent_tmp .. "/scratch", "x"))) }, "|")
end)
done = wait_all(10)
check("a child given a cwd has a TMPDIR of its own, inside its parent's, which it writes, and not the rest",
	done[own_tmp].text, "true|true|true|nil")
raises("a cwd containing a NUL", "contains a NUL byte", host.spawn, { cwd = ".\0extra" }, function() end)
raises("a cwd inside the project", "cwd must be outside the project", host.spawn, { cwd = "." }, function() end)
raises("a cwd that contains the project", "cwd must be outside the project", host.spawn, { cwd = ".." },
	function() end)
raises("a cwd that is not a directory", "is not a directory", host.spawn, { cwd = apart .. "/here.txt" },
	function() end)
raises("options other than cwd", "the options are { cwd = DIR }", host.spawn, {}, function() end)

local unselected = host.spawn(function() return "left" end)
local selected = host.spawn(function() return "right" end)
check("an empty filter has no children", select(2, host.wait(0, {})), 0)
check("a filter selects only the requested child", host.wait(5, { [selected] = true }), selected)
check("an unselected child remains available", host.wait(5), unselected)

checks.done("spawn")
