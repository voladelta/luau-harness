-- find files and text in the project as data, with no shell quoting: files(glob?, dir?) -> {path}, what git lists (tracked, or new and not ignored), or every file outside a git repository; grep(pattern, {dir?, glob?, fixed?, ignore_case?, limit?}) -> {{path, line, text}}, a regex search that skips what .gitignore names and prints as path:line: text; .unreadable lists files it could not read
--!strict

local M = {}

M.limit = 1000
M.text_limit = 500
M.seconds = 60
M.ripgrep = nil :: boolean?

export type Match = { path: string, line: number, text: string }

type Options = {
	dir: string?,
	glob: string?,
	fixed: boolean?,
	ignore_case: boolean?,
	limit: number?,
}

local check = ext("_check")
local check_options = ext("_options")
local GREP_OPTIONS = { dir = "any", glob = "any", fixed = "any", ignore_case = "any", limit = "any" }
local detected_ripgrep: boolean? = nil

local function prefix_of(dir: string?): string
	if not dir or dir == "" then
		return ""
	end
	local trimmed = dir:gsub("/+$", "")
	if trimmed == "." then
		return ""
	end
	return if trimmed == "" then "/" else trimmed .. "/"
end

local function ensure_dir(fname: string, dir: string?)
	if not dir or prefix_of(dir) == "" then
		return
	end
	local clean = dir:gsub("/+$", "")
	if clean == "" then
		clean = "/"
	end
	local info, err = host.stat(clean)
	if not info then
		error(("search.%s: %s"):format(fname, tostring(err)), 0)
	end
	if info.type == "link" then
		local target, target_err = host.stat(clean .. "/.")
		if not target then
			error(("search.%s: %s"):format(fname, (tostring(target_err):gsub("/%.: ", ": "))), 0)
		end
		info = target
	end
	if info.type ~= "dir" then
		error(("search.%s: %s is not a directory"):format(fname, dir), 0)
	end
end

local function is_not_git_repo(result: { code: number, err: string }): boolean
	return result.code == 127
		or (result.code == 128 and result.err:find("not a git repository", 1, true) ~= nil)
end

local function listed(args: { string }, dir: string?, allow_not_repo: boolean): { string }?
	local result = host.sh(args, { split = true, cwd = dir, timeout = M.seconds, env = { LC_ALL = "C" } })
	if result.timed_out then
		error(("search.files: git ls-files timed out after %d s"):format(M.seconds), 0)
	end
	if result.signal then
		error(("search.files: git ls-files killed by signal %s"):format(tostring(result.signal)), 0)
	end
	if result.omitted then
		error("search.files: shell output was clipped; narrow dir or glob", 0)
	end
	if result.code ~= 0 then
		if allow_not_repo and is_not_git_repo(result) then
			return nil
		end
		local detail = result.err:gsub("%s+$", "")
		if detail == "" then
			detail = "exit " .. tostring(result.code)
		end
		error("search.files: git ls-files failed: " .. detail, 0)
	end
	local unopened = result.err:match("could not open directory [^\n]+")
	if unopened then
		error("search.files: git " .. unopened, 0)
	end
	local paths = {}
	for _, path in result.out:split("\0") do
		if path ~= "" then
			table.insert(paths, path)
		end
	end
	return paths
end

local function note(text: string)
	if not host.quiet then
		host.log((text:sub(1, 100):gsub("\n", " ")))
	end
end

local function find_files(glob: string?, dir: string?): { string }
	local prefix = prefix_of(dir)
	local where = if prefix == "" then nil else prefix
	local git_glob = if glob and not glob:find("/", 1, true) then "**/" .. glob else glob
	local spec = if git_glob then { "--", ":(glob)" .. git_glob } else {}
	local list = { "git", "ls-files", "-z", "--cached", "--others", "--exclude-standard" }
	local gone = { "git", "ls-files", "-z", "--deleted" }
	table.move(spec, 1, #spec, #list + 1, list)
	table.move(spec, 1, #spec, #gone + 1, gone)
	local found = listed(list, where, true)
	local out = {}
	if found then
		local seen = {}
		local deleted = listed(gone, where, false) :: { string }
		for _, path in deleted do
			seen[path] = true
		end
		for _, path in found do
			if not seen[path] then
				seen[path] = true
				table.insert(out, prefix .. path)
			end
		end
	else
		local walked, walk_err = host.walk(where or ".", { glob = glob })
		if not walked then
			error("search.files: " .. tostring(walk_err), 0)
		end
		for _, path in walked do
			if path:sub(-1) ~= "/" then
				table.insert(out, prefix .. path)
			end
		end
	end
	table.sort(out)
	return out
end

function M.files(glob: string?, dir: string?): { string }
	check("search.files", glob, 1, "glob", "string", true)
	check("search.files", dir, 2, "dir", "string", true)
	ensure_dir("files", dir)
	local parts = { "  files" }
	if glob and glob ~= "" then
		table.insert(parts, glob)
	end
	if dir and dir ~= "" and dir ~= "." then
		table.insert(parts, dir)
	end
	note(table.concat(parts, " "))
	return find_files(glob, dir)
end

local shown = {
	__tostring = function(matches: any): string
		local lines = {}
		for _, match in ipairs(matches) do
			table.insert(lines, ("%s:%d: %s"):format(match.path, match.line, match.text))
		end
		if #lines == 0 then
			table.insert(lines, "[no match]")
		elseif matches.more then
			table.insert(lines, ("[more than these %d match; narrow the pattern, dir or glob, or raise limit]"):format(#lines))
		end
		local unreadable: { string }? = matches.unreadable
		if unreadable then
			local named = table.concat(unreadable, ", ", 1, math.min(#unreadable, 5))
			local rest = if #unreadable > 5 then (" and %d more"):format(#unreadable - 5) else ""
			table.insert(lines, ("[could not read %d file%s: %s%s]"):format(#unreadable, if #unreadable == 1 then "" else "s",
				named, rest))
		end
		return table.concat(lines, "\n")
	end,
}

local preview_matches = [[
count=$1 width=$2
shift 2
{ printf "hx\0awk\0"; "$@"; } | LC_ALL=C awk -v count="$count" -v width="$width" '
	BEGIN { RS = "\0" }
	NR == 1 { if ($0 != "hx") exit; next }
	NR == 2 { if ($0 != "awk") exit; split_on_nul = 1; next }
	NR == 3 { path = $0; next }
	{
		nl = index($0, "\n")
		colon = index($0, ":")
		if (colon > 1 && colon < nl && substr($0, 1, colon - 1) ~ /^[0-9]+$/) {
			last = nl - 1
			if (substr($0, last, 1) == "\r") --last
			cut = colon + width
			suffix = last > cut ? " ..." : ""
			printf "%s%c%s%s\n", path, 0, substr($0, 1, last > cut ? cut : last), suffix
			if (++shown == count) exit
		}
		path = substr($0, nl + 1)
	}
	END {
		if (!split_on_nul) {
			print "awk must support NUL record separators" > "/dev/stderr"
			exit 1
		}
	}
'
status=("${PIPESTATUS[@]}")
if ((status[1] != 0)); then exit 250; fi
exit "${status[0]}"
]]

local function is_sigpipe_noise(line: string): boolean
	return line:find("terminated by signal 13", 1, true) ~= nil
		or line:find("Broken pipe", 1, true) ~= nil
end

local function collect_check_status(
	result: { code: number, signal: number? },
	more: boolean,
	unreadable: { string },
	problems: { string },
	allow_xargs_no_match: boolean
)
	if more then
		local real_problems = {}
		for _, line in problems do
			if not is_sigpipe_noise(line) then
				table.insert(real_problems, line)
			end
		end
		if #real_problems > 0 then
			error("search.grep: " .. table.concat(real_problems, "\n"), 0)
		end
		return
	end
	if result.signal then
		error(("search.grep: killed by signal %s"):format(tostring(result.signal)), 0)
	end
	if #problems > 0 then
		error("search.grep: " .. table.concat(problems, "\n"), 0)
	end
	local ok_code = result.code == 0
		or result.code == 1
		or (result.code == 2 and #unreadable > 0)
		or (allow_xargs_no_match and result.code == 123)
	if not ok_code then
		error(("search.grep: exited with status %s"):format(tostring(result.code)), 0)
	end
end

local function collect(
	args: { string },
	limit: number,
	unreadable_in: (line: string) -> (string?, boolean?),
	input: string?,
	allow_xargs_no_match: boolean?
): { Match }
	local command = { "bash", "-c", preview_matches, "search.grep", tostring(limit + 1), tostring(M.text_limit) }
	table.move(args, 1, #args, #command + 1, command)
	local result = host.sh(command, { split = true, input = input, timeout = M.seconds })
	if result.timed_out then
		error(("search.grep: no answer in %d s; narrow dir or glob"):format(M.seconds), 0)
	end
	if result.omitted then
		error("search.grep: shell output was clipped; narrow dir or glob, or lower limit", 0)
	end
	if result.err_omitted then
		error("search.grep: stderr was clipped; narrow dir or glob", 0)
	end
	local matches: any = {}
	local at = 1
	while at <= #result.out do
		local separator = result.out:find("\0", at, true)
		local colon = if separator then result.out:find(":", separator + 1, true) else nil
		local stop = if colon then result.out:find("\n", colon + 1, true) else nil
		if not separator or not colon or not stop then
			error("search.grep: malformed match record from grep pipeline", 0)
		end
		if #matches == limit then
			matches.more = true
			break
		end
		local line_num = tonumber(result.out:sub(separator + 1, colon - 1))
		if not line_num then
			error("search.grep: malformed line number from grep pipeline", 0)
		end
		table.insert(matches, {
			path = (result.out:sub(at, separator - 1):gsub("^%./", "")),
			line = line_num,
			text = result.out:sub(colon + 1, stop - 1),
		})
		at = stop + 1
	end
	if result.code == 250 then
		error("search.grep: " .. result.err:gsub("%s+$", ""), 0)
	end
	local unreadable, problems = {}, {}
	for _, line in result.err:split("\n") do
		local path, ignore = unreadable_in(line)
		if path then
			table.insert(unreadable, (path:gsub("^%./", "")))
		elseif not ignore and line:find("%S") then
			table.insert(problems, line)
		end
	end
	collect_check_status(result, matches.more == true, unreadable, problems, allow_xargs_no_match == true)
	if #unreadable > 0 then
		table.sort(unreadable)
		matches.unreadable = unreadable
	end
	return matches
end

local function rg_os_error_path(candidate: string): string?
	local first, repeated = candidate:match("^(.+): IO error for operation on (.+): [^:]+ %(os error %d+%)$")
	if first and first == repeated then
		return first
	end
	return candidate:match("^(.+): [^:]+ %(os error %d+%)$")
end

local function within_target(path: string, target: string): boolean
	if target:sub(1, 1) ~= "/" then
		return path:sub(1, 1) ~= "/"
	end
	local bare = target:gsub("/+$", "")
	if bare == "" then
		return path:sub(1, 1) == "/"
	end
	return path == bare or path:sub(1, #bare + 1) == bare .. "/"
end

local function target_of(dir: string?): string
	if not dir or prefix_of(dir) == "" then
		return "./"
	end
	local trimmed = dir:gsub("/+$", "")
	return if trimmed == "" then "/" else trimmed
end

local function with_ripgrep(pattern: string, options: Options, limit: number): { Match }
	local args = { "rg", "--no-config", "--line-number", "--with-filename", "--null", "--no-heading", "--color", "never",
		"--hidden", "--glob", "!.git", "--sort", "path" }
	if options.fixed then
		table.insert(args, "--fixed-strings")
	end
	if options.ignore_case then
		table.insert(args, "--ignore-case")
	end
	if options.glob then
		table.insert(args, "--glob")
		table.insert(args, options.glob)
	end
	table.insert(args, "--regexp")
	table.insert(args, pattern)
	table.insert(args, "--")
	local target = target_of(options.dir)
	table.insert(args, target)
	local in_os_error = false
	return collect(args, limit, function(line: string): (string?, boolean?)
		local body = line:match("^rg: (.+)$")
		local candidate = body or (if in_os_error then line else nil)
		local path = if candidate then rg_os_error_path(candidate) else nil
		in_os_error = path ~= nil
		if not path then
			return nil, nil
		end
		if not within_target(path, target) then
			return nil, true
		end
		return path, nil
	end)
end

local function with_grep(pattern: string, options: Options, limit: number): { Match }
	local paths = find_files(options.glob, options.dir)
	if #paths == 0 then
		return {}
	end
	local listed_paths = {}
	for _, path in paths do
		listed_paths[path] = true
	end
	local args = { "env", "LC_ALL=C", "xargs", "-0", "grep", "-nHIZ", "-d", "skip", if options.fixed then "-F" else "-E" }
	if options.ignore_case then
		table.insert(args, "-i")
	end
	table.insert(args, "-e")
	table.insert(args, pattern)
	table.insert(args, "--")
	return collect(args, limit, function(line: string): (string?, boolean?)
		local path = line:match("^grep: (.+): [^:]+$")
		return if path and listed_paths[path] then path else nil, nil
	end, table.concat(paths, "\0"), true)
end

function M.grep(pattern: string, options: Options?): { Match }
	check("search.grep", pattern, 1, "pattern", "string")
	check("search.grep", options, 2, "options", "table", true)
	check_options("search.grep", options, GREP_OPTIONS)
	local chosen: Options = options or {}
	check("search.grep", chosen.dir, 2, "options.dir", "string", true)
	check("search.grep", chosen.glob, 2, "options.glob", "string", true)
	check("search.grep", chosen.fixed, 2, "options.fixed", "boolean", true)
	check("search.grep", chosen.ignore_case, 2, "options.ignore_case", "boolean", true)
	check("search.grep", chosen.limit, 2, "options.limit", "number", true)
	ensure_dir("grep", chosen.dir)
	if pattern == "" then
		error("search.grep: argument 1 (pattern) is empty", 0)
	end
	local limit = chosen.limit or M.limit
	if limit < 0 or limit >= math.huge or limit % 1 ~= 0 then
		error("search.grep: limit must be a nonnegative whole number", 0)
	end
	local label = "  grep " .. pattern
	if chosen.dir and chosen.dir ~= "" and chosen.dir ~= "." then
		label ..= " " .. chosen.dir
	end
	note(label)
	local ripgrep = M.ripgrep
	if ripgrep == nil then
		if detected_ripgrep == nil then
			detected_ripgrep = host.sh("command -v rg", { timeout = 10 }).code == 0
		end
		ripgrep = detected_ripgrep
	end
	local matches = if ripgrep then with_ripgrep(pattern, chosen, limit) else with_grep(pattern, chosen, limit)
	return setmetatable(matches, shown) :: any
end

return M
