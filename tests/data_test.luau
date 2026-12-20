local loop = assert(host.load(host.default_loop, "=loop"))()

local here = (debug.info(1, "s"):gsub("[^/]*$", ""))
local checks = assert(host.load(assert(host.read(here .. "check.luau")), "=" .. here .. "check.luau"))()
local check, raises = checks.check, checks.raises

local data = loop.ext("data")

local rows = {
	{ id = 1, region = "US", status = "paid", amount = 100 },
	{ id = 2, region = "EU", status = "paid", amount = 50 },
	{ id = 3, region = "US", status = "open", amount = 75 },
	{ id = 4, region = "US", status = "paid", amount = 25 },
}

local s = data.summary(rows, 2)
check("summary count", s.count, 4)
check("summary column count", #s.columns, 4)
check("summary sample length", #s.sample, 2)
local stext = tostring(s)
check("summary header line", stext:find("4 rows, 4 columns:", 1, true) ~= nil, true)
check("summary column info", stext:find("amount: number (4/4)", 1, true) ~= nil, true)
check("summary sample line", stext:find("sample (2):", 1, true) ~= nil, true)
check("summary empty", tostring(data.summary({})), "0 rows")
check("summary primitives", tostring(data.summary({ 10, 20 }, 1)), "2 items\nsample (1):\n  1: 10")
local pos = data.summary({ { "Alice", 30 }, { "Bob", "" } }, 1)
check("summary positional column count", #pos.columns, 2)
check("summary positional col 1", tostring(pos):find("[1]: string (2/2)", 1, true) ~= nil, true)
check("summary positional col 2", tostring(pos):find("[2]: number (1/2)", 1, true) ~= nil, true)
local mixed = data.summary({ { a = 1 }, { "x", 2 } }, 0)
check("summary mixed column count", #mixed.columns, 3)
check("summary mixed named col", tostring(mixed):find("a: number (1/2)", 1, true) ~= nil, true)
check("summary mixed positional col", tostring(mixed):find("[1]: string (1/2)", 1, true) ~= nil, true)
local with_null = data.summary({ { a = 1 }, { a = json.null } }, 0)
check("summary treats json.null as missing", with_null.columns[1].non_empty, 1)
check("summary clips long fields", tostring(data.summary({ { blob = string.rep("x", 500) } })):find("...", 1, true) ~= nil, true)
raises("summary negative n", "non-negative integer", data.summary, rows, -1)

local us_paid = data.filter(rows, { region = "US", status = "paid" })
check("filter by match table count", #us_paid, 2)
check("filter by match table ids", json.encode(data.map(us_paid, "id")), "[1,4]")

local big = data.filter(rows, function(r)
	return r.amount >= 75
end)
check("filter by predicate", json.encode(data.map(big, "id")), "[1,3]")

check("map pluck", json.encode(data.map(rows, "region")), '["US","EU","US","US"]')
check("map missing field stays dense json.null", json.encode(data.map({ { a = 1 }, {}, { a = 3 } }, "a")), "[1,null,3]")
check("map function returning nil stays dense json.null", json.encode(data.map({ 1, 2, 3 }, function(x)
	return if x == 2 then nil else x
end)), "[1,null,3]")
check("map positional pluck", json.encode(data.map({ { "a", 10 }, { "b" } }, 2)), "[10,null]")
check("sort_by treats json.null as missing", json.encode(data.sort_by({ json.null, 3, 1 })), "[1,3,null]")
check("stats ignores json.null", data.stats({ 10, json.null, 20 }).sum, 30)
local projected = data.map(rows, { "id", "amount" })
check("map project keys", projected[1].id, 1)
check("map project omits other keys", projected[1].region, nil)
check("map function", json.encode(data.map({ 1, 2, 3 }, function(x)
	return x * 10
end)), "[10,20,30]")

local total = data.reduce(rows, function(acc, r)
	return acc + r.amount
end, 0)
check("reduce sum", total, 250)

local nan = 0 / 0
local with_nan = { {k = 3}, {k = nan}, {k = 1}, {k = json.null}, {k = 2}, {} }
for _, desc in { false, true } do
	local sorted = data.sort_by(with_nan, "k", desc)
	check("NaN does not disrupt sort", sorted[1].k, if desc then 3 else 1)
	check("middle key", sorted[2].k, 2)
	check("last numeric key", sorted[3].k, if desc then 1 else 3)
	check("NaN sorts with missing keys in input order", sorted[4], with_nan[2])
	check("null stays after NaN", sorted[5], with_nan[4])
	check("nil stays last", sorted[6], with_nan[6])
end
check("unique combines NaN, null and nil", #data.unique(with_nan, "k"), 4)
check("unique retains first missing row", data.unique(with_nan, "k")[2], with_nan[2])
check("NaN counts skipped", data.count_by(with_nan, "k")[1], 1)
check("NaN groups skipped", data.group_by(with_nan, "k")[2][1], with_nan[5])

local by_region = data.group_by(rows, "region")
check("group_by US count", #by_region.US, 3)
check("group_by EU count", #by_region.EU, 1)

local counts = data.count_by(rows, "region")
check("count_by US", counts.US, 3)
check("count_by EU", counts.EU, 1)
local val_counts = data.count_by({ "a", "b", "a" })
check("count_by values", val_counts.a, 2)

local asc = data.sort_by(rows, "amount")
check("sort_by asc", json.encode(data.map(asc, "id")), "[4,2,3,1]")
check("sort_by does not mutate input", rows[1].id, 1)
local desc = data.sort_by(rows, "amount", true)
check("sort_by desc", json.encode(data.map(desc, "id")), "[1,3,2,4]")
local with_nil = data.sort_by({ { id = 1 }, { id = 2, v = 5 }, { id = 3, v = 1 } }, "v", true)
check("sort_by puts nil last even when desc", json.encode(data.map(with_nil, "id")), "[2,3,1]")
local sorted_mixed = data.sort_by({ { id = 1, v = "b" }, { id = 2, v = 10 }, { id = 3, v = "a" } }, "v")
check("sort_by handles mixed types without error", #sorted_mixed, 3)

check("unique values", json.encode(data.unique({ "a", "b", "a", "c", "b" })), '["a","b","c"]')
local uniq_reg = data.unique(rows, "region")
check("unique by key preserves first", json.encode(data.map(uniq_reg, "id")), "[1,2]")

local st = data.stats(rows, "amount")
check("stats count", st.count, 4)
check("stats sum", st.sum, 250)
check("stats min", st.min, 25)
check("stats max", st.max, 100)
check("stats mean", st.mean, 62.5)

local str_st = data.stats({ { v = "10" }, { v = "20.5" }, { v = "" }, { v = "bad" }, { v = "inf" } }, "v")
check("stats parses numeric strings and skips non-numeric", str_st.count, 2)
check("stats sum of strings", str_st.sum, 30.5)

local empty_st = data.stats({})
check("stats empty count", empty_st.count, 0)
check("stats empty mean", empty_st.mean, nil)

raises("filter bad pred", "function or table", data.filter, rows, 42)
raises("map bad fn", "function, string, number or table", data.map, rows, true)
raises("group_by nil key", "string or function", data.group_by, rows, nil)

host.write("items.json", '[{"id":1,"v":"a"}]')
local j1 = data.load("items.json")
check("load json", j1[1].v, "a")
check("load json caches by revision", data.load("items.json"), j1)
raises("loaded array is read-only", "readonly", table.insert, j1, {})
raises("loaded records are read-only", "readonly", function() j1[1].v = "oops" end)
check("later load keeps original value", data.load("items.json")[1].v, "a")
host.sleep(0.01)
host.write("items.json", '[{"id":1,"v":"b"}]')
local j2 = data.load("items.json")
check("load json reloads after write", j2[1].v, "b")
check("load json returns new table after write", j2 ~= j1, true)
host.sh({ "ln", "-sf", "items.json", "link.json" })
local jl1 = data.load("link.json")
check("load json through symlink", jl1[1].v, "b")
check("load json through symlink caches while target unchanged", data.load("link.json"), jl1)
host.sleep(0.01)
host.write("items.json", '[{"id":1,"v":"c"}]')
local jl2 = data.load("link.json")
check("load json through symlink reloads when target changes", jl2[1].v, "c")
check("load json through symlink returns new table after target write", jl2 ~= jl1, true)

host.write("events.jsonl", '{"n":1}\n\n{"n":2}\n')
local jl = data.load("events.jsonl")
check("load jsonl count", #jl, 2)
check("load jsonl second item", jl[2].n, 2)

host.write("t.csv", "a,b\n1,2\n")
check("load csv via data.load", data.load("t.csv")[1].b, "2")
host.write("t.tsv", "a\tb\n3\t4\n")
check("load tsv via data.load", data.load("t.tsv")[1].b, "4")

host.write("custom.txt", "x=10")
local custom_parser = function(s: string)
	return { raw = s }
end
local c1 = data.load("custom.txt", custom_parser)
check("load custom parser", c1.raw, "x=10")
check("load custom parser caches", data.load("custom.txt", custom_parser), c1)
raises("load unknown extension without parser", "unknown extension", data.load, "custom.txt")
raises("load missing file", "data.load:", data.load, "no_such_file.json")

local function rewrite(text: string)
	if text == "x=10" then
		assert(host.write("custom.txt", "x=20"))
	end
	return { raw = text }, "ignored"
end
local first, extra = data.load("custom.txt", rewrite)
check("changing parsers invalidates the cache", first ~= c1, true)
check("custom parser returns one result", extra, nil)
check("a result spanning two revisions stays uncached", table.isfrozen(first), false)
local current = data.load("custom.txt", rewrite)
check("reload after a mid-parse change", current.raw, "x=20")
check("stable revisions are cached again", data.load("custom.txt", rewrite), current)

local cyclic = data.load("custom.txt", function()
	local t = { nested = { {} } }
	t.self = t
	return t
end)
check("cyclic parser output stays connected", cyclic.self, cyclic)
check("deeply nested parser output is frozen", table.isfrozen(cyclic.nested[1]), true)

checks.done("data")
