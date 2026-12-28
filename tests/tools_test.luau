local loop = assert(host.load(host.default_loop, "=loop"))()
local dir = host.env("TMPDIR") .. "/"

local here = (debug.info(1, "s"):gsub("[^/]*$", ""))
local checks = assert(host.load(assert(host.read(here .. "check.luau")), "=" .. here .. "check.luau"))()
local check, has, lacks, raises = checks.check, checks.has, checks.lacks, checks.raises

local tools = {}
for _, fn in loop.functions do
	tools[fn.name] = fn.run
end

local function lua(code)
	return loop.tools[1].run({ code = code })
end

check("with no globals set, the prompt after a compaction is the plain one", loop.resume_text(), loop.resume_prompt)

assert(not host.stat(".hx"), "tools_test writes .hx and removes it: run it from a scratch directory, not from a project")

check("write", tools.write(dir .. "a/b/file.txt", "one\ntwo\nthree\n"), ("wrote 14 bytes to %sa/b/file.txt"):format(dir))
check("read", tools.read(dir .. "a/b/file.txt"), "1: one\n2: two\n3: three")
check("read a range", tools.read(dir .. "a/b/file.txt", 2, 1), "2: two\n[lines 2-2 of 3; offset=3 goes on]")
raises("read past the end", "past the end", tools.read, dir .. "a/b/file.txt", 9)
raises("read a missing file", "No such file", tools.read, dir .. "nope")
raises("read a directory", "is a directory", tools.read, dir .. "a")
raises("read without a path", "read: argument 1 (path) must be a string, not nil; usage: read(path, offset?, limit?)", tools.read)
raises("named arguments, as a JSON tool takes them", "must be a string, not table", tools.read, { file_path = dir .. "a/b/file.txt" })
tools.write(dir .. "empty", "")
check("read an empty file", tools.read(dir .. "empty"), "[empty file]")
host.sh(("seq 1 1000 > %sseq.txt"):format(dir))
local function numbers(from, to)
	local lines = {}
	for i = from, to do
		table.insert(lines, ("%d: %d"):format(i, i))
	end
	return table.concat(lines, "\n")
end
loop.output_limit = 300
check("read stops at the byte limit", tools.read(dir .. "seq.txt"), numbers(1, 17) .. "\n[lines 1-17 of 1000; offset=18 goes on]")
check("read goes on from the next offset", tools.read(dir .. "seq.txt", 37, 3), numbers(37, 39) .. "\n[lines 37-39 of 1000; offset=40 goes on]")
check("read the last lines", tools.read(dir .. "seq.txt", 999), numbers(999, 1000) .. "\n[lines 999-1000 of 1000]")
tools.write(dir .. "wide.txt", "short\n" .. string.rep("x", 250) .. "\nafter\n")
check("read stops before a line over the limit", tools.read(dir .. "wide.txt"), "1: short\n[lines 1-1 of 3; offset=2 goes on]")
check("a line over the limit comes back cut, with a note", tools.read(dir .. "wide.txt", 2), "2: " .. string.rep("x", 100) .. "\n[line 2 is 250 bytes; only the first 100 are shown]\n[lines 2-2 of 3; offset=3 goes on]")
check("and the next offset moves past it", tools.read(dir .. "wide.txt", 3), "3: after\n[lines 3-3 of 3]")
tools.write(dir .. "one.txt", string.rep("y", 250))
check("a file of one long line", tools.read(dir .. "one.txt"), "1: " .. string.rep("y", 100) .. "\n[line 1 is 250 bytes; only the first 100 are shown]")
loop.output_limit = 30000
check("a file within the limits comes back whole", tools.read(dir .. "seq.txt", nil, 5000), numbers(1, 1000))

local w = dir .. "w/"
local function sh(command)
	return host.sh(command:format(w, w)).out
end
host.write(w .. "run.sh", "#!/bin/sh\necho old\n")
sh("chmod 754 %srun.sh")
local before_ino = sh("stat -c %%i %srun.sh")
check("write over an executable", host.write(w .. "run.sh", "#!/bin/sh\necho new\n"), true)
check("it replaces the file rather than writing in place", sh("stat -c %%i %srun.sh") ~= before_ino, true)
check("it keeps its mode", sh("stat -c %%a %srun.sh"), "754\n")
check("and runs the new content", sh("%srun.sh"), "new\n")
host.write(w .. "new.txt", "x")
check("a new file has the default mode", sh("stat -c %%a %snew.txt"), host.sh("printf '%o\\n' $(( 0666 & ~$(umask) ))").out)
host.write(w .. "real.txt", "old")
sh("ln -s real.txt %slink.txt")
check("write through a link", host.write(w .. "link.txt", "new"), true)
check("the link stays a link", sh("readlink %slink.txt"), "real.txt\n")
check("and the file it names has the content", host.read(w .. "real.txt"), "new")
host.write(w .. "one.txt", "old")
sh("ln %sone.txt %stwo.txt")
check("write to a file with two names", host.write(w .. "one.txt", "new"), true)
check("it is still one file", sh("stat -c %%h %sone.txt"), "2\n")
check("and the other name sees the content", host.read(w .. "two.txt"), "new")
check("write to /dev/null", host.write("/dev/null", "x"), true)
check("which stays a device", host.sh("stat -c %F /dev/null").out, "character special file\n")
sh("ln -s gone.txt %sdangling.txt")
check("write through a dangling link", host.write(w .. "dangling.txt", "made"), true)
check("makes the file it names", host.read(w .. "gone.txt"), "made")
check("no temporary file is left", table.concat(host.list(w), " "), "dangling.txt gone.txt link.txt new.txt one.txt real.txt run.sh two.txt")

tools.write(dir .. "stale.txt", "mine\n")
check("a file written here can be written again", tools.write(dir .. "stale.txt", "mine, twice\n"), ("wrote 12 bytes to %sstale.txt"):format(dir))
host.sleep(0.01)
host.write(dir .. "stale.txt", "somebody else's\n")
raises("a file changed since it was written is not overwritten", "stale.txt has changed since you last read or wrote it", tools.write, dir .. "stale.txt", "mine again\n")
check("and keeps the change", host.read(dir .. "stale.txt"), "somebody else's\n")
tools.read(dir .. "stale.txt")
check("once read, it can be", tools.write(dir .. "stale.txt", "mine again\n"), ("wrote 11 bytes to %sstale.txt"):format(dir))
host.sleep(0.01)
host.write(dir .. "stale.txt", "changed once more\n")
check("edit reads the file as it is, and needs no second read", tools.edit(dir .. "stale.txt", "once more", "again"), ("replaced 1 occurrence in %sstale.txt"):format(dir))
check("after which write knows it", tools.write(dir .. "stale.txt", "x"), ("wrote 1 bytes to %sstale.txt"):format(dir))
tools.read(dir .. "stale.txt")
host.sleep(0.01)
host.write(dir .. "stale.txt", "changed behind another name\n")
raises("the same file by another spelling of its path is the same file", "has changed since you last read or wrote it", tools.write, dir .. ".//stale.txt", "x")
host.sh({ "ln", "-s", "stale.txt", dir .. "link.txt" })
tools.read(dir .. "link.txt")
host.sleep(0.01)
host.write(dir .. "stale.txt", "changed behind the link\n")
raises("and so is a link to it", "has changed since you last read or wrote it", tools.write, dir .. "link.txt", "x")
check("which is left as it was", host.read(dir .. "stale.txt"), "changed behind the link\n")
check("read before a same-size replacement", tools.read(dir .. "stale.txt"), "1: changed behind the link")
host.write(dir .. "replacement.txt", "updated behind the link\n")
check("install a different file with the same size and modification time",
	host.sh("touch -r stale.txt replacement.txt && mv replacement.txt stale.txt", { cwd = dir }).code, 0)
raises("write notices a different inode even with the same size and mtime", "has changed since you last read or wrote it",
	tools.write, dir .. "stale.txt", "x")
check("the replacement is not lost", host.read(dir .. "stale.txt"), "updated behind the link\n")
host.sh({ "mkdir", "-p", dir .. "far/inner" })
host.sh({ "ln", "-s", "far/inner", dir .. "into" })
host.write(dir .. "far/twin.txt", "the far one\n")
host.write(dir .. "twin.txt", "the near one\n")
tools.read(dir .. "twin.txt")
host.sleep(0.01)
tools.read(dir .. "into/../twin.txt")
check("a path that goes up out of a linked directory is the file there, not its namesake here",
	tools.write(dir .. "twin.txt", "near, rewritten\n"):match("^wrote") ~= nil, true)
host.sleep(0.01)
host.write(dir .. "far/twin.txt", "the far one, changed\n")
raises("and a change to the file there is seen", "has changed since you last read or wrote it", tools.write, dir .. "into/../twin.txt", "x")
host.write(dir .. "unread.txt", "never read here")
check("a file never read is overwritten when nobody shares the directory", tools.write(dir .. "unread.txt", "x"), ("wrote 1 bytes to %sunread.txt"):format(dir))

host.write(dir .. "host_read.txt", "v1\n")
check("host.read inside lua records seen revision", loop.tools[1].run({ code = ("return host.read(%q)"):format(dir .. "host_read.txt") }), "v1\n")
host.sleep(0.01)
host.write(dir .. "host_read.txt", "v2\n")
raises("write catches external change after host.read", "has changed since you last read or wrote it", tools.write, dir .. "host_read.txt", "mine\n")

local png = "\137PNG\r\n\26\n" .. string.rep("\0", 20)
host.write(dir .. "shot.png", png)
host.write(dir .. "anim.webp", "RIFF\4\0\0\0WEBPVP8 ")
local shown, image_failed, images = loop.tools[1].run({ code = ("print(see(%q)) return see(%q)"):format(dir .. "shot.png", dir .. "anim.webp") })
check("see says what it shows", shown, ("[image 1 of this result: %sshot.png, image/png, 28 bytes]\n[image 2 of this result: %sanim.webp, image/webp, 16 bytes]"):format(dir, dir))
check("which is no failure", image_failed, false)
check("the images come with the result", #images, 2)
check("as blocks the model can look at", json.encode(images[1]),
	json.encode({ type = "image", data = loop.ext("bytes").base64(png), mime_type = "image/png" }))
check("each of its kind", images[2].mime_type, "image/webp")
host.write(dir .. "paper.PDF", "%PDF-1.7\n")
host.write(dir .. "deck.pptx", "PK\3\4rest")
host.write(dir .. "notes.docx", "plain words")
shown, image_failed, images = loop.tools[1].run({ code = ("see(%q) return see(%q)"):format(dir .. "paper.PDF", dir .. "deck.pptx") })
check("see says which documents it shows", shown, ("[document 2 of this result: %sdeck.pptx, "
	.. "application/vnd.openxmlformats-officedocument.presentationml.presentation, 8 bytes]"):format(dir))
check("a document goes whole, for the model to read", json.encode(images[1]),
	json.encode({ type = "document", data = loop.ext("bytes").base64("%PDF-1.7\n"), mime_type = "application/pdf" }))
has("a file that only has a document's name", lua(("return see(%q)"):format(dir .. "notes.docx")), "nor a PDF, Word, PowerPoint")
loop.document_bytes = 10
has("a document too large to send", lua(("return see(%q)"):format(dir .. "paper.PDF")), "a document may be 10 at most: split it first")
loop.document_bytes = 20 * 1024 * 1024
check("a call that looks at nothing has none", select(3, loop.tools[1].run({ code = "return 1" })), nil)
host.write(dir .. "not.png", "text")
has("a file that is no image", lua(("return see(%q)"):format(dir .. "not.png")), "not.png is not a PNG, JPEG or WebP image")
host.write(dir .. "anim.gif", "GIF89a\1\0\1\0\0\0\0;")
has("a GIF is rejected", lua(("return see(%q)"):format(dir .. "anim.gif")), "anim.gif is not a PNG, JPEG or WebP image")
raises("see outside a call's result", "this is not one", tools.see, dir .. "shot.png")
loop.image_bytes = 10
has("an image too large to send", lua(("return see(%q)"):format(dir .. "shot.png")), "is 28 bytes, 40 as base64, and an image may be 10 at most")
loop.image_bytes = 40
check("the limit is on what is sent", lua(("return see(%q)"):format(dir .. "shot.png")):find("image 1 of this result", 1, true) ~= nil, true)
loop.image_bytes = 5 * 1024 * 1024
loop.call_image_bytes = 60
has("more image bytes than one call sends", lua(("see(%q) see(%q)"):format(dir .. "shot.png", dir .. "shot.png")), "may be 60 bytes as base64 at most")
loop.call_image_bytes = 20 * 1024 * 1024
loop.images_per_call = 1
has("more images than one call shows", lua(("see(%q) see(%q)"):format(dir .. "shot.png", dir .. "shot.png")), "one call shows 1 files at most")
loop.images_per_call = 8
loop.vision = false
has("a model that takes no images", lua(("return see(%q)"):format(dir .. "shot.png")), "this session's model takes no files")
loop.vision = true

tools.write(dir .. "e.txt", "alpha beta\nalpha gamma\n")
check("edit", tools.edit(dir .. "e.txt", "beta", "BETA"), ("replaced 1 occurrence in %se.txt"):format(dir))
check("edit result", host.read(dir .. "e.txt"), "alpha BETA\nalpha gamma\n")
raises("edit an ambiguous match", "occurs 2 times", tools.edit, dir .. "e.txt", "alpha", "x")
check("an ambiguous edit changes nothing", host.read(dir .. "e.txt"), "alpha BETA\nalpha gamma\n")
check("edit all", tools.edit(dir .. "e.txt", "alpha", "%1", true), ("replaced 2 occurrences in %se.txt"):format(dir))
check("edit is literal, not a pattern", host.read(dir .. "e.txt"), "%1 BETA\n%1 gamma\n")
raises("edit a missing text", "not found", tools.edit, dir .. "e.txt", "zzz", "x")
check("edit takes several changes, each on what the one before left",
	tools.edit(dir .. "e.txt", { { old = "BETA", new = "delta" }, { old = "%1", new = "a", all = true }, { old = "a delta", new = "A" } }),
	("replaced 4 occurrences in %se.txt"):format(dir))
check("and writes them together", host.read(dir .. "e.txt"), "A\na gamma\n")
raises("a change that does not apply is named", "change 2: old text not found", tools.edit, dir .. "e.txt",
	{ { old = "gamma", new = "G" }, { old = "zzz", new = "x" } })
check("and then none is written", host.read(dir .. "e.txt"), "A\na gamma\n")
raises("a change needs its texts", "change 1 must be", tools.edit, dir .. "e.txt", { { old = "A" } })
raises("a list takes no new beside it", "inside each change", tools.edit, dir .. "e.txt", { { old = "A", new = "B" } }, "x")
raises("an empty list", "is empty", tools.edit, dir .. "e.txt", {})
check("edit back", tools.edit(dir .. "e.txt", { { old = "A", new = "%1 BETA" }, { old = "a gamma", new = "%1 gamma" } }),
	("replaced 2 occurrences in %se.txt"):format(dir))
raises("edit with an empty old", "must not be empty", tools.edit, dir .. "e.txt", "", "x")
raises("edit that changes nothing", "change nothing", tools.edit, dir .. "e.txt", "BETA", "BETA")
raises("a missing text says how to recover", "read the file again", tools.edit, dir .. "e.txt", "zzz", "x")
raises("line numbers from read are named", "without the line numbers", tools.edit, dir .. "e.txt", "1: %1 BETA", "x")
do
	local lines = {}
	for i = 1, 80 do
		table.insert(lines, ("local var_%d = %d"):format(i, i * 10))
	end
	tools.write(dir .. "anchor.luau", table.concat(lines, "\n") .. "\n")
	raises("edit mismatch includes excerpt around anchor line", "current file excerpt around line 50", tools.edit,
		dir .. "anchor.luau", "local var_50 = 500\nlocal var_51 = 999", "x")
	raises("edit mismatch excerpt shows actual neighbor line", "51: local var_51 = 510", tools.edit,
		dir .. "anchor.luau", "local var_50 = 500\nlocal var_51 = 999", "x")
	tools.write(dir .. "ambig.luau", "a\nreturn 0\nb\nreturn 0\nc\nreturn 0\n")
	raises("ambiguous edit lists matching line numbers", "matches: L2: return 0; L4: return 0; L6: return 0",
		tools.edit, dir .. "ambig.luau", "return 0", "return 1")
	tools.write(dir .. "near/actual.luau", "ok\n")
	raises("missing read path lists nearby directory entries", "actual.luau", tools.read, dir .. "near/missing.luau")
	raises("missing nested read path walks up to nearest ancestor", "actual.luau", tools.read, dir .. "near/gone/file.luau")
	raises("missing edit path also lists nearby directory entries", "actual.luau", tools.edit, dir .. "near/missing.luau", "a", "b")
	local r1 = tools.read(dir .. "anchor.luau", 1, 10)
	has("first narrow read stays narrow", r1, "lines 1-10 of 80")
	local r2 = tools.read(dir .. "anchor.luau", 11, 10)
	has("second narrow read of small file widens to full file", r2, "80: local var_80 = 800")
	has("widened read notes widening", r2, "widened to full file: lines 1-80 of 80")
	local r3 = tools.read(dir .. "anchor.luau", 21, 5)
	has("subsequent read after widening stays narrow", r3, "lines 21-25 of 80")
	local noisy = {}
	for i = 1, 500 do
		if i == 250 then
			table.insert(noisy, "FAIL: case 250: AssertionError: expected 500, got 501")
		else
			table.insert(noisy, ("ok %04d - %s"):format(i, string.rep(".", 100)))
		end
	end
	tools.write(dir .. "noisy.log", table.concat(noisy, "\n") .. "\n")
	local clipped_noisy = lua(("return host.read(%q)"):format(dir .. "noisy.log"))
	has("clipped output preserves diagnostics from omitted middle", clipped_noisy, "errors in omitted middle:")
	has("clipped output surfaces buried failure line number", clipped_noisy, "L250: FAIL: case 250: AssertionError")
	local nudge1 = tools.bash("true && false || sed -i 's/a/b/' /dev/null 2>/dev/null || true")
	has("bash nudges on inline shell source patching", nudge1, "use edit() or write() directly")
	local nudge2 = tools.bash("sed -i 's/a/b/' /dev/null 2>/dev/null || true")
	has("bash nudges a second time", nudge2, "use edit() or write() directly")
	local nudge3 = tools.bash("sed -i 's/a/b/' /dev/null 2>/dev/null || true")
	lacks("bash caps shell-patch nudge at two per session", nudge3, "use edit() or write() directly")
end
tools.write(dir .. "crlf.txt", "one\r\ntwo\r\nthree\n")
check("edit across \\r\\n ends", tools.edit(dir .. "crlf.txt", "one\ntwo", "1\n2"), ("replaced 1 occurrence in %scrlf.txt"):format(dir))
check("keeps the file's ends", host.read(dir .. "crlf.txt"), "1\r\n2\r\nthree\n")
check("read shows \\r\\n ends as plain ones", tools.read(dir .. "crlf.txt"), "1: 1\n2: 2\n3: three")
tools.write(dir .. "crlf2.txt", "one\r\ntwo\r\nthree\r\n")
tools.edit(dir .. "crlf2.txt", "two", "2\n2b")
check("new text takes the file's \\r\\n ends", host.read(dir .. "crlf2.txt"), "one\r\n2\r\n2b\r\nthree\r\n")
tools.write(dir .. "crlf3.txt", "one\r\ntwo")
tools.edit(dir .. "crlf3.txt", { { old = "one\ntwo", new = "onetwo" }, { old = "onetwo", new = "1\n2" } })
check("a later change takes them too, when an earlier one took the last away", host.read(dir .. "crlf3.txt"), "1\r\n2")
tools.edit(dir .. "crlf2.txt", "2b\r\n", "x\r\ny\n")
check("and keeps them when it has them already", host.read(dir .. "crlf2.txt"), "one\r\n2\r\nx\r\ny\r\nthree\r\n")
tools.edit(dir .. "crlf2.txt", "one\r\n2", "one\n2")
check("an explicit crlf to lf edit changes the file", host.read(dir .. "crlf2.txt"), "one\n2\r\nx\r\ny\r\nthree\r\n")
tools.write(dir .. "crlf4.txt", "one\r\ntwo\r\n")
tools.edit(dir .. "crlf4.txt", { { old = "one\r\ntwo\r\n", new = "one\ntwo\n" }, { old = "two", new = "2\n3" } })
check("a later edit in the same batch does not restore crlf", host.read(dir .. "crlf4.txt"), "one\n2\n3\n")
tools.write(dir .. "lf.txt", "one\ntwo\n")
tools.edit(dir .. "lf.txt", "two", "2\n2b")
check("a file with \\n ends keeps them", host.read(dir .. "lf.txt"), "one\n2\n2b\n")
tools.write(dir .. "mixed.txt", "one\r\ntwo\nthree\n")
tools.edit(dir .. "mixed.txt", "three", "3\n3b")
check("editing the \\n tail of a mixed file keeps \\n ends", host.read(dir .. "mixed.txt"), "one\r\ntwo\n3\n3b\n")
tools.edit(dir .. "mixed.txt", "one\r\ntwo", "1\n2")
check("editing a \\r\\n slice keeps \\r\\n ends", host.read(dir .. "mixed.txt"), "1\r\n2\n3\n3b\n")

check("run preserves stdout", tools.run("printf ok; echo warning >&2"), "ok")
check("run passes argv literally", tools.run({"printf", "%s", "$HOME"}), "$HOME")
local opts = {input = "hello", split = false}
check("run passes stdin", tools.run({"cat"}, opts), "hello")
check("run leaves options alone", opts.split, false)
raises("run reports exit and stderr", "exit 7\nbad", tools.run, "echo bad >&2; exit 7")
raises("run reports timeout", "timed out", tools.run, "sleep 30", {timeout = 0.1})
raises("run reports signal", "signal 9", tools.run, "kill -9 $$")
raises("run rejects clipped stdout", "16 MiB", tools.run, "head -c 16777217 /dev/zero")
check("bash", tools.bash("echo out; echo err >&2; exit 3"), "out\nerr\n[exit 3]")
check("bash adds a newline before the status", tools.bash("printf x"), "x\n[exit 0]")
check("bash with no output", tools.bash("true"), "[exit 0]")
check("bash timeout", tools.bash("echo start; sleep 30", 0.3), "start\n[timed out and was killed]")
check("bash signal", tools.bash("kill -9 $$"), "[killed by signal 9]")
check("bash has no terminal on stdin", tools.bash("cat"), "[exit 0]")
check("a background job does not hold the call open", tools.bash("sleep 30 & echo started", 5), "started\n[exit 0]")
check("bash returns all of a long output, for code to work on", #tools.bash("seq 1 1000"), #host.sh("seq 1 1000").out + #"[exit 0]")
loop.output_limit = 100
local clipped = lua("return bash('seq 1 1000')")
check("the result the model is sent keeps its start", clipped:sub(1, 4), "1\n2\n")
check("and its end", clipped:find("1000\n[exit 0]", 1, true) ~= nil, true)
check("and says what is missing", clipped:find("bytes omitted", 1, true) ~= nil, true)
local spill = clipped:match("the whole output is in (%S+)")
check("and names the file that holds all of it", spill ~= nil, true)
check("which holds all of it", spill and host.read(spill), host.sh("seq 1 1000").out .. "[exit 0]")
check("it is clipped once, so it says so once", select(2, clipped:gsub("bytes omitted", "")), 1)
loop.output_limit = 250
tools.write(dir .. "utf8_long.txt", string.rep("€", 40) .. "\n")
local utf8_read = tools.read(dir .. "utf8_long.txt")
local shown_line = utf8_read:match("^1: ([^\n]+)")
check("over-budget single line stays valid UTF-8", shown_line ~= nil and utf8.len(shown_line) ~= nil, true)
check("over-budget single line backs up to a character boundary", shown_line and #shown_line, 48)
loop.output_limit = 30000

check("printable keeps text, newlines and tabs", loop.printable("a\tb\nc é"), "a\tb\nc é")
check("printable drops escape sequences' control bytes", loop.printable("\27]52;c;aGk=\7x\27[2Jy\r\0\127z"), "]52;c;aGk=x[2Jyz")
check("printable drops the marks that reorder text", loop.printable("a\226\128\174b\226\129\166c\194\155d"), "abcd")
check("and one that what it drops would leave behind",
	loop.printable("a\226\128\0\174b\226\194\155\128\174c\226\226\128\174\129\166d"), "abcd")
local nested, began = ("\226\128"):rep(200000) .. ("\174"):rep(200000), os.clock()
check("however deep they nest", loop.printable(nested), "")
check("in one pass", os.clock() - began < 1, true)
check("printable drops a C1 control a dropped byte would splice", loop.printable("a\194\0\155b"), "ab")
check("printable drops a C1 control left by a dropped override", loop.printable("a\194\226\128\170\128b"), "ab")

local function failed(code)
	return select(2, lua(code))
end
check("lua returns", lua("return 1 + 1, 'x', {a = 1}"), '2\nx\n{"a":1}')
check("lua prints", lua("print('a', 1) print('b')"), "a\t1\nb")
check("print renders tables and preserves tabs", lua("print({a=1}, nil, {2})"), '{"a":1}\tnil\t[2]')
check("custom display survives print", lua("print(ext('data').summary({}))"), "0 rows")
check("dense counts are keyed", lua("return ext('data').count_by({1,2,1,3})"), "{[1] = 2, [2] = 1, [3] = 1}")
check("dense groups are keyed", lua("return ext('data').group_by({{k=1}}, 'k')"), '{[1] = {[1] = {["k"] = 1}}}')
check("sparse counts are keyed", lua("print(ext('data').count_by({200,404,500}))"), "{[200] = 1, [404] = 1, [500] = 1}")
check("boolean keys are readable", lua("return {[true]=1,[false]=2}"), "{[false] = 2, [true] = 1}")
check("cycles are bounded", lua("local t={} t.self=t return t"), '{["self"] = <cycle>}')
has("NaN renders in a table", lua("return {n=0/0}"), "nan")
check("run available to model", lua("return run({'printf','ok'})"), "ok")
has("assert retains file error", lua("return json.decode(assert(host.read('missing-file.json')))"), "missing-file.json")
check("raw writes refresh the seen revision", lua(([[
	local p = %q
	write(p, 'v1')
	read(p)
	assert(host.write(p, 'v2'))
	write(p, 'v3')
	return host.read(p)
]]):format(dir .. "raw.txt")), "v3")
has("external changes after raw writes still conflict", lua(([[
	local p = %q
	assert(host.write(p, 'mine'))
	run({'tee', p}, {input='theirs'})
	write(p, 'overwrite')
]]):format(dir .. "raw.txt")), "has changed")
check("external contents preserved", host.read(dir .. "raw.txt"), "theirs")
do
	local real_write = host.write
	host.write = function() return nil, "write failed" end
	local result = lua(("return host.write(%q, 'ignored')"):format(dir .. "raw.txt"))
	host.write = real_write
	check("raw write failure preserves both results", result, "nil\nwrite failed")
	has("failed raw write does not acknowledge an external change",
		lua(("write(%q, 'overwrite')"):format(dir .. "raw.txt")), "has changed")
end
check("lua with nothing to show", lua("local x = 1"), "[no output]")
host.write(dir .. "walked/a/b.luau", "x")
check("the lua tool has host.walk", lua(("return table.concat(host.walk(%q), ' ')"):format(dir .. "walked")), "a/ a/b.luau")
check("and host.stat", lua(("return host.stat(%q).type"):format(dir .. "walked/a")), "dir")
check("and ext('text')", lua("return (ext('text').replace('1.5', '.', ','))"), "1,5")
check("a call that works has not failed", failed("return 1"), false)
lua("counter = 41")
check("lua globals persist", lua("counter += 1 return counter"), "42")
check("lua globals stay out of the harness", _G.counter, nil)
check("lua syntax error", lua("return +"):match("^error: lua:1") ~= nil, true)
check("is a failure", failed("return +"), true)
check("lua runtime error", lua("error('boom')"), "error: lua:1: boom")
check("is a failure", failed("error('boom')"), true)
loop.call_seconds = 0.2
check("lua time limit", lua("while true do end"), "error: timeout")
check("the limit holds inside pcall", lua("while true do pcall(function() while true do end end) end"), "error: timeout")
loop.call_seconds = 600

check("code calls the functions", lua(("write(%q, 'x\\n') return read(%q)"):format(dir .. "f.txt", dir .. "f.txt")), "1: x")
check("a failure keeps what was printed before it",
	lua(("print('first') print(edit(%q, 'nope', 'y')) print('never')"):format(dir .. "f.txt")),
	("first\nerror: edit: old text not found in %sf.txt: read the file again and copy the text exactly\n[current file excerpt around line 1:\n1: x\n]"):format(dir))
check("and what ran before it has happened", lua(("write(%q, 'done') error('later')"):format(dir .. "g.txt")), "error: lua:1: later")
check("so the file is there", host.read(dir .. "g.txt"), "done")
check("long brackets need no escaping",
	lua(("write(%q, [==[a \"quoted\" \\path\\ and ]] brackets]==]) return host.read(%q)"):format(dir .. "q.txt", dir .. "q.txt")),
	'a "quoted" \\path\\ and ]] brackets')
lua("read = 'shadowed'")
check("a global named like a function shadows it", lua("return type(read)"), "string")
lua("read = nil")
check("and gives it back once cleared", lua("return type(read)"), "function")

for _, assignment in { "host.sh = nil", "json.encode = nil", "_G.host.sh = nil", "string.format = nil",
	"host.load('host.sh = nil')()" } do
	local result, broke = lua(assignment)
	check(assignment .. " fails", broke, true)
	check(assignment .. " says why", result:find("is read-only", 1, true) ~= nil, true)
end
for _, digging in { "rawset(host, 'sh', nil)", "rawset(string, 'format', nil)", "host.extensions.bytes = ''",
	"host.skills.hx = ''", "host.args[1] = 'x'", "host.endpoints.exa = true",
	"getmetatable('').__index.upper = function() return 'x' end", "getmetatable('').__index = {}",
	"setmetatable(host, {})", "getmetatable(host).__index = nil", "getfenv(bash).host.sh = nil",
	"setfenv(bash, {})" } do
	local _, broke = lua(digging)
	check(digging .. " fails", broke, true)
end
check("strings still have their methods", ("still"):upper(), "STILL")
check("and the loop's own host is whole", type(host.sh), "function")
check("bash still works", lua("return bash('echo still')"), "still\n[exit 0]")
check("json still works", lua("return json.encode({1})"), "[1]")
check("and so does the loop's own json", json.encode({ 2 }), "[2]")
check("reads see the host as it is", lua("return host.cwd == " .. ("%q"):format(host.cwd)), "true")
check("a view is the same value each time", lua("return host == _G.host"), "true")
check("its tables can be iterated", lua("local n = 0 for name in host.extensions do n += 1 end return n > 0"), "true")
check("and so can the view", lua("local found = false for name in host do found = found or name == 'sh' end return found"), "true")
check("and pairs goes over the view too", lua("local found = false for name in pairs(host) do found = found or name == 'sh' end return found"), "true")
check("pairs over a plain table is as ever", lua("local n = 0 for _ in pairs({ a = 1, b = 2 }) do n += 1 end return n"), "2")
check("and over a table with an iterator of its own", lua("local t = setmetatable({ a = 1 }, { __iter = function() return function() return nil end end }) local n = 0 for _ in pairs(t) do n += 1 end return n"), "1")
check("_G.print is the print that reaches the model", lua("_G.print('through _G')"), "through _G")
check("_G is the code's own globals", lua("_G.via_g = 7 return via_g"), "7")
check("which stay out of the harness", _G.via_g, nil)
check("a chunk the code loads sees the views too", lua("return host.load('return host')() == host"), "true")
check("and has globals of its own", lua("host.load('loaded_global = 1')() return loaded_global"), "nil")
table.insert(loop.functions, { name = "twice", usage = "twice(n) -> number", run = function(n) return 2 * n end })
check("a project function is there at once", lua("return twice(21)"), "42")
check("and the model reads about it", loop.tools[1].description():find("- twice(n) -> number", 1, true) ~= nil, true)
table.remove(loop.functions)
local description = loop.tools[1].description()
lua("survivor_b = { 1 } survivor_a = 'x' local gone = 2")
has("after a compaction the model is told which globals are still set", loop.resume_text(), "are still set: ")
has("by name, in order", loop.resume_text(), "survivor_a, survivor_b")
lacks("a local is not one", loop.resume_text(), "gone")
loop.globals_listed = 1
lacks("a long list is cut", loop.resume_text(), "survivor_")
has("and says how many it left out", loop.resume_text(), " more. The checkpoint")
loop.globals_listed = 40
lua("survivor_a, survivor_b = nil, nil")

has("tool teaches checked commands", description, "run(command, opts?)")
has("tool teaches checked reads", description, "assert(host.read(")
has("tool nudges Luau over inline python in bash", description, "not python3 -c")
has("tool allows Python when Luau lacks support", description, "Reach for Python or another language only when")
for _, name in { "bash(command, timeout?)", "read(path, offset?, limit?)", "write(path, content)", "edit(path, old, new, all?)", "see(path)", "ext(name)", "[==[" } do
	check("the tool describes " .. name, description:find(name, 1, true) ~= nil, true)
end
check("the description is the same each time, for the cache", loop.tools[1].description(), description)

local started = os.time()
check("a time limit ends a sleep", select(2, host.timed(0.2, function() host.sleep(30) end)), "timeout")
check("a time limit ends a command", select(2, host.timed(0.2, function() return host.sh("sleep 30") end)), "timeout")
check("an inner limit cannot outlast the outer one", select(2, host.timed(0.2, function() return host.timed(30, function() host.sleep(30) end) end)), "timeout")
check("none of that waited", os.time() - started < 5, true)
check("a limit that is not reached changes nothing", select(2, host.timed(5, function() return host.sh("echo ok").out end)), "ok\n")
check("a negative sleep", select(2, host.timed(5, function() host.sleep(-1); return "slept" end)), "slept")
check("a negative timeout", select(2, host.timed(5, function() return host.sh("sleep 30", { timeout = -1 }).timed_out end)), true)
check("a negative timeout outside a limit", host.sh("sleep 30", { timeout = -1 }).timed_out, true)
check("a negative limit", select(2, host.timed(-1, function() while true do end end)), "timeout")
check("nan is no time at all", select(2, host.timed(5, function() return host.sh("sleep 30", { timeout = 0 / 0 }).timed_out end)), true)
local sleep_ok, sleep_err = host.timed(0.2, host.sleep, 30)
check("a time limit ends a direct sleep status", sleep_ok, false)
check("a time limit ends a direct sleep", sleep_err, "timeout")
local sh_ok, sh_err = host.timed(0.2, host.sh, "sleep 30")
check("a time limit ends a direct command status", sh_ok, false)
check("a time limit ends a direct command", sh_err, "timeout")
local neg_ok, neg_res = host.timed(5, host.sh, "sleep 30", { timeout = -1 })
check("a negative timeout on a direct command succeeds", neg_ok, true)
check("a negative timeout on a direct command still times out", neg_res.timed_out, true)
local stat_ok, stat_err = host.timed(-1, host.stat, ".")
check("a negative limit ends a direct C call status", stat_ok, false)
check("a negative limit ends a direct C call", stat_err, "timeout")
raises("a command with a NUL byte", "contains a NUL byte", host.sh, "echo a\0b")
check("a list is a program and its arguments, each passed as it is", host.sh({ "printf", "%s|", "it's", "a b", "$HOME", "`x`", 7 }).out, "it's|a b|$HOME|`x`|7|")
raises("an empty list", "the command list is empty", host.sh, {})
raises("a list with a table in it", "command[2] is a table", host.sh, { "echo", {} })
raises("a list with a NUL byte", "command[2] contains a NUL byte", host.sh, { "echo", "a\0b" })
check("input goes to stdin", host.sh({ "base64", "-d" }, { input = "aGVsbG8=" }).out, "hello")
check("all of a large input", host.sh("wc -c", { input = string.rep("x", 3000000) }).out, "3000000\n")
check("an empty input is an empty stdin", host.sh("cat; echo end", { input = "" }).out, "end\n")
check("a command may stop reading its input", host.sh("head -c 2", { input = string.rep("y", 3000000) }).out, "yy")
raises("an input that is not text", "input is the text", host.sh, "cat", { input = {} })
raises("a path with a NUL byte", "contains a NUL byte", host.read, "a\0b")
local hog_ok, hog_err = pcall(function()
	local hoard = {}
	for i = 1, 1e7 do
		hoard[i] = string.rep("x", 1e6) .. i
	end
end)
check("a script that eats memory is stopped", hog_ok, false)
check("with an ordinary error", tostring(hog_err):find("not enough memory", 1, true) ~= nil, true)
check("and the harness lives on", json.encode({ 1 }), "[1]")
check("with its memory back", gcinfo() < 64 * 1024, true)

check("this test runs where it can write", host.write(".hx/ext/greet.luau", "-- greets\nreturn { hello = function(n) return 'hello ' .. n end }\n"), true)
check("ext", loop.ext("greet").hello("x"), "hello x")
check("ext is cached", loop.ext("greet"), loop.ext("greet"))
host.write(".hx/ext/greet.luau", "-- greets\nreturn { hello = function(n) return 'hi ' .. n end }\n")
check("ext reloads a changed file", loop.ext("greet").hello("x"), "hi x")
check("ext from the lua tool", lua("return ext('greet').hello('y')"), "hi y")
host.write(".hx/ext/uses.luau", "-- uses a function\nreturn { run = function() return bash('echo from ext') end }\n")
check("an extension can call the functions", loop.ext("uses").run(), "from ext\n[exit 0]")
host.write(".hx/ext/twice.luau", "-- uses another extension\nreturn { hello = function(n) return ext('greet').hello(n) .. '!' end }\n")
check("an extension can use another", loop.ext("twice").hello("z"), "hi z!")
host.write(".hx/ext/meddle.luau", "-- meddles\nreturn { f = function() host.sh = nil end }\n")
raises("an extension cannot assign to the host either", "host is read-only", loop.ext("meddle").f)
check("so commands still run", tools.bash("echo ok"), "ok\n[exit 0]")
host.write(".hx/ext/broken.luau", "return {")
raises("a broken extension", "ext/broken", loop.ext, "broken")
raises("a missing extension", "no extension nope", loop.ext, "nope")
raises("a path as an extension name", "letters, digits", loop.ext, "../x")
host.write(".hx/ext/_x.luau", "-- shared code\nreturn { two = function() return 2 end }\n")
check("a helper extension loads", loop.ext("_x").two(), 2)
local prompt = loop.system_prompt()
has("the prompt nudges Luau over inline python", prompt, "do not run inline python/python3")
has("the prompt allows Python when Luau lacks support", prompt, "Use Python or another language only when Luau")
has("the prompt discourages paging datasets", prompt, "avoid paging raw rows into context")
has("grep takes a regex", prompt, "grep(pattern, opts) uses regexes")
has("files takes a glob", prompt, "files(glob) lists files matching a glob")
check("the prompt lists the other extensions", prompt:find("- greet: greets", 1, true) ~= nil, true)
check("but not a helper", prompt:find("_x", 1, true), nil)
host.sh("rm -rf .hx")

local real_sh = host.sh
local function with_rg(found: boolean): string
	host.sh = function(command: string, options: any): any
		if command == "command -v rg" then
			return { out = "", code = found and 0 or 1 }
		end
		return real_sh(command, options)
	end
	local text = loop.system_prompt()
	host.sh = real_sh
	return text
end
check("with rg, the prompt prefers it to grep",
	with_rg(true):find("use rg through bash rather than plain grep", 1, true) ~= nil, true)
check("without rg, the prompt does not name it", with_rg(false):find("ripgrep", 1, true), nil)

local saved_model = loop.model
loop.model = "deepseek-flash"
has("a deepseek model is asked to keep its thinking short", loop.system_prompt(), "Minimize thinking tokens")
if host.provider ~= "deepseek" then
	loop.model = "gemini-4-helium"
	lacks("other models are not", loop.system_prompt(), "Minimize thinking tokens")
end
loop.model = saved_model

table.insert(loop.functions, { name = "nested", usage = "nested(code, seconds?) -> text", run = function(code, seconds)
	local outer = loop.call_seconds
	loop.call_seconds = seconds or outer
	local result = loop.tools[1].run({ code = code })
	loop.call_seconds = outer
	return result
end })
check("a nested lua call keeps the outer call's prints",
	lua("print('outer 1') local inner = nested('print(\"inner\")') print('outer 2') return inner"), "outer 1\nouter 2\ninner")
check("and so does one that fails",
	lua("print('outer 1') local inner = nested('error(\"no\", 0)') print('outer 2') return inner"), "outer 1\nouter 2\nerror: no")
check("or runs out of time",
	lua("print('outer 1') local inner = nested('print(1) while true do end', 0.2) print('outer 2') return inner"),
	"outer 1\nouter 2\n1\nerror: timeout")
local replies, next_id = {}, 0
local function calls(code)
	next_id += 1
	return { status = "requires_action", steps = { { type = "function_call", id = "c" .. next_id, name = "lua", arguments = { code = code } } } }
end
local done = { status = "completed", steps = { { type = "thought", signature = "s" } } }
local request = loop.request
loop.request = function()
	return assert(table.remove(replies, 1), "the scripted model ran out of replies")
end
table.insert(loop.functions, { name = "subagent", usage = "subagent() -> text", run = function()
	local talk = loop.Conversation.new()
	talk:say("a sub-task")
	loop.turn("system", talk)
	return "the sub-agent is done"
end })
replies = { calls("return subagent()"), calls("return bash('echo same')"), done, done }
local talk = loop.Conversation.new()
talk:say("the task")
host.write(".hx/here", "")
loop.turn("system", talk)
check("the script was played to the end", #replies, 0)
local logged = {}
for _, name in host.list(".hx/log") or {} do
	if name:match("%.json$") then
		table.insert(logged, name)
	end
end
check("a sub-agent's conversation is logged, and only its", #logged, 1)
check("under the session's name and its number", (logged[1] or ""):match("%-sub%-1%.json$"), "-sub-1.json")
local sub = json.decode(host.read(".hx/log/" .. (logged[1] or "")) or "{}")
check("with the system prompt it ran on", sub.system, "system")
check("from its task", sub.steps and sub.steps[1].content[1].text, "a sub-task")
check("to its last reply", sub.steps and #sub.steps, 4)
host.sh("rm -rf .hx")
loop.request = request
table.remove(loop.functions)
table.remove(loop.functions)

local function message(lines)
	local i = 0
	local got = loop.read_message(function()
		i += 1
		return lines[i]
	end)
	return got, i
end
check("a plain line is a message", message({ "hello", "next" }), "hello")
check("a plain line reads one line", select(2, message({ "hello", "next" })), 1)
check("the end of input", message({}), nil)
check("a paste is one message", message({ "\27[200~first", "second", "third\27[201~", "next" }), "first\nsecond\nthird")
check("a paste reads up to its end", select(2, message({ "\27[200~a", "b\27[201~", "next" })), 2)
check("a paste on one line", message({ "\27[200~one\27[201~", "next" }), "one")
check("typed text around a paste", message({ "before \27[200~a", "b\27[201~ after" }), "before a\nb after")
check("a paste cut short by the end of input", message({ "\27[200~a", "b" }), "a\nb")
check("empty lines in a paste", message({ "\27[200~a", "", "b\27[201~" }), "a\n\nb")

local logged_lead = {}
local real_log, was_quiet = host.log, host.quiet
host.quiet = false
host.log = function(line)
	table.insert(logged_lead, line)
end
loop.workflow = "RPI"
local lead = loop.lead_prompt()
loop.workflow = nil
host.quiet = was_quiet
host.log = real_log
has("lead_prompt normalizes the workflow skill name", lead, "follows the rpi workflow")
check("lead_prompt logs the workflow skill", table.concat(logged_lead, "\n"), "  skill rpi")

local traced = {}
host.quiet = false
host.log = function(line)
	table.insert(traced, line)
end
local _, trace_failed = loop.tools[1].run({
	code = [[
		host.sh("echo hi")
		host.sh({ "echo", "arr" })
		host.write("trace.txt", "abc\n")
		host.read("trace.txt")
		host.list(".")
		host.walk(".", { glob = "*.txt" })
		ext("search").files("*.txt")
		ext("search").grep("abc")
		bash("echo b")
		read("trace.txt")
		host.stat("trace.txt")
		host.env("PATH")
	]],
})
host.quiet = was_quiet
host.log = real_log
host.sh({ "rm", "-f", "trace.txt" })
check("traced lua call succeeds", trace_failed, false)
check("traced primitives and extensions log once each without duplicates", table.concat(traced, "\n"), table.concat({
	"  sh echo hi",
	"  sh echo arr",
	"  write trace.txt",
	"  read trace.txt",
	"  list .",
	"  walk . *.txt",
	"  files *.txt",
	"  grep abc",
	"  bash echo b",
	"  read trace.txt",
}, "\n"))

local real_sh = host.sh
local seen_network = {}
host.sh = function(command, opts)
	table.insert(seen_network, if opts then tostring(opts.network) else "nil")
	return real_sh(command, { timeout = 5 })
end
loop.shell_network = false
local caller_opts_ok = lua([[
	local opts = { network = true }
	host.sh("echo a")
	host.sh("echo b", opts)
	return opts.network
]])
loop.shell_network = true
host.sh = real_sh
check("shell_network = false applies to direct host.sh calls", table.concat(seen_network, ","), "false,false")
check("shell_network = false does not mutate caller opts", caller_opts_ok, "true")

checks.done("tools")
