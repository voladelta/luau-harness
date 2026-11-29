--!strict

type Config = { runs: number, margin: number, timeout: number, blind: boolean, allow: { string }?, deny: { string }? }

type Measure = { kind: string, value: number }

type Round = { gain: number, kind: string, mine: { number }, theirs: { number } }

type Champion = { trial: number, dir: string, built: string, kind: string, value: number }

type Entry = {
	trial: number,
	time: number?,
	note: string?,
	verdict: string?,
	why: string?,
	value: number?,
	screen: Round?,
	confirm: Round?,
}

local kit: string, state: string = host.args[1], host.args[2]
local project: string = host.cwd
local reads: { string }, writes: { string } = {}, {}
for i = 3, #host.args, 2 do
	table.insert(host.args[i] == "--ro" and reads or writes, host.args[i + 1])
end

local own = {
	read = { project, kit, table.unpack(reads) },
	write = { state },
	inert = { project, state, table.unpack(writes) },
}

local defaults: { [string]: number | boolean } = { runs = 5, margin = 0.02, timeout = 600, blind = false }
local config: Config

local function valid_patterns(key: string, value: any): ({ string }?, string?)
	if type(value) ~= "table" then
		return nil, ("kit.json: %s must be a list of path patterns"):format(key)
	end
	local n = #value
	if n == 0 then
		return nil, ("kit.json: %s must be a non-empty list of path patterns"):format(key)
	end
	local count = 0
	local list: { string } = {}
	for k, v in value do
		count += 1
		if type(k) ~= "number" or k < 1 or k > n or k % 1 ~= 0 or type(v) ~= "string" then
			return nil, ("kit.json: %s must be a list of path patterns"):format(key)
		end
	end
	if count ~= n then
		return nil, ("kit.json: %s must be a list of path patterns"):format(key)
	end
	for _, pat in ipairs(value) do
		if pat == "" or pat:sub(1, 1) == "/" or pat:find("\0", 1, true) then
			return nil, ("kit.json: %s contains an invalid pattern %q"):format(key, pat)
		end
		local body = if pat:sub(-1) == "/" then pat:sub(1, -2) else pat
		if body == "" then
			return nil, ("kit.json: %s contains an invalid pattern %q"):format(key, pat)
		end
		for _, seg in body:split("/") do
			if seg == "" or seg == "." or seg == ".." then
				return nil, ("kit.json: %s contains an invalid pattern %q"):format(key, pat)
			end
		end
		table.insert(list, pat)
	end
	return list
end

local function read_config(): (Config?, ...string)
	local result: { [string]: any } = table.clone(defaults)
	local text = host.read(kit .. "/kit.json")
	if not text then
		return result :: Config
	end
	local given, err = json.decode(text)
	if type(given) ~= "table" then
		return nil, "kit.json is not a JSON object" .. (err and ": " .. err or "")
	end
	for key, value in given do
		if key == "allow" or key == "deny" then
			local list, why = valid_patterns(key, value)
			if not list then
				return nil, why :: string
			end
			result[key] = list
		elseif defaults[key] == nil then
			return nil,
				("kit.json: unknown key %s; the keys are runs, margin, timeout, blind, allow and deny"):format(
					tostring(key)
				)
		elseif type(value) ~= type(defaults[key]) then
			return nil, ("kit.json: %s must be a %s"):format(key, type(defaults[key]))
		else
			result[key] = value
		end
	end
	if result.runs < 1 or result.runs % 1 ~= 0 then
		return nil, "kit.json: runs must be a whole number, 1 or more"
	end
	if not (result.margin >= 0) or not (result.timeout > 0) then
		return nil, "kit.json: margin must be 0 or more, and timeout more than 0"
	end
	return result :: Config
end

local function segment_matches(pat: string, seg: string): boolean
	local regex = "^" .. pat:gsub("([%^%$%(%)%%%.%[%]%+%-])", "%%%1"):gsub("%*", ".*"):gsub("%?", ".") .. "$"
	return seg:match(regex) ~= nil
end

local function path_matches(pat: string, path: string): boolean
	if pat:sub(-1) == "/" then
		return path:sub(1, #pat) == pat
	end
	local pats = pat:split("/")
	local segs = path:split("/")
	local memo: { [number]: boolean } = {}
	local stride = #segs + 2
	local function step(pi: number, si: number): boolean
		local key = pi * stride + si
		local cached = memo[key]
		if cached ~= nil then
			return cached
		end
		local matched = false
		if pi > #pats then
			matched = si > #segs
		elseif pats[pi] == "**" then
			if pi == #pats then
				matched = si <= #segs
			else
				matched = step(pi + 1, si) or (si <= #segs and step(pi, si + 1))
			end
		elseif si <= #segs and segment_matches(pats[pi], segs[si]) then
			matched = step(pi + 1, si + 1)
		end
		memo[key] = matched
		return matched
	end
	return step(1, 1)
end

local function matches_any(patterns: { string }, path: string): boolean
	for _, pat in patterns do
		if path_matches(pat, path) then
			return true
		end
	end
	return false
end

local function say(text: string)
	if not host.quiet then
		host.log(host.printable("judge: " .. text))
	end
end

local function quote(text: string): string
	return "'" .. text:gsub("'", "'\\''") .. "'"
end

local function tail(text: string, limit: number): string
	text = text:gsub("%s+$", "")
	return #text <= limit and text or "..." .. text:sub(-limit)
end

local function shell(command: string): string
	local result = host.sh("set -o pipefail; " .. command,
		{ timeout = 3600, hangup = true, read = own.read, write = own.write, inert = own.inert })
	if result.code ~= 0 then
		error(("%s: %s"):format(command, tail(result.out, 500)), 0)
	end
	return result.out
end

local git_dir = state .. "/git"

local function git(args: string, env: string?): string
	return shell(("%sGIT_CONFIG_NOSYSTEM=1 git --git-dir=%s -c core.autocrlf=false -c core.symlinks=true "
		.. "-c core.fileMode=true %s"):format(env or "", quote(git_dir), args))
end

local function tree(dir: string): string
	local index = state .. "/index"
	shell(("rm -f %s %s.lock"):format(quote(index), quote(index)))
	local env = ("cd %s && GIT_INDEX_FILE=%s "):format(quote(dir), quote(index))
	git("--work-tree=. add --all --force .", env)
	return git("write-tree", env):match("%x+") :: string
end

local start_tree: string

local function write_patch(to_tree: string, name: string)
	git(("diff --binary --full-index --no-color --no-ext-diff --no-textconv --src-prefix=a/ --dst-prefix=b/ %s %s > %s")
		:format(start_tree, to_tree, quote(state .. "/" .. name)))
end

local function unlock(path: string)
	host.sh(("if [ -d %s ] && [ ! -L %s ]; then find %s -type d -exec chmod u+rwx {} ';' 2>/dev/null || true; fi")
		:format(quote(path), quote(path), quote(path)), own)
end

local function remove(path: string)
	unlock(path)
	shell("rm -rf " .. quote(path))
end

local function candidate(dir: string, script: string): (number?, ...string)
	local stdout = state .. "/stdout"
	local wall = table.clone(writes)
	table.insert(wall, dir)
	table.insert(wall, stdout)
	remove(dir .. "/.judge")
	shell(("mkdir -p %s/.judge/tmp && cp %s %s/.judge/ && rm -f %s && : > %s"):format(quote(dir),
		quote(kit .. "/" .. script), quote(dir), quote(stdout), quote(stdout)))
	local result = host.sh(("cd %s && TMPDIR=$PWD/.judge/tmp ./.judge/%s > %s 2>&1"):format(quote(dir), script,
		quote(stdout)), {
		timeout = config.timeout,
		read = reads,
		write = wall,
		hangup = true,
	})
	unlock(dir)
	if result.code == 0 then
		if script == "run" then
			remove(dir .. "/.judge")
			shell(("mkdir -p %s/.judge && mv -f %s %s/.judge/stdout"):format(quote(dir), quote(stdout), quote(dir)))
		else
			shell("rm -f " .. quote(stdout))
		end
		return result.seconds
	end
	local shown = if config.blind then "" else tail(host.sh({ "tail", "-c", "1500", stdout }, own).out, 1500)
	shell("rm -f " .. quote(stdout))
	local how = result.timed_out and ("timed out after %g s"):format(config.timeout)
		or result.signal and "was killed by signal " .. result.signal
		or "exited " .. result.code
	if config.blind then
		return nil, ("%s %s"):format(script, how)
	end
	return nil, ("%s %s:\n%s"):format(script, how, shown)
end

local function snapshot(dir: string)
	remove(dir)
	shell(("mkdir -p %s && tar -C %s --exclude=.git --exclude=./.hx -cf - . | tar -C %s -xf -"):format(
		quote(dir), quote(project), quote(dir)))
end

local workdir = state .. "/run"

local function has_script(path: string): boolean
	local info = host.stat(path)
	if not info then
		return false
	end
	if info.type == "file" then
		return true
	end
	return host.sh({ "test", "-f", path }, own).code == 0
end

type Diff = { remove: { string }, copy: { string }, deleted: { string } }

local function write_paths(file: string, paths: { string })
	local parts: { string } = {}
	for _, path in paths do
		table.insert(parts, "./" .. path .. "\0")
	end
	local ok, why = host.write(file, table.concat(parts))
	if not ok then
		error("cannot write path list: " .. tostring(why), 0)
	end
end

local function stage_permitted(dir: string, diff: Diff)
	shell(("cp -a %s/start/src %s"):format(quote(state), quote(workdir)))
	local remove_file = state .. "/remove"
	local copy_file = state .. "/copy"
	if #diff.remove > 0 then
		write_paths(remove_file, diff.remove)
		shell(("cd %s && xargs -0 -r rm -rf -- < %s"):format(quote(workdir), quote(remove_file)))
		shell("rm -f " .. quote(remove_file))
	end
	local prune: { string } = {}
	local seen: { [string]: boolean } = {}
	for _, path in diff.deleted do
		local parent = path:match("^(.+)/[^/]+$")
		while parent and not seen[parent] do
			seen[parent] = true
			if not host.stat(dir .. "/src/" .. parent) then
				table.insert(prune, parent)
			end
			parent = parent:match("^(.+)/[^/]+$")
		end
	end
	if #prune > 0 then
		table.sort(prune, function(a: string, b: string): boolean
			return #a > #b
		end)
		write_paths(remove_file, prune)
		host.sh(("cd %s && xargs -0 -r rmdir -- 2>/dev/null < %s || true"):format(
			quote(workdir), quote(remove_file)), own)
		shell("rm -f " .. quote(remove_file))
	end
	if #diff.copy > 0 then
		write_paths(copy_file, diff.copy)
		shell(("tar -C %s/src --null --no-recursion -T %s -cf - | tar -C %s -xf -"):format(
			quote(dir), quote(copy_file), quote(workdir)))
		shell("rm -f " .. quote(copy_file))
	end
end

local function build(dir: string, diff: Diff?): (boolean, ...string)
	remove(workdir)
	remove(dir .. "/built")
	if diff then
		stage_permitted(dir, diff)
	else
		shell(("cp -a %s/src %s"):format(quote(dir), quote(workdir)))
	end
	if has_script(kit .. "/build") then
		local seconds, why = candidate(workdir, "build")
		if not seconds then
			return false, why
		end
	end
	shell(("mv %s %s/built"):format(quote(workdir), quote(dir)))
	return true
end

local function measure(built: string): (Measure?, ...string)
	local dir = workdir
	remove(dir)
	shell(("cp -a %s %s"):format(quote(built), quote(dir)))
	local seconds, why = candidate(dir, "run")
	if not seconds then
		return nil, why
	end
	if not has_script(kit .. "/check") then
		return { kind = "seconds", value = seconds }
	end
	shell(("find %s -type l -delete"):format(quote(dir)))
	local wall = table.clone(reads)
	table.insert(wall, kit)
	table.insert(wall, dir)
	local result = host.sh(("cd %s && TMPDIR=%s %s %s"):format(quote(kit), quote(state .. "/tmp"),
		quote(kit .. "/check"), quote(dir)), {
		timeout = config.timeout,
		read = wall,
		write = { state .. "/tmp" },
		inert = { project, dir, table.unpack(writes) },
		hangup = true,
	})
	if result.timed_out then
		return nil, ("the check timed out after %g s"):format(config.timeout)
	elseif result.code ~= 0 then
		return nil, config.blind and "the check failed" or "the check failed:\n" .. tail(result.out, 1500)
	end
	local last = result.out:match("([^\n]*)%s*$")
	local score = tonumber(last)
	if not score then
		return { kind = "seconds", value = seconds }
	end
	if not (score > 0 and score < math.huge) then
		return nil, "the check's score must be a positive, finite number" .. (config.blind and "" or ", not " .. last)
	end
	return { kind = "score", value = score }
end

local function gain(a: Measure, b: Measure): number
	if a.kind == "seconds" then
		return a.value > 0 and b.value / a.value - 1 or 0
	end
	return a.value / b.value - 1
end

local function median(list: { number }): number
	local sorted = table.clone(list)
	table.sort(sorted)
	local n = #sorted
	return n % 2 == 1 and sorted[(n + 1) // 2] or (sorted[n // 2] + sorted[n // 2 + 1]) / 2
end

local function percent(fraction: number): string
	return ("%+.1f%%"):format(fraction * 100)
end

local function show(kind: string, value: number): string
	return kind == "seconds" and ("%.3f s"):format(value) or ("score %.6g"):format(value)
end

local function round(built: string, champion: Champion): (string?, Round?, ...string?)
	local gains: { number }, mine: { number }, theirs: { number }, kind: string? = {}, {}, {}, nil
	for _ = 1, config.runs do
		local a: Measure?, b: Measure?, why: string?, champion_why: string?
		if math.random() < 0.5 then
			a, why = measure(built)
			if not a then
				return nil, nil, why
			end
			b, champion_why = measure(champion.built)
		else
			b, champion_why = measure(champion.built)
			if b then
				a, why = measure(built)
			end
		end
		if not b then
			error("the champion failed, so the kit or the machine is not steady: " .. tostring(champion_why), 0)
		end
		if not a then
			return nil, nil, why
		end
		if a.kind ~= b.kind or (kind and a.kind ~= kind) then
			return nil, nil, "the check reported a score for some runs and not others"
		end
		kind = a.kind
		table.insert(gains, gain(a, b))
		table.insert(mine, a.value)
		table.insert(theirs, b.value)
	end
	local middle, ahead = median(gains), 0
	for _, g in gains do
		ahead += g > 0 and 1 or 0
	end
	local result: Round = { gain = middle, kind = kind :: string, mine = mine, theirs = theirs }
	if middle > config.margin and ahead >= #gains - 1 then
		return "better", result
	end
	return middle < -config.margin and "worse" or "same", result
end

local champion: Champion?
local start_value: Measure?
local trials, ledger: { string }, counts: { [string]: number } = 0, {}, {}
local current: { entry: Entry, dir: string }?

local function record(entry: Entry)
	local line: string = json.encode(entry)
	local content = (#ledger == 0 and line or table.concat(ledger, "\n") .. "\n" .. line) .. "\n"
	local wrote, why = host.write(state .. "/ledger.jsonl", content)
	if not wrote then
		error("cannot write the ledger: " .. tostring(why), 0)
	end
	table.insert(ledger, line)
	local verdict = entry.verdict :: string
	counts[verdict] = (counts[verdict] or 0) + 1
end

local function crown(trial: number, dir: string, kind: string, value: number)
	local previous = champion
	shell(("mv %s/champion.patch.tmp %s/champion.patch"):format(quote(state), quote(state)))
	champion = { trial = trial, dir = dir, built = dir .. "/built", kind = kind, value = value }
	if previous then
		if previous.trial == 0 and (config.allow or config.deny) then
			host.try(remove, previous.built)
		else
			host.try(remove, previous.dir)
		end
	end
end

local function champion_name(c: Champion): string
	return c.trial == 0 and "the starting point" or "trial " .. c.trial
end

local function start()
	local dir = state .. "/start"
	git("init --quiet --bare " .. quote(git_dir), "")
	snapshot(dir .. "/src")
	start_tree = tree(dir .. "/src")
	write_patch(start_tree, "champion.patch")
	local ok, why = build(dir)
	local result: Measure?
	if ok then
		result, why = measure(dir .. "/built")
	end
	if result then
		champion = { trial = 0, dir = dir, built = dir .. "/built", kind = result.kind, value = result.value }
		start_value = result
		say(("the starting point passes (%s); it is the champion"):format(show(result.kind, result.value)))
	else
		say("the starting point does not pass, so the first submission that does becomes the champion:\n"
			.. tostring(why))
	end
	record({ trial = 0, verdict = result and "start" or "start fails", why = why, value = result and result.value })
end

local function check_paths(to_tree: string): ({ string }, Diff?)
	if not config.allow and not config.deny then
		return {}, nil
	end
	local list_file = state .. "/changed"
	git(("diff --name-status --no-renames -z %s %s > %s"):format(start_tree, to_tree, quote(list_file)))
	local raw, why = host.read(list_file)
	shell("rm -f " .. quote(list_file))
	if not raw then
		error("cannot read changed file list: " .. tostring(why), 0)
	end
	local bad: { string } = {}
	local diff: Diff = { remove = {}, copy = {}, deleted = {} }
	for status, path in raw:gmatch("([^%z]+)%z([^%z]+)%z") do
		if (config.allow and not matches_any(config.allow, path))
			or (config.deny and matches_any(config.deny, path))
		then
			table.insert(bad, path)
		else
			table.insert(diff.remove, path)
			if status == "D" then
				table.insert(diff.deleted, path)
			else
				table.insert(diff.copy, path)
			end
		end
	end
	return bad, diff
end

local function judge(entry: Entry, dir: string, to_tree: string): (string, ...Measure)
	local bad, diff = check_paths(to_tree)
	if #bad > 0 then
		local shown = table.move(bad, 1, math.min(#bad, 20), 1, {})
		local more = if #bad > #shown then (" and %d more"):format(#bad - #shown) else ""
		entry.verdict = "invalid"
		entry.why = "edits outside permitted files: " .. table.concat(shown, ", ") .. more
		return if config.blind then "invalid: edits outside permitted files." else "invalid: " .. entry.why
	end
	local ok, why = build(dir, diff)
	if not ok then
		entry.verdict, entry.why = "broken", why
		return "broken: the build failed, so nothing was measured.\n" .. tostring(why)
	end
	if not champion then
		local result: Measure?
		result, why = measure(dir .. "/built")
		if not result then
			entry.verdict, entry.why = "invalid", why
			return "invalid: nothing passes yet.\n" .. tostring(why)
		end
		entry.verdict, entry.value = "champion", result.value
		return "champion: this is the first version that passes, so it is the champion now, and later submissions "
			.. "are measured against it.", result
	end
	local verdict, screen, failed = round(dir .. "/built", champion)
	if not screen then
		entry.verdict, entry.why = "invalid", failed
		return "invalid: " .. tostring(failed)
	end
	entry.screen = screen
	local numbers = ("%s against the champion (medians %s and %s)"):format(percent(screen.gain),
		show(screen.kind, median(screen.mine)), show(screen.kind, median(screen.theirs)))
	if verdict ~= "better" then
		local named = verdict == "same" and "no different" or "worse"
		entry.verdict = named
		return config.blind and named .. ": not better than the champion by the margin."
			or ("%s: %s in %d pair%s; a change counts from %s."):format(named, numbers, config.runs,
				config.runs == 1 and "" or "s", percent(config.margin))
	end
	local confirmed, again, failed_again = round(dir .. "/built", champion)
	if not again then
		entry.verdict, entry.why = "invalid", failed_again
		return "invalid on fresh runs: " .. tostring(failed_again)
	end
	entry.confirm = again
	if confirmed ~= "better" then
		entry.verdict = "not confirmed"
		return config.blind and "not confirmed: better at first, but not on fresh runs."
			or ("not confirmed: %s at first, but %s on fresh runs."):format(numbers, percent(again.gain))
	end
	entry.verdict = "win"
	return (config.blind and "win: better than the champion, and again on fresh runs."
		or ("win: %s, and %s again on fresh runs."):format(numbers, percent(again.gain)))
		.. " This is the champion now.", { kind = again.kind, value = median(again.mine) }
end

local function submit(note: string): string
	trials += 1
	local trial = trials
	local dir = ("%s/trials/%d"):format(state, trial)
	local entry: Entry = { trial = trial, time = os.time(), note = note:sub(1, 2000) }
	current = { entry = entry, dir = dir }
	snapshot(dir .. "/src")
	local cand_tree = tree(dir .. "/src")
	write_patch(cand_tree, ("trials/%d.patch"):format(trial))
	local answer, crowned = judge(entry, dir, cand_tree)
	if crowned then
		shell(("rm -rf %s/built/.judge && cp %s/trials/%d.patch %s/champion.patch.tmp"):format(quote(dir),
			quote(state), trial, quote(state)))
	end
	record(entry)
	current = nil
	if crowned then
		crown(trial, dir, crowned.kind, crowned.value)
	else
		remove(dir)
		if champion then
			answer ..= ("\nThe champion is still %s."):format(champion_name(champion))
		end
	end
	say(("trial %d: %s"):format(trial, entry.verdict :: string))
	return ("Trial %d. %s"):format(trial, answer)
end

local function abandon(err: unknown): string
	if not current then
		return "the judge failed after recording its verdict: " .. tostring(err)
	end
	local entry, dir = current.entry, current.dir
	current = nil
	local verdict, why = (err == "hung up" or err == "terminated") and "stopped" or "error", tostring(err)
	entry.verdict, entry.why = verdict, why
	host.try(record, entry)
	host.try(unlock, dir)
	host.try(unlock, workdir)
	host.try(host.sh, ("rm -rf %s %s %s/champion.patch.tmp"):format(quote(dir), quote(workdir), quote(state)), own)
	say(("trial %d: %s: %s"):format(entry.trial, verdict, why))
	return ("Trial %d. %s: the judge could not finish it, through no fault of the submission: %s"):format(entry.trial,
		verdict, why)
end

local function summary_text(): string
	local parts = {}
	for _, verdict in { "win", "champion", "not confirmed", "no different", "worse", "invalid", "broken", "error",
		"stopped" } do
		if counts[verdict] then
			table.insert(parts, ("%d %s"):format(counts[verdict], verdict))
		end
	end
	local lines = { ("hx judge: %d trial%s%s"):format(trials, trials == 1 and "" or "s",
		#parts > 0 and ": " .. table.concat(parts, ", ") or "") }
	if champion and champion.trial > 0 then
		local against = start_value and (", the start %s"):format(show(start_value.kind, start_value.value)) or ""
		table.insert(lines, ("the champion is trial %d (%s%s); apply it with git apply %s/champion.patch"):format(
			champion.trial, show(champion.kind, champion.value), against, state))
	elseif champion then
		table.insert(lines, ("nothing beat the starting point (%s)"):format(show(champion.kind, champion.value)))
	else
		table.insert(lines, "nothing passed")
	end
	table.insert(lines, ("the ledger is %s/ledger.jsonl"):format(state))
	return table.concat(lines, "\n")
end

local function summary()
	host.log(host.printable(summary_text()))
	unlock(state)
	host.sh(("cd %s && { rm -rf run stdout changed remove copy tmp git index index.lock start; find trials -mindepth 1 -maxdepth 1 -type d -exec rm -rf {} +; }")
		:format(quote(state)), own)
end

local function main(): number
	local given, why = read_config()
	if not given then
		print(why)
		return 2
	end
	config = given
	local seconds, nanoseconds = host.wall_time()
	math.randomseed(bit32.band(bit32.bxor(math.random(0, 0x7fffffff), seconds % 0x100000000, nanoseconds), 0x7fffffff))
	local started, err = host.try(start)
	if not started then
		print((("cannot measure the starting point: " .. tostring(err)):gsub("\n", " ")))
		return 1
	end
	print("ready")
	while true do
		local read, line = host.try(host.input)
		if not read or not line then
			break
		end
		local request = json.decode(line)
		local note = type(request) == "table" and type(request.note) == "string" and request.note or ""
		local done, answer = host.try(submit, note)
		if not done then
			local stop = answer == "hung up"
			answer = abandon(answer)
			if stop then
				break
			end
		end
		print(json.encode(answer))
	end
	summary()
	return 0
end

return { main = main }
