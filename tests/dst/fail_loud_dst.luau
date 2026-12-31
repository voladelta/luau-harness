--!strict

local real_json = json

local M = {}

type Fails = (label: string, pattern: string, fn: () -> ...any) -> ()

local function check_data(data: any, null: any, fails: Fails)
	local rows = { { name = "a", size = "3" }, { name = "b", size = "x" } }
	for _, name in { "map", "group_by", "count_by", "sort_by", "unique", "stats" } do
		fails("data." .. name, ('data.%s: no row has the key "nmae"; row 1 has name, size'):format(name), function()
			return data[name](rows, "nmae")
		end)
	end
	fails("data.filter", 'no row has the key "nmae"', function()
		return data.filter(rows, { nmae = "a" })
	end)
	fails("data.stats text", 'row 2 holds "x", not a finite number', function()
		return data.stats(rows, "size")
	end)
	local stats = data.stats({ { n = 1 }, { n = null }, { n = "" }, { n = "3" }, {} }, "n")
	assert(stats.count == 2 and stats.sum == 4, "data.stats must skip missing values")
	assert(#data.map({}, "anything") == 0, "an empty list has no keys to check")
end

local function check_csv(csv: any, null: any, fails: Fails)
	fails("csv.parse option", 'csv.parse: unknown option "delim"', function()
		return csv.parse("a\n1\n", { delim = ";" })
	end)
	fails("csv.encode table", "a table cannot be a cell", function()
		return csv.encode({ { a = {} } })
	end)
	fails("csv.encode mixed", "row 2 must be a list", function()
		return csv.encode({ { 1, 2 }, { a = 1 } })
	end)
	fails("csv.encode keys", "row 2 has the key 1", function()
		return csv.encode({ { a = 1 }, { 1 } })
	end)
	fails("csv.encode header", 'no row has the column "b"', function()
		return csv.encode({ { a = 1 } }, { headers = { "a", "b" } })
	end)
	fails("csv.encode map header", "headers must be a boolean or a list", function()
		return csv.encode({ { a = 1 } }, { headers = { a = "a" } :: any })
	end)
	local text = csv.encode({ { a = null, b = 1 } })
	assert(text:find("a,b", 1, true) and text:find(",1", 1, true) and not text:find("userdata", 1, true),
		"json.null must be an empty cell: " .. text)
end

local function check_loop(sim: any, loop: any, fails: Fails)
	fails("agent option", 'agent: unknown option "modle"', function()
		return loop.agent("x", { modle = "m" })
	end)
	fails("search option", 'search.grep: unknown option "path"', function()
		return loop.ext("search").grep("x", { path = "." })
	end)
	fails("search.files", "could not open directory 'locked/': Permission denied", function()
		return loop.ext("search").files()
	end)
	fails("http option", 'http.request: unknown option "header"', function()
		return loop.ext("http").request("https://example.com", { header = {} })
	end)

	assert(sim.vfs.write("/sim/project/.hx/prompt.md", "rules", true))
	sim.vfs.deny_read(".hx/prompt.md", true)
	fails("prompt.md", "prompt.md: Permission denied", loop.system_prompt)
	sim.vfs.deny_read(".hx/prompt.md", false)

	assert(sim.vfs.write("/sim/project/.hx/ext/csv.luau", "return {}", true))
	sim.vfs.deny_read(".hx/ext/csv.luau", true)
	fails("project extension", "csv.luau: Permission denied", function()
		return loop.ext("csv")
	end)
	sim.vfs.deny_read(".hx/ext/csv.luau", false)
	sim.vfs.remove("/sim/project/.hx/ext/csv.luau")
end

local function check_spill(sim: any, loop: any)
	local write = sim.host.write
	sim.host.write = function(path: string, ...: any): (boolean?, string?)
		if path:find("hx-output-", 1, true) then
			return nil, path .. ": No space left on device"
		end
		return write(path, ...)
	end
	loop.output_limit = 512
	local text = loop.tools[1].run({ code = "return string.rep('row\\n', 1000)" })
	sim.host.write = write
	assert(text:find("the rest is lost, since it could not be saved", 1, true)
		and text:find("No space left on device", 1, true), "a failed spill must say so: " .. text)
end

local function check_providers(sim: any, sources: any, fails: Fails)
	local function load(name: string): any
		local chunk: (() -> any)?, err = sim.host.load(sources.extensions[name], "=hx/ext/" .. name)
		if not chunk then
			error(tostring(err), 0)
		end
		return chunk()
	end
	local call = load("_responses").call({ call_id = "c", name = "lua", arguments = '{"code": ' }, "test")
	assert(call.arguments == nil and type(call.arguments_error) == "string", "the parse error must be kept")

	local vertex = load("_provider_vertex")
	local chunk = { candidates = { { content = { role = "model", parts = { { text = "half" } } } } } }
	fails("vertex cut stream", "the stream ended without a finish reason", function()
		return vertex.reply(real_json.encode({ chunk }))
	end)
	local deepseek = load("_provider_deepseek")
	fails("deepseek refusal", "DeepSeek refused: no", function()
		return deepseek.parse({
			status = "completed",
			output = { { type = "message", content = { { type = "refusal", refusal = "no" } } } },
		})
	end)
	fails("deepseek item", "unsupported output item mystery", function()
		return deepseek.parse({ status = "completed", output = { { type = "mystery" } } })
	end)
end

local function check_board(sim: any, sources: any, loop: any, fails: Fails)
	local chunk: (() -> any)?, err = sim.host.load(sources.extensions._board, "=hx/ext/_board")
	if not chunk then
		error(tostring(err), 0)
	end
	local board = chunk()
	fails("board.bind option", 'board.bind: unknown option "fresher"', function()
		return board.bind(loop, { fresher = true })
	end)
	local api = board.bind(loop, {})
	fails("board.post option", 'board.post: unknown option "topics"', function()
		return api.post("hello", { topics = "a" })
	end)
end

function M.run(engine: any, sources: any, seed: number): number
	local checks = 0
	local function fails(label: string, pattern: string, fn: () -> ...any)
		checks += 1
		local ok, err = pcall(fn)
		if ok then
			error(("fail_loud_dst [%s]: succeeded, expected %q"):format(label, pattern), 0)
		end
		if not tostring(err):find(pattern, 1, true) then
			error(("fail_loud_dst [%s]: expected %q, got: %s"):format(label, pattern, tostring(err)), 0)
		end
	end
	local sim = engine.new({
		seed = seed,
		sources = sources,
		on_sh = function(_proc: any, command: any): { [string]: any }?
			if type(command) == "table" and table.find(command, "ls-files") then
				return {
					out = "a.txt\0",
					err = "warning: could not open directory 'locked/': Permission denied\n",
					code = 0,
				}
			end
			return nil
		end,
	})
	local ok, err = sim.run(function()
		local loop = sim.load_loop()
		check_data(loop.ext("data"), real_json.null, fails)
		check_csv(loop.ext("csv"), real_json.null, fails)
		check_providers(sim, sources, fails)
		check_board(sim, sources, loop, fails)
		check_loop(sim, loop, fails)
		check_spill(sim, loop)
		return true
	end)
	if not ok then
		error(tostring(err), 0)
	end
	return checks
end

return M
