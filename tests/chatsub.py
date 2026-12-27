import base64
import hashlib
import http.client
import http.server
import json
import ssl
import subprocess
import time
import urllib.parse as url
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path


def b64(data):
    return base64.urlsafe_b64encode(data).decode().rstrip("=")


def fields(raw):
    return dict(url.parse_qsl(raw))


def event(kind, **kw):
    return "event: " + kind + "\r\ndata: " + json.dumps(dict(type=kind, **kw)) + "\r\n\r\n"


def complete(*items, tier=None):
    return event(
        "response.completed",
        response={
            **({"service_tier": tier} if tier else {}),
            "status": "completed",
            "output": items,
            "usage": {"input_tokens": 10, "output_tokens": 12, "output_tokens_details": {"reasoning_tokens": 5}},
        },
    )


message = {"type": "message", "role": "assistant", "content": [{"type": "output_text", "text": "done"}]}
issuer = "https://auth.openai.com"
quota = "subscription_sharing_usage_limit_exceeded"


class Proxy(http.server.BaseHTTPRequestHandler):
    def do_CONNECT(self):
        if self.path not in ("api.openai.com:443", "auth.openai.com:443"):
            return self.send_error(403)
        self.send_response(200)
        self.end_headers()
        with self.server.tls.wrap_socket(self.connection, server_side=True) as conn:
            API(conn, self.client_address, self.server)

    def log_message(self, *args):
        pass


class API(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        raw = self.rfile.read(int(self.headers.get("Content-Length", 0))).decode()
        status, data, *extra = self.server.route(self.path, self.headers, raw)
        stream = isinstance(data, str)
        body = (data if stream else json.dumps(data)).encode()
        self.send_response(status)
        self.send_header("Content-Type", "text/event-stream" if stream else "application/json")
        self.send_header("Content-Length", str(len(body)))
        for k, v in (extra[0] if extra else {}).items():
            self.send_header(k, v)
        self.end_headers()
        for i in range(0, len(body), 31):
            self.wfile.write(body[i : i + 31])

    do_POST = do_GET

    def log_message(self, *args):
        pass


class ChatTests:
    def chat_setup(self):
        self.key = Path(self.root, "key")
        cert = Path(self.root, "cert")
        subprocess.run(
            [
                "openssl",
                "req",
                "-newkey",
                "rsa:2048",
                "-nodes",
                "-x509",
                "-days",
                "1",
                "-keyout",
                self.key,
                "-out",
                cert,
                "-subj",
                "/CN=auth.openai.com",
                "-addext",
                "subjectAltName=DNS:auth.openai.com,DNS:api.openai.com",
            ],
            check=True,
            capture_output=True,
        )
        modulus = subprocess.check_output(["openssl", "rsa", "-in", self.key, "-modulus", "-noout"])
        self.n = b64(bytes.fromhex(modulus.decode().split("=")[1]))
        self.model.tls = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
        self.model.tls.load_cert_chain(cert, self.key)
        self.model.RequestHandlerClass = Proxy
        self.model.route = self.route
        self.chat = {
            "HTTPS_PROXY": self.model.url.split("/v1")[0],
            "SSL_CERT_FILE": str(cert),
            "HX_PROVIDER": "chatsub",
            "HX_CHATSUB_PROFILE": "work",
            "GEMINI_API_KEY": "",
        }
        self.profile = Path(self.home, ".hx-chatsub", "account-work")
        self.grants = []
        self.revoked = []
        self.fault = ""
        self.tokens = []
        self.session_ids = []
        self.access = "mock-private-access"
        self.refresh = "mock-secret-refresh"

    def route(self, path, headers, raw):
        if path == "/.well-known/openid-configuration":
            return 200, {"issuer": issuer, "jwks_uri": issuer + "/keys", "revocation_endpoint": issuer + "/revoke"}
        if path == "/keys":
            return 200, {"keys": [{"kty": "RSA", "kid": "key", "n": self.n, "e": "AQAB"}]}
        if path == "/revoke":
            self.revoked.append(fields(raw))
            return (403 if self.fault == "revoke_denied" else 200), ""
        if path == "/api/accounts/oauth/token":
            grant = fields(raw)
            self.grants.append(grant)
            if grant["grant_type"] == "refresh_token":
                if self.fault == "revoked":
                    return 400, {"error": "invalid_grant"}
                if self.fault == "offline":
                    return 503, {"error": "temporarily_unavailable"}
                return 200, {
                    "access_token": self.access + "-new",
                    "token_type": "Bearer",
                    "refresh_token": self.refresh + "-new",
                    "expires_in": 3600,
                }
            claims = {
                "iss": issuer,
                "sub": "subject",
                "aud": [self.client],
                "nonce": self.params["nonce"],
                "exp": int(time.time()) + 300,
                "email": "test@example.com",
            }
            if self.params["client_id"] != "dynamic_agent_client":
                claims["aud"] = self.client
            if self.fault == "wrong_array":
                claims["aud"] = ["incorrect"]
            if self.fault == "extra_audience":
                claims["aud"] = [self.client, "untrusted"]
            if self.fault == "azp":
                claims["azp"] = "incorrect"
            if self.fault in claims:
                claims[self.fault] = 0 if self.fault == "exp" else "incorrect"
            token = b64(b'{"kid":"key","alg":"RS256"}') + "." + b64(json.dumps(claims).encode())
            signature = subprocess.check_output(["openssl", "dgst", "-sha256", "-sign", self.key], input=token.encode())
            token += "." + b64(signature if self.fault != "signature" else b"bad")
            self.tokens.append(token)
            return 200, {
                "id_token": token,
                "token_type": "Bearer",
                "access_token": self.access,
                "refresh_token": self.refresh,
                "expires_in": 3600,
                "scope": "openid" if self.fault == "scope" else self.params["scope"],
            }
        if headers.get("Authorization") not in ("Bearer " + self.access, "Bearer " + self.access + "-new"):
            return 401, {}
        if path == "/v1/models":
            return 200, {
                "models": [
                    {"slug": "hidden", "visibility": "hide"},
                    {
                        "slug": "test-plan",
                        "display_name": "Test",
                        "visibility": "list",
                        "supported_reasoning_levels": [{"effort": "high"}],
                        "service_tiers": [{"id": "flex"}, {"id": "priority"}],
                    },
                    {"slug": "regular", "display_name": "Regular", "visibility": "list", "service_tiers": []},
                    {"slug": "quick", "display_name": "Quick", "visibility": "list", "service_tiers": ["fast"]},
                    {"slug": "legacy", "display_name": "Legacy", "visibility": "list"},
                ]
            }
        if path == "/v1/responses":
            self.session_ids.append(headers.get("Session-Id"))
            self.model.requests.append(json.loads(raw))
            return self.model.script.pop(0) if self.model.script else (400, {})
        return 404, {}

    def sign_in(self, fault="", profile="work"):
        self.fault = fault
        self.client = "oaiapp_" + profile
        with subprocess.Popen(
            [self.binary, "chatsub", "login", profile],
            cwd=self.project,
            env=self.env(**self.chat),
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
        ) as proc:
            self.assertIn("Continue with ChatGPT", proc.stderr.readline())
            auth = proc.stderr.readline().strip()
            self.assertTrue(auth.startswith(issuer + "/api/accounts/authorize?"))
            self.params = fields(url.urlsplit(auth).query)
            callback = url.urlsplit(self.params["redirect_uri"])
            self.assertEqual(callback.hostname, "127.0.0.1")
            conn = http.client.HTTPConnection(callback.hostname, callback.port, timeout=5)
            query = {"state": self.params["state"], "code": "mock-private-code", "client_id": self.client}
            if fault == "denied":
                query["error"] = "access_denied"
            if fault in query:
                query[fault] = "incorrect"
            conn.request("GET", callback.path + "?" + url.urlencode(query))
            conn.getresponse().read()
            conn.close()
            out, err = proc.communicate(timeout=10)
            self.check_secrets(auth + out + err)
            self.assertEqual(proc.returncode == 0, not fault, err)
            if fault in ("aud", "wrong_array", "extra_audience"):
                self.assertIn("audience", err)
            if fault in ("nonce", "iss", "exp"):
                self.assertIn(fault, err)
            if not fault:
                grant = self.grants[-1]
                self.assertEqual(grant["client_id"], self.client)
                self.assertEqual(grant["resource"], "https://api.openai.com/v1")
                self.assertEqual(grant["redirect_uri"], self.params["redirect_uri"])
                self.assertEqual(self.params["code_challenge_method"], "S256")
                self.assertEqual(
                    b64(hashlib.sha256(grant["code_verifier"].encode()).digest()), self.params["code_challenge"]
                )

    def check_secrets(self, text):
        for secret in [self.access, self.refresh, "mock-private-code", *self.tokens]:
            self.assertNotIn(secret, text)

    def test_chatsub_login(self):
        self.chat_setup()
        self.sign_in("state")
        self.sign_in("denied")
        self.assertFalse(self.grants)
        self.sign_in()
        first = self.params
        self.assertEqual(first["client_id"], "dynamic_agent_client")
        self.assertEqual(first["agent_name_hint"], "hx")
        self.assertEqual(self.profile.stat().st_mode & 0o777, 0o600)
        saved = self.profile.read_bytes()
        for fault in (
            "nonce",
            "exp",
            "aud",
            "wrong_array",
            "extra_audience",
            "azp",
            "iss",
            "sub",
            "signature",
            "scope",
            "client_id",
        ):
            self.sign_in(fault)
            self.assertEqual(saved, self.profile.read_bytes())
        self.sign_in(profile="personal")
        self.assertEqual(first["ext_agent_host_id"], self.params["ext_agent_host_id"])
        self.assertNotEqual(first["nonce"], self.params["nonce"])
        self.assertEqual(saved, self.profile.read_bytes())
        self.assertIn("signed in", self.run_hx("chatsub", "status", "work", **self.chat).stdout)
        self.assertIn("signed out", self.run_hx("chatsub", "logout", "work", **self.chat).stdout)
        self.assertEqual(
            self.revoked, [{"token": self.refresh, "token_type_hint": "refresh_token", "client_id": "oaiapp_work"}]
        )
        self.check_secrets(self.profile.read_text())
        self.sign_in()
        self.assertNotIn("agent_name_hint", self.params)
        self.assertEqual(self.params["client_id"], "oaiapp_work")
        record = fields(self.profile.read_text())
        record["expires"] = "0"
        self.profile.write_text(url.urlencode(record))
        with ThreadPoolExecutor(4) as pool:
            results = list(pool.map(lambda _: self.run_hx("chatsub", "models", "work", **self.chat), range(4)))
        for r in results:
            self.assertEqual(
                r.stdout,
                "test-plan\tTest\tfast=yes\nregular\tRegular\tfast=no\n"
                "quick\tQuick\tfast=yes\nlegacy\tLegacy\tfast=unknown\n",
                r.stderr,
            )
        self.assertEqual(sum(g["grant_type"] == "refresh_token" for g in self.grants), 1)
        self.assertEqual(fields(self.profile.read_text())["refresh_token"], self.refresh + "-new")
        refused = self.run_hx("--ro", self.profile.parent, "try", **self.chat)
        self.assertIn("expose ChatGPT credentials", refused.stderr)
        self.assertFalse(self.model.requests)

    def test_chatsub_forget(self):
        self.chat_setup()
        self.sign_in(profile="personal")
        other = self.profile.with_name("account-personal")
        saved = other.read_bytes()
        self.sign_in()
        host = self.params["ext_agent_host_id"]
        for _ in range(2):
            result = self.run_hx("chatsub", "forget", "work", **self.chat)
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertIn("registration forgotten", result.stdout)
            self.assertFalse(self.profile.exists())
            self.assertEqual(other.read_bytes(), saved)
            self.check_secrets(result.stdout + result.stderr)
        self.assertEqual(
            self.revoked, [{"token": self.refresh, "token_type_hint": "refresh_token", "client_id": "oaiapp_work"}]
        )
        self.sign_in()
        self.assertEqual(self.params["client_id"], "dynamic_agent_client")
        self.assertEqual(self.params["agent_name_hint"], "hx")
        self.assertEqual(self.params["ext_agent_host_id"], host)
        self.assertEqual(self.run_hx("chatsub", "logout", "work", **self.chat).returncode, 0)
        self.assertTrue(self.profile.exists())
        self.assertEqual(self.run_hx("chatsub", "forget", "work", **self.chat).returncode, 0)
        self.assertFalse(self.profile.exists())
        self.assertEqual(len(self.revoked), 2)

    def test_chatsub_forget_revocation_failure(self):
        self.chat_setup()
        self.sign_in()
        self.fault = "revoke_denied"
        result = self.run_hx("chatsub", "forget", "work", **self.chat)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("Remote revocation unconfirmed", result.stderr)
        self.check_secrets(result.stdout + result.stderr)
        self.assertFalse(self.profile.exists())

    def test_chatsub_refresh_failures(self):
        self.chat_setup()
        self.sign_in()
        record = fields(self.profile.read_text())
        record["expires"] = "0"
        expired = url.urlencode(record)
        self.profile.write_text(expired)
        self.fault = "offline"
        temporary = self.run_hx("try", **self.chat)
        self.assertNotEqual(temporary.returncode, 0)
        self.assertEqual(self.profile.read_text(), expired)
        self.fault = "revoked"
        rejected = self.run_hx("try", **self.chat)
        self.assertNotEqual(rejected.returncode, 0)
        self.assertIn("hx chatsub login", rejected.stderr)
        self.check_secrets(rejected.stderr + temporary.stderr + self.profile.read_text())
        self.assertEqual(fields(self.profile.read_text())["client_id"], self.client)
        self.assertFalse(self.model.requests)

    def test_chatsub_tools(self):
        self.chat_setup()
        self.sign_in()
        self.overlay("M.max_output_tokens = 5")
        thought = {"type": "reasoning", "id": "r1", "summary": [], "encrypted_content": "opaque", "content": None}
        code = f'assert(not host.read("{self.profile}")); return bash("env; cat {self.profile}")'
        call = {
            "type": "function_call",
            "namespace": "hx",
            "name": "lua",
            "call_id": "c1",
            "arguments": json.dumps({"code": code}),
        }
        stream = event("response.output_item.added", item=call) + complete(thought, call) + "data: [DONE]\n\n"
        done = self.run_hx("try", script=[(200, stream), (200, complete(message))], **self.chat)
        self.assertEqual(done.returncode, 0, done.stderr)
        self.assertIn("done", done.stdout)
        self.assertIn("24 out", done.stderr)
        self.assertIn("after generation", done.stderr)
        first, second = self.model.requests
        self.assertEqual(first["model"], "test-plan")
        self.assertEqual(first["tools"][0]["type"], "namespace")
        self.assertEqual(first["tools"][0]["tools"][0]["name"], "lua")
        self.assertEqual(
            set(first),
            {"model", "input", "stream", "store", "service_tier", "tools", "reasoning", "include", "prompt_cache_key"},
        )
        key = first["prompt_cache_key"]
        self.assertRegex(key, r"^[a-zA-Z0-9_-]{1,64}$")
        self.assertEqual(self.session_ids, [key, key])
        self.assertEqual(second["prompt_cache_key"], key)
        self.assertEqual(first["service_tier"], "priority")
        self.assertEqual(second["service_tier"], "priority")
        developer, user = first["input"]
        self.assertEqual(developer["type"], "message")
        self.assertEqual(developer["role"], "developer")
        self.assertIn("You are a coding agent", developer["content"])
        self.assertEqual(user["role"], "user")
        self.assertEqual(second["tools"], first["tools"])
        self.assertTrue(first["stream"] and not first["store"])
        self.assertEqual(second["input"][:-1], first["input"] + [thought, call])
        self.assertEqual(second["input"][-1]["call_id"], "c1")
        self.assertIn("Permission denied", str(second["input"][-1]))
        self.check_secrets(done.stdout + done.stderr + json.dumps(second))
        (log,) = Path(self.project, ".hx/log").glob("*.json")
        self.check_secrets(log.read_text())
        resumed = self.run_hx("--resume", "last", "more", script=[(200, complete(message))], **self.chat)
        self.assertEqual(resumed.returncode, 0, resumed.stderr)
        self.assertEqual(self.model.requests[-1]["prompt_cache_key"], key)
        self.assertEqual(self.session_ids[-1], key)
        self.assertEqual(self.model.requests[-1]["input"][:-1], second["input"] + [message])
        legacy = json.loads(log.read_text())
        self.assertEqual(legacy.pop("prompt_cache_key"), key)
        Path(self.project, "legacy.json").write_text(json.dumps(legacy))
        old = self.run_hx("--resume", "legacy.json", "more", script=[(200, complete(message))], **self.chat)
        self.assertEqual(old.returncode, 0, old.stderr)
        self.assertNotEqual(self.model.requests[-1]["prompt_cache_key"], key)
        self.assertEqual(self.session_ids[-1], self.model.requests[-1]["prompt_cache_key"])
        fresh = self.run_hx("try", script=[(200, complete(message))], **self.chat)
        self.assertEqual(fresh.returncode, 0, fresh.stderr)
        self.assertNotEqual(self.model.requests[-1]["prompt_cache_key"], key)
        self.sign_in(profile="personal")
        bad = self.run_hx("--resume", "last", "more", **(self.chat | {"HX_CHATSUB_PROFILE": "personal"}))
        self.assertIn("original ChatGPT profile", bad.stderr)

    def test_chatsub_workers(self):
        self.chat_setup()
        self.sign_in()
        script = Path(__file__).resolve().parents[1].joinpath("docs/providers.md").read_text()
        smoke = script.split("hx --run - <<'LUA'\n", 1)[1].split("\nLUA", 1)[0]
        r = self.run_hx("--run", "-", stdin=smoke, script=[(200, complete(message))], **self.chat)
        self.assertEqual(r.stdout, "done\n", r.stderr)
        self.assertEqual(len(self.model.requests), 1)
        self.assertNotIn("tools", self.model.requests[0])
        self.overlay("""
function M.main()
    local worker = M.agent("trial", { allowance = { requests = 1, output_tokens = 12 } })
    local result = worker:send("one"):wait()
    assert(result.usage.output == 12 and result.usage.requests == 1 and result.text == "done")
    local limited = M.agent("limited", { allowance = { requests = 1, output_tokens = 11 } })
    local exhausted = limited:send("two"):wait()
    assert(exhausted.kind == "failed" and exhausted.reason == "output_tokens" and exhausted.usage.output == 12)
    local ok, err = pcall(M.provider.request, {
        steps = { { type = "function_result", call_id = "missing", result = {} } },
    })
    assert(not ok and err:find("Unmatched ChatGPT result"))
    return 0
end
""")
        r = self.run_hx("go", script=[(200, complete(message))] * 2, **self.chat)
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertEqual(len(self.model.requests), 3)
        keys = [r["prompt_cache_key"] for r in self.model.requests[1:]]
        self.assertNotEqual(*keys)
        self.assertEqual(self.session_ids, [None, *keys])
        self.assertTrue(all("max_output_tokens" not in req for req in self.model.requests))

    def test_chatsub_priority(self):
        self.chat_setup()
        self.sign_in()
        for priority, tier in (("normal", "default"), ("fast", "priority")):
            r = self.run_hx("go", script=[(200, complete(message))], HX_CHATSUB_PRIORITY=priority, **self.chat)
            self.assertEqual(r.returncode, 0, r.stderr)
            self.assertEqual(self.model.requests[-1]["service_tier"], tier)
        bad = self.run_hx("go", HX_CHATSUB_PRIORITY="typo", **self.chat)
        self.assertNotEqual(bad.returncode, 0)
        self.assertIn("priority must be normal or fast", bad.stderr)
        body = json.dumps(dict(model="test-plan", input=[], store=False, stream=True, service_tier="typo"))
        bad = self.run_hx("--run", "-", stdin=f'host.post("session", [[{body}]])', **self.chat)
        self.assertNotEqual(bad.returncode, 0)
        self.assertIn("Invalid ChatGPT service tier", bad.stderr)
        self.assertEqual(len(self.model.requests), 2)

    def test_chatsub_priority_config(self):
        self.chat_setup()
        self.sign_in()
        self.assertEqual(self.run_hx("config", "-l", "--priority", "normal").returncode, 0)
        script = [(200, complete(message, tier="default"))]
        normal = self.run_hx("go", script=script, **self.chat)
        self.assertIn("priority requested normal, server reported default", normal.stderr)
        self.assertEqual(self.model.requests[-1]["service_tier"], "default")
        fast = self.run_hx("--priority=fast", "go", script=script, **self.chat)
        self.assertIn("priority requested fast, server reported default", fast.stderr)
        self.assertEqual(self.model.requests[-1]["service_tier"], "priority")
        served = self.run_hx("--priority", "fast", "go", script=[(200, complete(message, tier="priority"))], **self.chat)
        self.assertIn("priority requested fast, server reported priority", served.stderr)
        self.assertNotEqual(self.run_hx("config", "-l", "--priority", "bad").returncode, 0)
        self.assertIn("requires HX_PROVIDER=chatsub", self.run_hx("--priority", "fast", "go").stderr)
        other = self.run_hx("--run", "-", stdin="assert(host.chat_priority == nil)")
        self.assertEqual(other.returncode, 0, other.stderr)

    def test_chatsub_cache_key_validation(self):
        self.chat_setup()
        self.sign_in()
        for key in ("", "k" * 65, "abc\r\nX-Test: injected", 42):
            body = json.dumps(dict(model="test-plan", input=[], store=False, stream=True, prompt_cache_key=key))
            r = self.run_hx("--run", "-", stdin=f'host.post("session", [[{body}]])', **self.chat)
            self.assertNotEqual(r.returncode, 0)
            self.assertIn("Invalid ChatGPT prompt cache key", r.stderr)
        self.assertEqual(self.model.requests, [])

    def test_chatsub_errors(self):
        self.chat_setup()
        self.sign_in()
        call = {
            "type": "function_call",
            "namespace": "hx",
            "name": "lua",
            "call_id": "c",
            "arguments": json.dumps({"code": 'write("unexpected", "bad")'}),
        }
        for stream in (
            complete(call)[:-2],
            "data: {\n\n",
            event("response.incomplete", response={"output": [call]}),
            event("response.failed", response={"output": [call]}),
            complete(call, call),
            complete(call, call | {"namespace": "other", "call_id": "d"}),
            complete(call | {"status": "incomplete"}),
            complete(call) + complete(message),
            "data: [DONE]\n\n",
            complete(call) + "event: response.failed\n\n",
            complete(call | {"arguments": "{"}),
            complete(call) + "data: {\n\n",
        ):
            r = self.run_hx("try", script=[(200, stream)], **self.chat)
            self.assertNotEqual(r.returncode, 0)
            self.assertFalse(Path(self.project, "unexpected").exists())
        for arg in [("--model", "hidden"), ("--effort", "low")]:
            r = self.run_hx(*arg, "try", **self.chat)
            self.assertNotEqual(r.returncode, 0)
        for error in [
            (429, {"error": {"code": quota}}),
            (200, event("response.failed", response={"error": {"code": quota}})),
        ]:
            self.model.requests.clear()
            r = self.run_hx(
                "--run",
                "-",
                stdin="""
local function attempt()
    local _, result = host.post("session", '{"store":false,"stream":true,"model":"test-plan","input":[]}')
    return result
end
host.spawn(attempt)
local _, ok, msg = host.wait(10)
assert(ok and msg:find("settings/usage"), msg)
host.spawn(attempt)
local _, success, err = host.wait(10)
assert(not success and err:find("settings/usage"), err)
assert(not pcall(attempt))
""",
                script=[error],
                **self.chat,
            )
            self.assertEqual(r.returncode, 0, r.stderr)
            self.assertEqual(len(self.model.requests), 1)
        self.model.requests.clear()
        r = self.run_hx(
            "retry",
            script=[(429, {"error": {"code": "rate_limit_exceeded"}}, {"Retry-After": "2"}), (200, complete(message))],
            **self.chat,
        )
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertEqual(len(self.model.requests), 2)
        self.assertEqual(self.model.requests[0], self.model.requests[1])
        self.assertEqual(self.session_ids[-2:], [self.model.requests[0]["prompt_cache_key"]] * 2)
        self.assertIn("retrying in 2 s", r.stderr)
        for status, code, headers in [
            (429, "rate_limit_exceeded", {"Retry-After": "600"}),
            (429, "subscription_sharing_unsupported_capability", {}),
            (403, "chatpass_v2_scope_not_authorized", {}),
        ]:
            self.model.requests.clear()
            r = self.run_hx("stop", script=[(status, {"error": {"code": code}}, headers)], **self.chat)
            self.assertNotEqual(r.returncode, 0)
            self.assertIn(code, r.stderr)
            self.assertEqual(len(self.model.requests), 1)
