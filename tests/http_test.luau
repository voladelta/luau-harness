local loop = assert(host.load(host.default_loop, "=loop"))()
local dir = host.env("TMPDIR") .. "/"

local here = (debug.info(1, "s"):gsub("[^/]*$", ""))
local checks = assert(host.load(assert(host.read(here .. "check.luau")), "=" .. here .. "check.luau"))()
local check, has, raises = checks.check, checks.has, checks.raises

local http = loop.ext("http")

host.write(dir .. "server.py", [==[
import http.server, sys, time

class Handler(http.server.BaseHTTPRequestHandler):
    def reply(self, status, body, headers=()):
        self.send_response(status)
        for name, value in headers:
            self.send_header(name, value)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def do_GET(self):
        if self.path == "/ok":
            self.reply(200, b"hello", [("X-Twice", "a"), ("X-Twice", "b")])
        elif self.path == "/empty":
            self.send_response(204)
            self.end_headers()
        elif self.path == "/huge":
            self.send_response(200)
            self.send_header("Content-Length", str(65 * 1024 * 1024))
            self.end_headers()
            time.sleep(5)
        elif self.path == "/huge-stream":
            self.send_response(200)
            self.end_headers()
            chunk = b"x" * (1024 * 1024)
            try:
                for _ in range(65):
                    self.wfile.write(chunk)
            except (BrokenPipeError, ConnectionResetError):
                pass
        elif self.path == "/moved":
            self.reply(302, b"", [("Location", "/ok")])
        elif self.path == "/redirect-ftp":
            self.reply(302, b"", [("Location", "ftp://127.0.0.1:1/x")])
        elif self.path == "/redirect-file":
            self.reply(302, b"", [("Location", "file:///etc/passwd")])
        elif self.path == "/headers":
            present = "1" if "X-Empty" in self.headers else "0"
            value = self.headers.get("X-Empty", "")
            keep = self.headers.get("X-Keep", "")
            self.reply(200, f"{present}:{value}:{keep}".encode())
        elif self.path.startswith("/query?"):
            self.reply(200, self.path.encode())
        elif self.path == "/slow":
            time.sleep(1)
            self.reply(200, b"late")
        else:
            self.reply(404, b"no such page")

    def do_POST(self):
        body = self.rfile.read(int(self.headers["Content-Length"]))
        self.reply(201, self.command.encode() + b" " + self.headers["Content-Type"].encode() + b" " + body)

    do_PUT = do_POST

    def do_HEAD(self):
        self.send_response(204)
        self.send_header("X-Head", "yes")
        self.end_headers()

    def log_message(self, *args):
        pass

server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Handler)
open(sys.argv[1], "w").write(str(server.server_port))
server.serve_forever()
]==])

host.spawn(function()
	host.sh({ "python3", dir .. "server.py", dir .. "port" }, { timeout = 60 })
	return ""
end)
local port
for _ = 1, 100 do
	port = host.read(dir .. "port")
	if port and port ~= "" then
		break
	end
	host.sleep(0.05)
end
local base = "http://127.0.0.1:" .. port

local ok = http.request(base .. "/ok")
check("a GET's status", ok.status, 200)
check("its body", ok.body, "hello")
check("a header named twice is joined", ok.headers["x-twice"], "a, b")
check("names are lower case", ok.headers["content-length"], "5")
check("no hx-http temp files after success", #host.walk(dir, { glob = "hx-http-*" }), 0)

local empty_hdr = http.request(base .. "/headers", { headers = { ["X-Empty"] = "", ["X-Keep"] = "ok" } })
check("an empty header value still reaches the server", empty_hdr.body, "1::ok")

local bracket_url = http.request(base .. "/query?filter[a]=1&set={x,y}")
check("url with brackets and braces is not globbed by curl", bracket_url.body, "/query?filter[a]=1&set={x,y}")

local moved = http.request(base .. "/moved")
check("a redirect is followed", moved.status, 200)
check("to its body", moved.body, "hello")

local missing = http.request(base .. "/missing")
check("an error status is returned, not raised", missing.status, 404)
check("with the body it came with", missing.body, "no such page")

local posted = http.request(base .. "/echo", { json = { a = 1 } })
check("json is posted as JSON", posted.body, 'POST application/json {"a":1}')
check("and its status", posted.status, 201)

local custom_ct = http.request(base .. "/echo", {
	json = { a = 1 },
	headers = { ["content-Type"] = "application/merge-patch+json" },
})
check("mixed-case Content-Type is kept for json requests", custom_ct.body, 'POST application/merge-patch+json {"a":1}')

local put = http.request(base .. "/echo", { method = "PUT", body = "it's \"raw\"\n", headers = { ["Content-Type"] = "text/plain" } })
check("a body goes as it is, with the headers given", put.body, "PUT text/plain it's \"raw\"\n")

local head = http.request(base .. "/ok", { method = "head", timeout = 5 })
check("a HEAD request ends without a body", head.status, 204)
check("with its headers", head.headers["x-head"], "yes")
check("and no body", head.body, "")

local empty = http.request(base .. "/empty")
check("a 204 GET ends without a body", empty.status, 204)
check("and empty body is string", empty.body, "")

local _, huge_err = pcall(http.request, base .. "/huge", { timeout = 3 })
check("a body declared over 64 MiB raises before it arrives", huge_err,
	"http.request " .. base .. "/huge: the response body: larger than 64 MiB")
local private = "http://user:pass@127.0.0.1:" .. port .. "/huge#secret"
local _, private_err = pcall(http.request, private)
check("a size error omits credentials and fragments", private_err, huge_err)
local _, stream_err = pcall(http.request, base .. "/huge-stream")
check("a body that grows past 64 MiB raises", stream_err,
	"http.request " .. base .. "/huge-stream: the response body: larger than 64 MiB")

local _, err = pcall(http.request, "http://127.0.0.1:1/")
has("a failed connection raises", err, "http.request http://127.0.0.1:1/: curl:")
local real_sh = host.sh
local target = "user:pass@example.test/path?token=secret"
local sent
host.sh = function(command: any, options: any): any
	if command[1] == "curl" then
		sent = command[#command]
		return { code = 3, out = "curl: (3) invalid URL " .. sent }
	end
	return real_sh(command, options)
end
local _, echoed = pcall(http.request, target)
host.sh = real_sh
check("curl receives the original URL", sent, target)
check("curl diagnostics cannot repeat a private URL", echoed, "http.request example.test/path: curl exited with status 3")

local _, slow_err = pcall(http.request, base .. "/slow", { timeout = 0.2 })
has("a request past its timeout raises what curl says", slow_err, "http.request " .. base .. "/slow: curl: (28)")
host.sh(("(for _ in $(seq 50); do pkill -KILL -f '[c]url .*%s/slow' && break; sleep 0.1; done) >/dev/null 2>&1 &"):format(base))
local _, killed_err = pcall(http.request, base .. "/slow", { timeout = 5 })
check("a curl that dies without a word is still explained", killed_err,
	"http.request " .. base .. "/slow: killed by signal 9")
raises("body and json both", "give body or json, not both", http.request, base, { body = "x", json = {} })
raises("a url that is not text", "http.request: url must be a string, not nil", http.request)
raises("redirect to ftp is rejected", "curl: (1)", http.request, base .. "/redirect-ftp")
raises("redirect to file is rejected", "curl: (1)", http.request, base .. "/redirect-file")
raises("direct file scheme is rejected", "curl: (1)", http.request, "file:///etc/passwd")
raises("empty header name", "invalid header name", http.request, base .. "/ok", { headers = { [""] = "x" } })
raises("colon in header name", "invalid header name", http.request, base .. "/ok", { headers = { ["X-Bad: 1"] = "x" } })
raises("CR in header name", "invalid header name", http.request, base .. "/ok", { headers = { ["X-Bad\r"] = "x" } })
raises("LF in header name", "invalid header name", http.request, base .. "/ok", { headers = { ["X-Bad\n"] = "x" } })
raises("CRLF in header name", "invalid header name", http.request, base .. "/ok", { headers = { ["X-Bad\r\nEvil"] = "x" } })
raises("control char in header name", "invalid header name", http.request, base .. "/ok", { headers = { ["X-Bad\1"] = "x" } })
raises("CR in header value", "invalid header value", http.request, base .. "/ok", { headers = { ["X-Bad"] = "a\rb" } })
raises("LF in header value", "invalid header value", http.request, base .. "/ok", { headers = { ["X-Bad"] = "a\nb" } })
raises("CRLF injection in header value", "invalid header value", http.request, base .. "/ok", { headers = { ["X-Bad"] = "a\r\nEvil: 1" } })
raises("NUL in header value", "invalid header value", http.request, base .. "/ok", { headers = { ["X-Bad"] = "a\0b" } })
raises("space in header name", "invalid header name", http.request, base .. "/ok", { headers = { ["X Bad"] = "x" } })
raises("trailing space in empty header name", "invalid header name", http.request, base .. "/ok", { headers = { ["X-Empty "] = "" } })
raises("semicolon in header name", "invalid header name", http.request, base .. "/ok", { headers = { ["X-Bad;"] = "x" } })
raises("empty method", "invalid method", http.request, base .. "/ok", { method = "" })
raises("CRLF in method", "invalid method", http.request, base .. "/ok", { method = "GET\r\nX-Evil: 1" })
raises("space in method", "invalid method", http.request, base .. "/ok", { method = "GET /evil" })
raises("zero timeout", "timeout must be a positive finite number", http.request, base .. "/ok", { timeout = 0 })
raises("negative timeout", "timeout must be a positive finite number", http.request, base .. "/ok", { timeout = -1 })
raises("nan timeout", "timeout must be a positive finite number", http.request, base .. "/ok", { timeout = 0 / 0 })
raises("infinite timeout", "timeout must be a positive finite number", http.request, base .. "/ok", { timeout = math.huge })
local timed_ok, timed_err = host.timed(0.1, http.request, base .. "/slow", { timeout = 5 })
check("a host.timed deadline stops the request", timed_ok, false)
check("with timeout", timed_err, "timeout")
local logged_http = {}
local real_log, was_quiet = host.log, host.quiet
host.quiet = false
host.log = function(line)
	table.insert(logged_http, line)
end
check("a later request cleans up any temp files left by a timed-out one", http.request(base .. "/ok").status, 200)
http.request(base .. "/ok?sig=secret#frag", { body = "x" })
host.quiet = was_quiet
host.log = real_log
check("http.request logs its method and url without query string or internal host calls", table.concat(logged_http, "\n"),
	("  http GET %s/ok\n  http POST %s/ok"):format(base, base))
check("nothing is left in TMPDIR", #host.walk(dir, { glob = "tmp.*" }), 0)
check("no hx-http temp files left in TMPDIR", #host.walk(dir, { glob = "hx-http-*" }), 0)

checks.done("http")
