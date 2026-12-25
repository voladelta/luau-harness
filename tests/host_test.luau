local dir = host.env("TMPDIR") .. "/host-test/"

local here = (debug.info(1, "s"):gsub("[^/]*$", ""))
local checks = assert(host.load(assert(host.read(here .. "check.luau")), "=" .. here .. "check.luau"))()
local check, raises = checks.check, checks.raises

host.sh({ "rm", "-rf", dir })
for _, file in { "top.luau", "src/a.cpp", "src/a/b.cpp", "src/a/b/c.luau", ".git/x/y", ".hidden" } do
	host.write(dir .. file, "x")
end
host.sh({ "ln", "-s", "src", dir .. "link" })

local function walk(options)
	local out, err = host.walk(dir, options)
	return out and table.concat(out, " ") or err
end

check("walk lists every entry under a directory, sorted, but .git", walk(),
	".hidden link src/ src/a.cpp src/a/ src/a/b.cpp src/a/b/ src/a/b/c.luau top.luau")
check("a glob with ** matches at the top too", walk({ glob = "**/*.luau" }), "src/a/b/c.luau top.luau")
check("a * stays inside its directory", walk({ glob = "src/*.cpp" }), "src/a.cpp")
check("a glob with no slash matches names at any depth", walk({ glob = "*.cpp" }), "src/a.cpp src/a/b.cpp")
check("a path glob matches across siblings and depths", walk({ glob = "src/**/[ab].?pp" }), "src/a.cpp src/a/b.cpp")
check("a trailing ** requires a descendant", walk({ glob = "src/a/**" }), "src/a/b.cpp src/a/b/ src/a/b/c.luau")
check("consecutive ** can both match zero directories", walk({ glob = "**/**/*.luau" }), "src/a/b/c.luau top.luau")
check("depth 1 is the directory's own entries", walk({ depth = 1 }), ".hidden link src/ top.luau")
check("depth 2", walk({ depth = 2, glob = "src/**" }), "src/a.cpp src/a/")
local deep = dir .. "deep/"
host.write(deep .. string.rep("d/", 26) .. "file.txt", "x")
check("a path glob starts at the supplied root", table.concat(host.walk(dir .. "src/./", { glob = "a/*/*.luau" }), " "), "a/b/c.luau")
check("a path glob excludes the root name", #host.walk(dir .. "src", { glob = "src/**" }), 0)
local glob_start = os.clock()
check("a glob of many ** matches nothing", #host.walk(deep, { glob = string.rep("**/", 10) .. "nope.txt" }), 0)
check("and takes time in step with the path, not every way to split it", os.clock() - glob_start < 5, true)
check("a missing directory", select(2, host.walk(dir .. "nope")), dir .. "nope: No such file or directory")
raises("a glob cannot be truncated at a NUL", "contains a NUL byte", host.walk, dir, { glob = "*\0.lua" })
raises("infinite depth", "depth is a whole number", host.walk, dir, { depth = math.huge })
raises("depth 0", "host.walk: depth is a whole number, 1 or more", host.walk, dir, { depth = 0 })

local file = host.stat(dir .. "top.luau")
check("stat of a file", file.type, "file")
check("its size", file.size, 1)
check("its mode, in octal", file.mode, host.sh({ "stat", "-c", "%a", dir .. "top.luau" }).out:gsub("\n", ""))
check("its mtime, in seconds", math.abs(file.mtime - os.time()) < 60, true)
check("stat of a directory", host.stat(dir .. "src").type, "dir")
local link = host.stat(dir .. "link")
check("stat does not follow a link", link.type, "link")
check("and says where it points", link.target, "src")
check("stat of nothing", select(2, host.stat(dir .. "nope")), dir .. "nope: No such file or directory")

host.write("beneath.txt", "abc")
host.sh({ "ln", "-s", "beneath.txt", "beneath-link" })
check("bounded read under cwd", host.read("beneath.txt", { beneath = true }), "abc")
check("bounded read rejects links", host.read("beneath-link", { beneath = true }), nil)
check("plain read follows links", host.read("beneath-link"), "abc")
check("bounded read rejects absolute paths", host.read(host.cwd .. "/beneath.txt", { beneath = true }), nil)
check("bounded read rejects traversal", host.read("../beneath.txt", { beneath = true }), nil)
check("bounded read rejects oversize",
	select(2, host.read("beneath.txt", { beneath = true, max_bytes = 2 })), "beneath.txt: larger than 2 bytes")
raises("max_bytes must be a whole byte limit", "max_bytes must be", host.read, "beneath.txt",
	{ beneath = true, max_bytes = 1.5 })
raises("read options must be a table", "table expected", host.read, "beneath.txt", true)
raises("max_bytes requires beneath", "max_bytes requires beneath", host.read, "beneath.txt",
	{ beneath = false, max_bytes = 1 })
host.sh({ "rm", "-f", "beneath.txt", "beneath-link" })

check("sh in another directory", host.sh("pwd", { cwd = dir .. "src" }).out, dir .. "src\n")
check("sh with a variable", host.sh("printf %s \"$HX_TEST\"", { env = { HX_TEST = "a b" } }).out, "a b")
check("a number is its text", host.sh("printf %s $HX_TEST", { env = { HX_TEST = 3 } }).out, "3")
check("false takes a variable away", host.sh("printf %s \"${HOME-gone}\"", { env = { HOME = false } }).out, "gone")
check("the rest stays", host.sh("printf %s \"$PATH\"", { env = { HX_TEST = "x" } }).out, host.env("PATH"))
raises("a cwd that is missing", "host.sh: cwd " .. dir .. "nope: No such file or directory", host.sh, "pwd", { cwd = dir .. "nope" })
raises("a cwd that is a file", "is not a directory", host.sh, "pwd", { cwd = dir .. "top.luau" })
raises("a name with =", "env has a name that is not a variable's", host.sh, "true", { env = { ["A=B"] = "x" } })
raises("a value that is a table", "env.A is text, or false to remove it", host.sh, "true", { env = { A = {} } })

local long = host.sh("head -c 3000000 /dev/zero | tr '\\0' 'a'")
check("an output of megabytes is kept whole, for code to work on", #long.out, 3000000)
check("so nothing is omitted", long.omitted, nil)
local big = host.sh("head -c 25165825 /dev/zero | tr '\\0' 'a'")
local marker = "\n[... 8388609 bytes of output omitted ...]\n"
check("output one byte past head and tail counts what it leaves out", big.omitted, 8388609)
check("and marks it", big.out:find(marker, 1, true) ~= nil, true)
check("and omitted counts the bytes that are gone", #big.out - #marker + big.omitted, 25165825)

local both = host.sh("echo one; echo two >&2; echo three")
check("stdout and stderr come together", both.out, "one\ntwo\nthree\n")
check("with no err", both.err, nil)
local apart = host.sh("echo one; echo two >&2; echo three; exit 3", { split = true })
check("split keeps stdout to itself", apart.out, "one\nthree\n")
check("and stderr in err", apart.err, "two\n")
check("with the exit code", apart.code, 3)
check("a quiet stderr is empty text", host.sh({ "printf", "%s", "x" }, { split = true }).err, "")
local loud = host.sh("head -c 25165825 /dev/zero | tr '\\0' 'a' >&2; echo done", { split = true })
check("a large stderr does not block stdout", loud.out, "done\n")
check("and is cut as stdout is", loud.err_omitted, 8388609)
check("stdin still reaches a split command", host.sh("cat; cat >&2 <<< e", { split = true, input = "in" }).out, "in")

local function clipped(...)
	return select("#", ...), json.encode({ ... })
end
local count, parts = clipped(host.clip("abc", 3))
check("clip keeps text that fits", count, 1)
check("unchanged", parts, '["abc"]')
count, parts = clipped(host.clip(string.rep("xxxxxxx\n", 4), 20))
check("clip cuts at a line boundary when it can", count, 2)
check("keeping both ends", parts, '["xxxxxxx\\n","xxxxxxx\\n"]')
count, parts = clipped(host.clip("a\nbbbbbbbbbbbbbbbbbbbbbbbbbbbb\nc", 12))
check("clip falls back to bytes when a line is too wide", parts, '["a\\nbbbb","bbbb\\nc"]')
count, parts = clipped(host.clip(string.rep("\u{e9}", 10), 7))
check("clip stays on a character boundary", parts, '["é","é"]')

for _, char in { "é", "雪", "😀" } do
	count, parts = clipped(host.clip(string.rep(char, 3), 2 * #char))
	check("clip keeps a complete " .. char, parts, json.encode({ char, char }))
	count, parts = clipped(host.clip(string.rep(char, 3), 2 * (#char - 1)))
	check("clip removes an incomplete " .. char, parts, '["",""]')
end
local unicode = host.sh("head -c 8388604 /dev/zero; printf '😀'; head -c 8388609 /dev/zero")
check("shell clipping counts only the missing middle byte", unicode.omitted, 1)
check("shell clipping keeps the last complete character", unicode.out:sub(8388605, 8388608), "😀")

raises("host.cpus rejects non-number entries", "is not a CPU this process may run on", host.cpus, { "foo" })
raises("host.cpus rejects boolean entries", "is not a CPU this process may run on", host.cpus, { false })
raises("host.cpus rejects numeric strings", "is not a CPU this process may run on", host.cpus, { "0" })

local net_ok = host.sh({ "python3", "-c", "import json, math; print(json.dumps(int(math.sqrt(9))))" }, { network = false })
check("network=false allows normal commands", net_ok.code, 0)
check("network=false keeps stdout", net_ok.out, "3\n")
local net_v4 = host.sh({ "python3", "-c", "import socket; socket.socket(socket.AF_INET, socket.SOCK_STREAM)" }, { network = false })
check("network=false blocks AF_INET sockets", net_v4.code ~= 0, true)
check("network=false reports permission error for AF_INET", net_v4.out:find("PermissionError", 1, true) ~= nil, true)
local net_v6 = host.sh({ "python3", "-c", "import socket; socket.socket(socket.AF_INET6, socket.SOCK_STREAM)" }, { network = false })
check("network=false blocks AF_INET6 sockets", net_v6.code ~= 0, true)
check("network=false reports permission error for AF_INET6", net_v6.out:find("PermissionError", 1, true) ~= nil, true)
raises("host.sh rejects non-boolean network option", "network must be a boolean", host.sh, "echo ok", { network = "no" })

checks.done("host")
