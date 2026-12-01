local loop = assert(host.load(host.default_loop, "=loop"))()

local here = (debug.info(1, "s"):gsub("[^/]*$", ""))
local checks = assert(host.load(assert(host.read(here .. "check.luau")), "=" .. here .. "check.luau"))()
local check, raises = checks.check, checks.raises

local csv = loop.ext("csv")

local rows, headers = csv.parse("name,age,city\nAlice,30,NYC\nBob,25,LA\n")
check("headers returned", json.encode(headers), '["name","age","city"]')
check("row count", #rows, 2)
check("first row name", rows[1].name, "Alice")
check("first row age stays string by default", rows[1].age, "30")
check("second row city", rows[2].city, "LA")

local num_rows = csv.parse("id,amount,hex,empty\n001,12.5,0x10,\n2,-3,inf,nan\n", { numbers = true })
check("numbers coerces integers", num_rows[1].id, 1)
check("numbers coerces floats", num_rows[1].amount, 12.5)
check("numbers ignores hex", num_rows[1].hex, "0x10")
check("numbers keeps empty string", num_rows[1].empty, "")
check("numbers coerces negative", num_rows[2].amount, -3)
check("numbers ignores inf", num_rows[2].hex, "inf")
check("numbers ignores nan", num_rows[2].empty, "nan")

local quoted = csv.parse('a,b,c\n"hello, world","say ""hi""","line1\nline2"\n')
check("quoted comma", quoted[1].a, "hello, world")
check("escaped quote", quoted[1].b, 'say "hi"')
check("multiline quoted field", quoted[1].c, "line1\nline2")

local crlf = csv.parse("\239\187\191k,v\r\n1,a\r\n2,b\r\n")
check("strips UTF-8 BOM from first header", crlf[1].k, "1")
check("handles CRLF", crlf[2].v, "b")

local tsv = csv.parse("x\ty\n1\t2\n", { delimiter = "\t", numbers = true })
check("custom delimiter", tsv[1].y, 2)

local raw = csv.parse("a,b,\n1,2\n", { headers = false })
check("no headers row 1 trailing empty", json.encode(raw[1]), '["a","b",""]')
check("no headers row 2", json.encode(raw[2]), '["1","2"]')

local short = csv.parse("a,b,c\n1\n")
check("missing trailing cells become empty string", short[1].b, "")
check("missing trailing cells become empty string c", short[1].c, "")

local empty_rows, empty_headers = csv.parse("")
check("empty text rows", #empty_rows, 0)
check("empty text headers", #empty_headers, 0)
check("empty text without headers", #csv.parse("", { headers = false }), 0)

raises("unclosed quote", "unclosed quote", csv.parse, 'a,b\n"oops')
raises("garbage after closing quote", "unexpected character after closing quote", csv.parse, 'a\n"x"y')
raises("duplicate headers", "duplicate header", csv.parse, "a,b,a\n1,2,3\n")
raises("wide row exceeds headers", "has 3 fields, expected at most 2", csv.parse, "a,b\n1,2,3\n")
raises("bad delimiter", "single byte", csv.parse, "a,b", { delimiter = "::" })
raises("non-string input", "argument 1 (text) must be a string", csv.parse, 123)

local encoded = csv.encode({
	{ name = "Alice", note = 'hi, "world"' },
	{ name = "Bob", note = "line1\nline2" },
}, { headers = { "name", "note" } })
check("encode quotes special chars", encoded, 'name,note\nAlice,"hi, ""world"""\nBob,"line1\nline2"\n')
check("encode quotes single empty column cell", csv.encode({ { a = "" } }), 'a\n""\n')
check("roundtrip single empty column cell", csv.parse(csv.encode({ { a = "" } }))[1].a, "")

local roundtrip = csv.parse(encoded)
check("roundtrip row 1", roundtrip[1].note, 'hi, "world"')
check("roundtrip row 2", roundtrip[2].note, "line1\nline2")

check("encode sorts keys when headers omitted", csv.encode({ { b = 2, a = 1 } }), "a,b\n1,2\n")
check("encode omits header when headers=false", csv.encode({ { b = 2, a = 1 } }, { headers = false }), "1,2\n")
check("encode sequences", csv.encode({ { "a", "b" }, { 1, 2 } }), "a,b\n1,2\n")
check("encode sequences with headers", csv.encode({ { 1, 2 } }, { headers = { "x", "y" } }), "x,y\n1,2\n")
check("encode empty", csv.encode({}), "")
check("encode empty with headers", csv.encode({}, { headers = { "x", "y" } }), "x,y\n")
raises("encode non-table", "argument 1 (rows) must be a table", csv.encode, "x")

host.write("sample.csv", "k,v\n1,a\n")
local loaded1, h1 = csv.load("sample.csv", { numbers = true })
check("load parses file", loaded1[1].k, 1)
check("load returns headers", json.encode(h1), '["k","v"]')
local loaded2 = csv.load("sample.csv", { numbers = true })
check("load returns cached table while unchanged", loaded2, loaded1)
host.sleep(0.01)
host.write("sample.csv", "k,v\n2,b\n")
local loaded3 = csv.load("sample.csv", { numbers = true })
check("load invalidates cache after write", loaded3[1].k, 2)
check("load returns new table after write", loaded3 ~= loaded1, true)
host.sh({ "ln", "-sf", "sample.csv", "link.csv" })
local link1 = csv.load("link.csv", { numbers = true })
check("load through symlink", link1[1].k, 2)
check("load through symlink caches while target unchanged", csv.load("link.csv", { numbers = true }), link1)
host.sleep(0.01)
host.write("sample.csv", "k,v\n3,c\n")
local link2 = csv.load("link.csv", { numbers = true })
check("load through symlink invalidates when target changes", link2[1].k, 3)
check("load through symlink returns new table after target write", link2 ~= link1, true)
raises("load missing file", "csv.load:", csv.load, "missing.csv")

checks.done("csv")
