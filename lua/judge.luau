--!strict

type Config = {
	runs: number,
	margin: number,
	timeout: number,
	blind: boolean,
	allow: { string }?,
	deny: { string }?,
	cpus: number?,
}

type Measure = { kind: string, value: number }

type Round = { gain: number, kind: string, mine: { number }, theirs: { number }, seeds: { number } }

type Champion = { trial: number, dir: string, built: string, kind: string, value: number }

type Entry = {
	trial: number,
	time: number?,
	note: string?,
	verdict: string?,
	why: string?,
	value: number?,
	seed: number?,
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

local function patterns_problem(key: string, value: unknown): string?
	local not_list = ("kit.json: %s must be a non-empty list of path patterns"):format(key)
	if type(value) ~= "table" or #value == 0 then
		return not_list
	end
	local count = 0
	for _, pattern in value do
		if type(pattern) ~= "string" then
			return not_list
		end
		local function bad(why: string): string
			return ("kit.json: %s has the pattern %q; %s"):format(key, pattern, why)
		end
		for _, name in (pattern:gsub("/$", "")):split("/") do
			if name == "" or name == "." or name == ".." then
				return bad("a pattern is relative to the project, with no empty, . or .. names")
			elseif name ~= "**" and name:find("**", 1, true) then
				return bad("** stands alone between slashes, as in src/**/*.c")
			end
		end
		count += 1
	end
	return if count == #value then nil else not_list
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
			local problem = patterns_problem(key, value)
			if problem then
				return nil, problem
			end
		elseif key == "cpus" then
			if type(value) ~= "number" or value < 1 or value % 1 ~= 0 then
				return nil, "kit.json: cpus must be a whole number, 1 or more"
			end
		elseif defaults[key] == nil then
			return nil, ("kit.json: unknown key %s; the keys are runs, margin, timeout, blind, allow, deny and cpus")
				:format(tostring(key))
		elseif type(value) ~= type(defaults[key]) then
			return nil, ("kit.json: %s must be a %s"):format(key, type(defaults[key]))
		end
		result[key] = value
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
	if not pat:find("/", 1, true) then
		pat = "**/" .. pat
	elseif pat:sub(-1) == "/" then
		pat ..= "**"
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

local function candidate(dir: string, script: string, seed: number?): (number?, ...string)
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
		env = { HX_JUDGE_SEED = seed or false },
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
local held = state .. "/pair"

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

local function build(dir: string): (boolean, ...string)
	remove(workdir)
	remove(dir .. "/built")
	shell(("cp -a %s/src %s"):format(quote(dir), quote(workdir)))
	if has_script(kit .. "/build") then
		local seconds, why = candidate(workdir, "build")
		if not seconds then
			return false, why
		end
	end
	shell(("mv %s %s/built"):format(quote(workdir), quote(dir)))
	return true
end

local function fresh_seed(): number
	return math.random(1, 0x7fffffff)
end

local function run(built: string, seed: number): (number?, ...string)
	remove(workdir)
	shell(("cp -a %s %s"):format(quote(built), quote(workdir)))
	return candidate(workdir, "run", seed)
end

local function check(dir: string, seconds: number, seed: number, reference: string?): (Measure?, ...string)
	if not has_script(kit .. "/check") then
		return { kind = "seconds", value = seconds }
	end
	local dirs = { dir }
	if reference then
		table.insert(dirs, reference)
	end
	local wall, inert, args = table.clone(reads), { project, table.unpack(writes) }, {}
	table.insert(wall, kit)
	for _, path in dirs do
		table.insert(wall, path)
		table.insert(inert, path)
		table.insert(args, quote(path))
	end
	local quoted = table.concat(args, " ")
	shell(("find %s -type l -delete"):format(quoted))
	local result = host.sh(("cd %s && TMPDIR=%s %s %s"):format(quote(kit), quote(state .. "/tmp"),
		quote(kit .. "/check"), quoted), {
		timeout = config.timeout,
		env = { HX_JUDGE_SEED = seed },
		read = wall,
		write = { state .. "/tmp" },
		inert = inert,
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

local function measure(built: string): (Measure?, string?, number)
	local seed = fresh_seed()
	local seconds, why = run(built, seed)
	if not seconds then
		return nil, why, seed
	end
	local result, failed = check(workdir, seconds, seed)
	return result, failed, seed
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

local function unsteady(why: string?): never
	error("the champion failed, so the kit or the machine is not steady: " .. tostring(why), 0)
end

local function pair(built: string, champion: Champion, seed: number): (Measure?, Measure?, string?)
	shell("mkdir -p " .. quote(held))
	local order: { string } = if math.random() < 0.5 then { "candidate", "champion" } else { "champion", "candidate" }
	local seconds: { [string]: number } = {}
	for _, side in order do
		local took, why = run(if side == "candidate" then built else champion.built, seed)
		if not took then
			if side == "champion" then
				unsteady(why)
			end
			return nil, nil, why
		end
		seconds[side] = took
		shell(("mv %s %s/%s"):format(quote(workdir), quote(held), side))
	end
	local theirs, champion_why = check(held .. "/champion", seconds.champion, seed)
	if not theirs then
		unsteady(champion_why)
	end
	local mine, why = check(held .. "/candidate", seconds.candidate, seed, held .. "/champion")
	return mine, theirs, why
end

local function round(built: string, champion: Champion): (string?, Round?, string?, number?)
	local gains: { number }, mine: { number }, theirs: { number }, seeds: { number } = {}, {}, {}, {}
	local kind: string?
	for _ = 1, config.runs do
		local seed = fresh_seed()
		local a, b, why = pair(built, champion, seed)
		remove(held)
		if not a or not b then
			return nil, nil, why, seed
		end
		if a.kind ~= b.kind then
			return nil, nil, ("the check scored %s, so the two cannot be compared"):format(
				if a.kind == "score" then "your run and not the champion's" else "the champion's run and not yours"), seed
		elseif kind and a.kind ~= kind then
			return nil, nil, "the check scored the runs of some pairs and not of others", seed
		end
		kind = a.kind
		table.insert(gains, gain(a, b))
		table.insert(mine, a.value)
		table.insert(theirs, b.value)
		table.insert(seeds, seed)
	end
	local middle, ahead = median(gains), 0
	for _, g in gains do
		ahead += g > 0 and 1 or 0
	end
	local verdict = if middle > config.margin and ahead >= #gains - 1 then "better"
		elseif middle < -config.margin then "worse"
		else "same"
	return verdict, { gain = middle, kind = kind :: string, mine = mine, theirs = theirs, seeds = seeds }, nil, nil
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
		host.try(remove, previous.dir)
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
	local result: Measure?, seed: number?
	if ok then
		result, why, seed = measure(dir .. "/built")
	end
	if result then
		champion = { trial = 0, dir = dir, built = dir .. "/built", kind = result.kind, value = result.value }
		start_value = result
		say(("the starting point passes (%s); it is the champion"):format(show(result.kind, result.value)))
	else
		say("the starting point does not pass, so the first submission that does becomes the champion:\n"
			.. tostring(why))
	end
	record({ trial = 0, verdict = result and "start" or "start fails", why = why, value = result and result.value,
		seed = seed })
end

local function forbidden(to_tree: string): { string }
	local paths: { string } = {}
	if not config.allow and not config.deny then
		return paths
	end
	local changed = state .. "/changed"
	git(("diff --name-only --no-renames -z %s %s > %s"):format(start_tree, to_tree, quote(changed)))
	local raw, why = host.read(changed)
	shell("rm -f " .. quote(changed))
	if not raw then
		error("cannot read the changed paths: " .. tostring(why), 0)
	end
	for path in raw:gmatch("[^%z]+") do
		local allowed = not config.allow or matches_any(config.allow, path)
		if not allowed or (config.deny and matches_any(config.deny, path)) then
			table.insert(paths, path)
		end
	end
	return paths
end

local function judge(entry: Entry, dir: string, to_tree: string): (string, ...Measure)
	local paths = forbidden(to_tree)
	if #paths > 0 then
		local shown = math.min(#paths, 20)
		local why = "it changes paths the kit does not permit: " .. table.concat(paths, ", ", 1, shown)
			.. (if #paths > shown then (" and %d more"):format(#paths - shown) else "")
		entry.verdict, entry.why = "invalid", why
		return "invalid: " .. why .. ". Put them back, or delete them if they are new, ones git ignores too, and submit "
			.. "again."
	end
	local ok, why = build(dir)
	if not ok then
		entry.verdict, entry.why = "broken", why
		return "broken: the build failed, so nothing was measured.\n" .. tostring(why)
	end
	if not champion then
		local result: Measure?
		result, why, entry.seed = measure(dir .. "/built")
		if not result then
			entry.verdict, entry.why = "invalid", why
			return "invalid: nothing passes yet.\n" .. tostring(why)
		end
		entry.verdict, entry.value = "champion", result.value
		return "champion: this is the first version that passes, so it is the champion now, and later submissions "
			.. "are measured against it.", result
	end
	local verdict, screen, failed, seed = round(dir .. "/built", champion)
	if not screen then
		entry.verdict, entry.why, entry.seed = "invalid", failed, seed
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
	local confirmed, again, failed_again, seed_again = round(dir .. "/built", champion)
	if not again then
		entry.verdict, entry.why, entry.seed = "invalid", failed_again, seed_again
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
	host.try(unlock, held)
	host.try(host.sh, ("rm -rf %s %s %s %s/champion.patch.tmp"):format(quote(dir), quote(workdir), quote(held),
		quote(state)), own)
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
	host.sh(("cd %s && { rm -rf run pair stdout changed tmp git index index.lock start; find trials -mindepth 1 -maxdepth 1 -type d -exec rm -rf {} +; }")
		:format(quote(state)), own)
end

local function grouped<T>(items: { T }, key_of: (T) -> string): { { T } }
	local groups: { { T } }, by_key: { [string]: { T } } = {}, {}
	for _, item in items do
		local key = key_of(item)
		if not by_key[key] then
			by_key[key] = {}
			table.insert(groups, by_key[key])
		end
		table.insert(by_key[key], item)
	end
	return groups
end

type Topology = { core: (number) -> string, cache: (number) -> string?, speed: (number) -> number? }
type Plan = { judge: { number }, session: { number }, cache: "own" | "shared" | "unknown", mixed: boolean }

local function kinds_of(cores: { { number } }, speed: (number) -> number?): { { { number } } }
	local within_kind = 0.9
	local speeds: { [{ number }]: number }, steps: { number } = {}, {}
	for _, core in cores do
		local measured = speed(core[1])
		if not measured then
			return { cores }
		end
		speeds[core] = measured
		table.insert(steps, measured)
	end
	table.sort(steps, function(a: number, b: number): boolean
		return a > b
	end)
	local kind: { [number]: string } = {}
	for i, step in steps do
		kind[step] = if i > 1 and step >= steps[i - 1] * within_kind then kind[steps[i - 1]] else tostring(i)
	end
	local kinds = grouped(cores, function(core)
		return kind[speeds[core]]
	end)
	table.sort(kinds, function(a: { { number } }, b: { { number } }): boolean
		return speeds[a[1]] > speeds[b[1]]
	end)
	return kinds
end

local function plan(usable: { number }, topology: Topology, wanted: number): (Plan?, string?)
	local order = table.clone(usable)
	table.sort(order, function(a: number, b: number): boolean
		return a > b
	end)
	local cores = grouped(order, topology.core)
	local function take(pool: { { number } }): { number }?
		local judge: { number } = {}
		for _, core in pool do
			if #judge >= wanted then
				break
			end
			table.move(core, 1, #core, #judge + 1, judge)
		end
		return if #judge >= wanted and #judge < #usable then judge else nil
	end
	local kinds = kinds_of(cores, topology.speed)
	local judge: { number }?, mixed = nil, false
	for _, kind in kinds do
		judge = take(kind)
		if judge then
			break
		end
	end
	if not judge and #kinds > 1 then
		judge, mixed = take(cores), true
	end
	if not judge then
		return nil, ("kit.json: cpus is %d, but hx may use %d CPUs in %d cores here, and the session needs a core of "
			.. "its own"):format(wanted, #usable, #cores)
	end
	local function without(away: { number }): { number }
		local gone: { [number]: boolean } = {}
		for _, cpu in away do
			gone[cpu] = true
		end
		local rest: { number } = {}
		for _, cpu in usable do
			if not gone[cpu] then
				table.insert(rest, cpu)
			end
		end
		return rest
	end
	local cache_of: { [number]: string } = {}
	for _, cpu in usable do
		local cache = topology.cache(cpu)
		if not cache then
			return { judge = judge, session = without(judge), cache = "unknown", mixed = mixed }, nil
		end
		cache_of[cpu] = cache
	end
	local mine: { [string]: boolean } = {}
	for _, cpu in judge do
		mine[cache_of[cpu]] = true
	end
	local apart: { number } = {}
	for _, cpu in usable do
		if mine[cache_of[cpu]] then
			table.insert(apart, cpu)
		end
	end
	local session = without(apart)
	if #session > 0 then
		return { judge = judge, session = session, cache = "own", mixed = mixed }, nil
	end
	return { judge = judge, session = without(judge), cache = "shared", mixed = mixed }, nil
end

local function cpu_file(cpu: number, path: string): string?
	local text = host.read(("/sys/devices/system/cpu/cpu%d/%s"):format(cpu, path))
	return if text then (text:gsub("%s+$", "")) else nil
end

local topology: Topology = {
	core = function(cpu)
		return cpu_file(cpu, "topology/thread_siblings_list") or tostring(cpu)
	end,
	cache = function(cpu)
		for index = 0, 15 do
			local level = cpu_file(cpu, ("cache/index%d/level"):format(index))
			if not level then
				return nil
			elseif level == "3" then
				return cpu_file(cpu, ("cache/index%d/shared_cpu_list"):format(index))
			end
		end
		return nil
	end,
	speed = function(cpu)
		local text = cpu_file(cpu, "cpu_capacity") or cpu_file(cpu, "cpufreq/cpuinfo_max_freq")
		return if text then tonumber(text) else nil
	end,
}

local function reserve(wanted: number): ({ number }?, string?)
	local chosen, why = plan(host.cpus(), topology, wanted)
	if not chosen then
		return nil, why
	end
	host.cpus(chosen.judge)
	table.sort(chosen.judge)
	local cache = ({
		own = "with an L3 cache of its own",
		shared = "sharing the L3 cache",
		unknown = "which may share an L3 cache with the session's",
	})[chosen.cache]
	say(("the judge runs on CPUs %s%s, %s; the session has %s"):format(table.concat(chosen.judge, ","),
		if chosen.mixed then ", cores of more than one speed, since no one kind holds them with a core to spare" else "",
		cache, table.concat(chosen.session, ",")))
	return chosen.session, nil
end

local function main(): number
	local given, why = read_config()
	if not given then
		print(why)
		return 2
	end
	config = given
	local ready = "ready"
	if config.cpus then
		local session, problem = reserve(config.cpus)
		if not session then
			print(problem)
			return 2
		end
		ready ..= " " .. table.concat(session, " ")
	end
	local seconds, nanoseconds = host.wall_time()
	math.randomseed(bit32.band(bit32.bxor(math.random(0, 0x7fffffff), seconds % 0x100000000, nanoseconds), 0x7fffffff))
	local started, err = host.try(start)
	if not started then
		print((("cannot measure the starting point: " .. tostring(err)):gsub("\n", " ")))
		return 1
	end
	print(ready)
	while true do
		local read, line = host.try(host.input)
		if not read or not line then
			break
		end
		local request = json.decode(line)
		if type(request) == "table" and request.rules == true then
			print(json.encode({ allow = config.allow, deny = config.deny }))
			continue
		end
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
