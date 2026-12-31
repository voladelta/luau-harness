-- HTTP requests through curl, as data: request(url, {method?, headers?, body?, json?, timeout?}) -> {status, headers, body}; any status is returned, only a failed connection raises
--!strict

local M = {}

local check_options = ext("_options")
local OPTIONS = { method = "any", headers = "any", body = "any", json = "any", timeout = "any" }

local largest_body = 64 * 1024 * 1024
local too_large = "larger than 64 MiB"
local seq = 0
local stale: { string } = {}

type Options = {
	method: string?,
	headers: { [string]: string }?,
	body: string?,
	json: any,
	timeout: number?,
}

local function check(value: unknown, name: string, kind: string, required: boolean?)
	if (value ~= nil or required) and type(value) ~= kind then
		error(("http.request: %s must be a %s, not %s"):format(name, kind, type(value)), 0)
	end
end

local function temp_dir(): string
	local dir = host.env("TMPDIR")
	if not dir or dir == "" then
		return "/tmp"
	end
	local trimmed = dir:gsub("/+$", "")
	return if trimmed == "" then "/" else trimmed
end

local function without_path(err: string?, path: string): string
	local text = tostring(err)
	return if text:sub(1, #path + 2) == path .. ": " then text:sub(#path + 3) else text
end

local function read_response(path: string, skip: boolean?): (string?, string?)
	if skip or not host.stat(path) then
		return "", nil
	end
	return host.read(path)
end

local function last_block(text: string): (number, { [string]: string })
	local status: number, headers: { [string]: string } = 0, {}
	for line in (text .. "\n"):gmatch("([^\n]*)\n") do
		line = line:gsub("\r$", "")
		local code = line:match("^HTTP/[%d.]+ (%d%d%d)")
		if code then
			status, headers = tonumber(code) :: number, {}
		else
			local name, value = line:match("^([^:%s]+):%s*(.-)%s*$")
			if name and value then
				local key = name:lower()
				headers[key] = if headers[key] then headers[key] .. ", " .. value else value
			end
		end
	end
	return status, headers
end

local function is_token(text: string): boolean
	return text:match("^[0-9A-Za-z!#$%%&'*+%-.%^_`|~]+$") ~= nil
end

local function safe_url(url: string): string
	local clean = url:gsub("%c", ""):gsub("[?#].*$", "")
	local prefix = clean:match("^%a[%w+.-]*:/+") or clean:match("^/+") or ""
	return prefix .. (clean:sub(#prefix + 1):gsub("^[^/]*@", ""))
end

local function parse_request_options(options: Options?): (number, string?, string?, { [string]: string })
	check(options, "options", "table")
	check_options("http.request", options, OPTIONS)
	local opts: Options = options or {}
	check(opts.method, "method", "string")
	check(opts.headers, "headers", "table")
	check(opts.body, "body", "string")
	check(opts.timeout, "timeout", "number")
	if opts.body ~= nil and opts.json ~= nil then
		error("http.request: give body or json, not both", 0)
	end
	local timeout = opts.timeout or 60
	if not (timeout > 0 and timeout < math.huge) then
		error("http.request: timeout must be a positive finite number", 0)
	end
	local method = opts.method and opts.method:upper()
	if method ~= nil and not is_token(method) then
		error(("http.request: invalid method %q"):format(opts.method :: string), 0)
	end
	local body = if opts.json ~= nil then json.encode(opts.json) else opts.body
	local headers: { [string]: string } = table.clone(opts.headers or {})
	local has_content_type = false
	for name, value in headers do
		check(name, "header name", "string", true)
		check(value, ("header %q value"):format(name), "string", true)
		if not is_token(name) then
			error(("http.request: invalid header name %q"):format(name), 0)
		end
		if value:find("[\r\n]") or value:find("\0", 1, true) then
			error(("http.request: invalid header value for %q"):format(name), 0)
		end
		if name:lower() == "content-type" then
			has_content_type = true
		end
	end
	if opts.json ~= nil and not has_content_type then
		headers["Content-Type"] = "application/json"
	end
	return timeout, method, body, headers
end

local function build_curl_command(
	url: string,
	timeout: number,
	method: string?,
	body: string?,
	headers: { [string]: string },
	head_file: string,
	body_file: string
): { string }
	local command: { string } = {
		"curl",
		"-sS",
		"-g",
		"-L",
		"--proto",
		"=http,https",
		"--proto-redir",
		"=http,https",
		"--max-time",
		tostring(timeout),
		"--max-filesize",
		tostring(largest_body),
		"-D",
		head_file,
		"-o",
		body_file,
	}
	if method == "HEAD" then
		table.insert(command, "-I")
	elseif method then
		table.insert(command, "-X")
		table.insert(command, method)
	end
	for name, value in headers do
		table.insert(command, "-H")
		table.insert(command, if value == "" then name .. ";" else ("%s: %s"):format(name, value))
	end
	if body then
		table.insert(command, "--data-binary")
		table.insert(command, "@-")
	end
	table.insert(command, "--")
	table.insert(command, url)
	return command
end

function M.request(url: string, options: Options?): { status: number, headers: { [string]: string }, body: string }
	check(url, "url", "string", true)
	local timeout, method, body, headers = parse_request_options(options)
	local display = safe_url(url)
	if not host.quiet then
		host.log(("  http %s %s"):format(method or (if body ~= nil then "POST" else "GET"), display))
	end

	seq += 1
	local prefix = ("%s/hx-http-%d-%x"):format(temp_dir(), seq, math.random(0, 0x7fffffff))
	local head_file, body_file = prefix .. ".head", prefix .. ".body"
	table.insert(stale, head_file)
	table.insert(stale, body_file)
	local command = build_curl_command(url, timeout, method, body, headers, head_file, body_file)

	local ok, result, head, head_err, data, data_err = pcall(function()
		local ran = host.sh(command, { input = body, timeout = timeout + 10 })
		if ran.code == 0 then
			local h, herr = read_response(head_file)
			local d, derr = read_response(body_file, method == "HEAD")
			return ran, h, herr, d, derr
		end
		return ran, nil, nil, nil, nil
	end)
	local rm_cmd: { string | number } = { "rm", "-f", "--", table.unpack(stale) }
	local rm_ok, rm_result = pcall(host.sh, rm_cmd)
	if rm_ok and type(rm_result) == "table" and rm_result.code == 0 then
		stale = {}
	else
		host.log("  http: could not remove temporary files: "
			.. (if type(rm_result) == "table" then tostring(rm_result.out) else tostring(rm_result)))
	end
	if not ok then
		error(if display == url then result else "http.request " .. display .. ": request failed", 0)
	end
	if result.code == 63 then
		error(("http.request %s: the response body: %s"):format(display, too_large), 0)
	end
	if result.code ~= 0 then
		local detail = if display == url then (tostring(result.out or ""):gsub("%s+$", "")) else ""
		if detail == "" then
			detail = if result.timed_out
				then ("timed out after %g s"):format(timeout)
				elseif result.signal then ("killed by signal %d"):format(result.signal)
				else ("curl exited with status %s"):format(tostring(result.code))
		end
		error(("http.request %s: %s"):format(display, detail), 0)
	end
	if not head then
		error(("http.request %s: the response headers: %s"):format(display, without_path(head_err, head_file)), 0)
	end
	if not data then
		error(("http.request %s: the response body: %s"):format(display, without_path(data_err, body_file)), 0)
	end
	local status, response = last_block(head)
	if status == 0 then
		error(("http.request %s: missing HTTP status line in response headers"):format(display), 0)
	end
	return { status = status, headers = response, body = data }
end

return M
