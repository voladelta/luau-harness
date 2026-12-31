#!/usr/bin/env python3
"""End-to-end checks of hx against a scripted Gemini Interactions server.

usage: agent_test.py PATH_TO_HX [unittest arguments]

Each test gets a fresh project directory and a fresh fake home, and scripts the model's replies. The sandbox
checks need a kernel with Landlock. Tests run side by side, HX_TEST_JOBS at a time (default twice the CPUs).
"""

import base64
import fcntl
import http.server
import json
import os
import pty
import re
import select
import shutil
import signal
import socket
import subprocess
import sys
import tempfile
import threading
import time
import unittest
from concurrent.futures import ThreadPoolExecutor
from contextlib import contextmanager

from chatsub import ChatTests

HX = None
REPO = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
KEY = "sk-test-0123456789"


class Model(http.server.ThreadingHTTPServer):

    def __init__(self):
        super().__init__(("127.0.0.1", 0), Handler)
        self.script = []
        self.answer = None
        self.requests = []
        self.headers = []
        self.paths = []
        self.hanging = threading.Event()
        threading.Thread(target=self.serve_forever, daemon=True).start()

    @property
    def url(self):
        return f"http://127.0.0.1:{self.server_address[1]}/v1/interactions"


class Handler(http.server.BaseHTTPRequestHandler):
    def do_POST(self):
        body = self.rfile.read(int(self.headers["Content-Length"]))
        request = json.loads(body)
        self.server.paths.append(self.path)
        self.server.requests.append(request)
        self.server.headers.append({name.lower(): value for name, value in self.headers.items()})
        answer = self.server.answer(request) if self.server.answer else None
        entry = answer or (self.server.script.pop(0) if self.server.script else (500, {"error": "script ran out"}))
        status, reply, headers = (*entry, {})[:3]
        if status == "hang":
            self.server.hanging.set()
            time.sleep(reply)
            return
        data = json.dumps(reply).encode()
        self.send_response(status)
        for name, value in headers.items():
            self.send_header(name, value)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def log_message(self, *args):
        pass


class Tools(http.server.ThreadingHTTPServer):

    def __init__(self):
        super().__init__(("127.0.0.1", 0), ToolsHandler)
        self.requests = []
        threading.Thread(target=self.serve_forever, daemon=True).start()

    @property
    def url(self):
        return f"http://127.0.0.1:{self.server_address[1]}/exa"


class ToolsHandler(http.server.BaseHTTPRequestHandler):
    SEARCH = {"requestId": "r1", "costDollars": {"total": 0.012},
              "results": [{"title": "Luau", "url": "https://luau.org", "id": "x",
                           "publishedDate": "2026-08-26T00:00:00.000Z", "author": None,
                           "highlights": ["Luau is a small fast language.", "It has gradual types."]}],
              "output": {"content": "Luau is a fast, small, gradually typed language.",
                         "grounding": [{"field": "content", "confidence": "high",
                                        "citations": [{"url": "https://luau.org", "title": "Luau"}]}]},
              "notices": [{"code": "RESTRICTIONS_RELAXED", "path": "/query", "message": "site: removed."}],
              "warnings": [{"code": "IGNORED_FIELD", "path": "/x", "message": "x is ignored."}]}
    PAGE = {"requestId": "r2", "results": [{"id": "https://luau.org", "url": "https://luau.org", "title": "Luau",
                                            "text": "# Luau\n\nA small fast language."}],
            "statuses": [{"id": "https://luau.org", "status": "success", "source": "cached"}]}
    GONE = {"requestId": "r3", "results": [], "statuses": [
        {"id": "https://gone.example", "status": "error", "error": {"tag": "CRAWL_NOT_FOUND", "httpStatusCode": 404}}]}

    def answer(self, body):
        if self.path == "/search":
            return {"results": [{"title": "Luau"}]}
        if self.path == "/fetch":
            return {"content": "# Luau"}
        if self.path == "/ocr":
            return {"pages": [{"text": "recognized"}]}
        if self.path == "/responses":
            return {"status": "completed", "output": [
                {"type": "reasoning", "content": [{"type": "reasoning_text", "text": "internal"}]},
                {"type": "message", "content": [{"type": "output_text", "text": "answer"}]}]}
        if self.path == "/exa/search":
            return self.SEARCH
        if self.path == "/exa/contents":
            return self.GONE if b"gone.example" in body else self.PAGE
        return None

    def do_POST(self):
        body = self.rfile.read(int(self.headers["Content-Length"]))
        self.server.requests.append({"path": self.path, "body": body,
                                     "headers": {k.lower(): v for k, v in self.headers.items()}})
        answer = self.answer(body)
        data = json.dumps(answer or {"error": "no such tool"}).encode()
        self.send_response(200 if answer else 404)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def log_message(self, *args):
        pass


def read(*path):
    with open(os.path.join(*path)) as f:
        return f.read()


def fenced(text, marker):
    for block in text.split("```")[1::2]:
        if marker in block:
            return block.split("\n", 1)[1]
    raise AssertionError(f"no code block holds {marker!r}")


def remove_tree(root):
    for top, dirs, _ in os.walk(root):
        for name in dirs:
            path = os.path.join(top, name)
            if not os.path.islink(path):
                os.chmod(path, 0o700)
    shutil.rmtree(root, ignore_errors=True)


def kill_quietly(pid):
    try:
        os.kill(pid, signal.SIGKILL)
    except ProcessLookupError:
        pass


def reply(steps, status=None, input_tokens=10):
    calls = any(step["type"] == "function_call" for step in steps)
    usage = {"total_input_tokens": input_tokens, "total_cached_tokens": 0, "total_output_tokens": 5,
             "total_thought_tokens": 0, "total_tokens": input_tokens + 5}
    return 200, {"id": "interaction_1", "object": "interaction", "steps": steps,
                 "status": status or ("requires_action" if calls else "completed"), "usage": usage}


def part(words):
    return {"type": "text", "text": words}


def text(words):
    return {"type": "model_output", "content": [part(words)]}


def said(*words):
    return {"type": "user_input", "content": [part(w) for w in words]}


def task_of(request):
    return request["input"][0]["content"][0]["text"]


FUNCTIONS = {"bash": ["command", "timeout"], "read": ["path", "offset", "limit"], "write": ["path", "content"],
             "edit": ["path", "old", "new", "all"]}


def lua_literal(value):
    if isinstance(value, bool):
        return "true" if value else "false"
    if isinstance(value, (int, float)):
        return repr(value)
    out = []
    for c in value:
        if c in '"\\':
            out.append("\\" + c)
        elif c == "\n":
            out.append("\\n")
        elif c.isprintable() or c == "\t":
            out.append(c)
        else:
            out.extend(f"\\{b:03d}" for b in c.encode())
    return '"' + "".join(out) + '"'


def code(name, args):
    values = [args.get(key) for key in FUNCTIONS[name]]
    while values and values[-1] is None:
        values.pop()
    return f"return {name}({', '.join('nil' if v is None else lua_literal(v) for v in values)})"


def use(name, args, call_id="call_1"):
    if name in FUNCTIONS:
        name, args = "lua", {"code": code(name, args)}
    return {"type": "function_call", "id": call_id, "name": name, "arguments": args}


def say(words, **kw):
    return reply([text(words)], **kw)


MODEL_STEPS = ("thought", "model_output", "function_call")


def replies_in(steps):
    return sum(1 for before, step in zip([{"type": "user_input"}] + steps, steps)
               if step["type"] in MODEL_STEPS and before["type"] not in MODEL_STEPS)


def agent_answers(scripts):
    def answer(request):
        replies = scripts.get(task_of(request))
        return replies[replies_in(request["input"])] if replies else None
    return answer


def call(name, args, call_id="call_1", **kw):
    return reply([use(name, args, call_id)], **kw)


class AgentTest(ChatTests, unittest.TestCase):
    def setUp(self):
        self.binary = HX
        self.root = tempfile.mkdtemp(prefix="hx-test-")
        self.project = os.path.join(self.root, "project")
        self.home = os.path.join(self.root, "home")
        os.makedirs(self.project)
        os.makedirs(self.home)
        self.model = Model()

    def tearDown(self):
        self.model.shutdown()
        self.model.server_close()
        remove_tree(self.root)

    def env(self, **extra):
        env = {k: v for k, v in os.environ.items()
               if not k.lower().endswith("_proxy") and not k.startswith("HX_") and
               k not in ("GEMINI_API_KEY", "DEEPSEEK_API_KEY", "XDG_CONFIG_HOME")}
        env.update(HOME=self.home, HX_API_URL=self.model.url, GEMINI_API_KEY=KEY,
                   NO_PROXY="127.0.0.1", EXA_API_KEY="")
        env.update(extra)
        return env

    def run_hx(self, *args, script=(), stdin=None, **env):
        self.model.script = list(script)
        return subprocess.run([HX, *args], cwd=self.project, env=self.env(**env), input=stdin,
                              capture_output=True, text=True, timeout=60)

    def overlay(self, source):
        os.makedirs(os.path.join(self.project, ".hx"), exist_ok=True)
        with open(os.path.join(self.project, ".hx", "loop.luau"), "w") as f:
            f.write("local M = host.load(host.default_loop, '=loop')()\n" + source + "\nreturn M\n")

    @contextmanager
    def repl(self):
        master, slave = pty.openpty()
        with subprocess.Popen([HX], cwd=self.project, env=self.env(), stdin=slave, stdout=subprocess.PIPE,
                              stderr=subprocess.PIPE) as process:
            os.close(slave)
            pending = b""

            def expect(prompt):
                nonlocal pending
                deadline = time.monotonic() + 15
                while prompt not in pending:
                    ready, _, _ = select.select([process.stderr], [], [], max(0, deadline - time.monotonic()))
                    self.assertTrue(ready, pending)
                    chunk = os.read(process.stderr.fileno(), 4096)
                    self.assertTrue(chunk, pending)
                    pending += chunk
                pending = pending.split(prompt, 1)[1]

            def finish():
                self.assertTrue(select.select([process.stdout], [], [], 15)[0], pending)
                self.assertEqual(process.stdout.readline(), b"done\n")
                os.write(master, b"\x04")
                self.assertEqual(process.wait(timeout=15), 0)

            try:
                yield master, expect, finish
            finally:
                process.kill()
                os.close(master)

    def shell(self, command):
        path = os.path.dirname(HX) + ":" + os.environ["PATH"]
        return subprocess.run(["bash", "-c", command], cwd=self.project, env=self.env(PATH=path),
                              capture_output=True, text=True, timeout=60)

    def tool_results(self, requests=None):
        seen, out = set(), []
        for request in self.model.requests if requests is None else requests:
            for step in request["input"]:
                if step["type"] == "function_result" and step["call_id"] not in seen:
                    seen.add(step["call_id"])
                    out.append(step["result"][0]["text"] if len(step["result"]) == 1 else step["result"])
        return out

    def test_see_sends_an_image_with_the_result(self):
        png = b"\x89PNG\r\n\x1a\n" + bytes(12)
        with open(os.path.join(self.project, "shot.png"), "wb") as f:
            f.write(png)
        done = self.run_hx("look", script=[call("lua", {"code": "return see('shot.png')"}), say("A blank image.")])
        self.assertEqual(done.returncode, 0, done.stderr)
        self.assertEqual(self.model.requests[1]["input"][2]["result"], [
            part("[image 1 of this result: shot.png, image/png, 20 bytes]"),
            {"type": "image", "data": base64.b64encode(png).decode(), "mime_type": "image/png"},
        ])

    def test_see_sends_a_document_for_the_model_to_read(self):
        pdf = b"%PDF-1.7\n%%EOF\n"
        with open(os.path.join(self.project, "paper.pdf"), "wb") as f:
            f.write(pdf)
        done = self.run_hx("read it", script=[call("lua", {"code": "return see('paper.pdf')"}), say("An empty paper.")])
        self.assertEqual(done.returncode, 0, done.stderr)
        self.assertEqual(self.model.requests[1]["input"][2]["result"], [
            part("[document 1 of this result: paper.pdf, application/pdf, 15 bytes]"),
            {"type": "document", "data": base64.b64encode(pdf).decode(), "mime_type": "application/pdf"},
        ])

    def test_resume_goes_on_from_a_saved_conversation(self):
        os.makedirs(os.path.join(self.project, ".hx"))
        first = self.run_hx("make a file", script=[call("bash", {"command": "echo made"}), say("All done.")])
        self.assertEqual(first.returncode, 0, first.stderr)
        saved = self.model.requests[-1]["input"]
        self.model.requests.clear()
        done = self.run_hx("--resume", "last", "and now?", script=[say("Still done.")])
        self.assertEqual(done.returncode, 0, done.stderr)
        self.assertEqual(done.stdout, "Still done.\n")
        self.assertIn("going on from .hx/log/", done.stderr)
        asked = self.model.requests[0]["input"]
        self.assertEqual(asked[:len(saved)], saved)
        self.assertEqual(asked[len(saved):], [text("All done."), said("and now?")])
        missing = self.run_hx("--resume", "nowhere.json", "go on")
        self.assertNotEqual(missing.returncode, 0)
        self.assertIn("nowhere.json", missing.stderr)

    def test_resume_last_orders_same_second_logs_by_start_time(self):
        log = os.path.join(self.project, ".hx", "log")
        os.makedirs(log)
        for older, newer, older_stamp in [
            ("20260101-120000-zzzzzz.json", "20260101-120000-aaaaaa.json", 1767268800_100000000),
            ("20260101-120000-t1767268800n090000000xzzzzzz.json",
             "20260101-120000-t1767268800n100000000xaaaaaa.json", 1767268800_990000000),
        ]:
            with self.subTest(older=older, newer=newer):
                for name, task, stamp in [
                    (older, "older", older_stamp),
                    (newer, "newer", 1767268800_200000000),
                    (newer[:-5] + "-sub-1.json", "agent", 1767268800_300000000),
                ]:
                    path = os.path.join(log, name)
                    with open(path, "w") as f:
                        json.dump({"steps": [said(task)]}, f)
                    os.utime(path, ns=(stamp, stamp))
                done = self.run_hx("--resume", "last", "continue", script=[say("ok")])
                for name in os.listdir(log):
                    os.unlink(os.path.join(log, name))
                self.assertEqual(done.returncode, 0, done.stderr)
                self.assertEqual(task_of(self.model.requests[-1]), "newer")

    def test_numbered_read_of_dense_file_uses_bounded_working_memory(self):
        with open(os.path.join(self.project, "dense.txt"), "wb") as f:
            f.write(b"x\n" * (4 << 20))
        done = subprocess.run(
            ["bash", "-c", 'ulimit -v 131072 && exec "$@"', "bash", HX, "-q", "--run", "-"],
            input="""local loop = assert(host.load(host.default_loop, "=loop"))()
for _, tool in loop.functions do
    if tool.name == "read" then print(tool.run("dense.txt", 1, 1)) end
end
""",
            cwd=self.project, env=self.env(), capture_output=True, text=True, timeout=10,
        )
        self.assertEqual(done.returncode, 0, done.stderr)
        self.assertEqual(done.stdout, "1: x\n[lines 1-1 of 4194304; offset=2 goes on]\n")

    def test_search_rejects_awk_without_nul_record_support(self):
        bin_dir = os.path.join(self.project, "bin")
        os.mkdir(bin_dir)
        awk = os.path.join(bin_dir, "awk")
        with open(awk, "w") as f:
            f.write('#!/bin/bash\nIFS= read -r -d "" record\nprintf "%s" "$record" | command -p awk "$@"\n')
        os.chmod(awk, 0o755)
        with open(os.path.join(self.project, "note.txt"), "w") as f:
            f.write("needle\n")
        done = self.run_hx(
            "--run", "-", PATH=bin_dir + ":" + os.environ["PATH"],
            stdin='local search = assert(host.load(host.default_loop, "=loop"))().ext("search")\n'
                  'search.ripgrep = false\nprint(tostring(search.grep("needle", { glob = "note.txt" })))\n',
        )
        self.assertNotEqual(done.returncode, 0, done.stdout)
        self.assertIn("awk must support NUL record separators", done.stderr)

    def test_a_tool_call_runs_and_its_result_goes_back(self):
        done = self.run_hx("make a file", script=[call("bash", {"command": "echo hi > out.txt; echo made"}), say("All done.")])
        self.assertEqual(done.returncode, 0, done.stderr)
        self.assertEqual(done.stdout, "All done.\n")
        self.assertEqual(read(self.project, "out.txt"), "hi\n")
        first, second = self.model.requests
        self.assertIn("coding agent", first["system_instruction"])
        self.assertIn("The kernel confines you", first["system_instruction"])
        self.assertEqual(first["input"], [said("make a file")])
        self.assertEqual([t["name"] for t in first["tools"]], ["lua"])
        self.assertEqual(set(first["tools"][0]), {"type", "name", "description", "parameters"})
        self.assertIn("[2 replies, 20 tokens in (0 read from cache), 10 out]", done.stderr)
        self.assertEqual(second["input"][1:], [
            use("bash", {"command": "echo hi > out.txt; echo made"}),
            {"type": "function_result", "call_id": "call_1", "name": "lua", "result": [part("made\n[exit 0]")]},
        ])
        self.assertEqual(second["input"][0], first["input"][0])
        self.assertEqual((second["system_instruction"], second["tools"]), (first["system_instruction"], first["tools"]))

    def test_thoughts_go_back_exactly_as_they_came(self):
        steps = [{"type": "thought", "signature": "sig-1"}, text("Looking."),
                 {"type": "thought", "signature": "sig-2", "summary": [part("run ls\né")]}, use("bash", {"command": "true"})]
        done = self.run_hx("go", script=[reply(steps), say("ok")])
        self.assertEqual(done.returncode, 0, done.stderr)
        self.assertEqual(self.model.requests[1]["input"][1:5], steps)
        self.assertEqual(done.stdout, "Looking.\nok\n")

    def test_several_calls_in_one_reply_are_answered_in_one_message(self):
        done = self.run_hx("go", script=[reply([use("bash", {"command": f"echo {i}"}, f"c{i}") for i in range(3)]),
                                         say("ok")])
        self.assertEqual(done.returncode, 0, done.stderr)
        self.assertEqual([s["type"] for s in self.model.requests[1]["input"]],
                         ["user_input"] + ["function_call"] * 3 + ["function_result"] * 3)
        self.assertEqual(self.tool_results(), ["0\n[exit 0]", "1\n[exit 0]", "2\n[exit 0]"])

    def test_a_bad_tool_call_is_reported_to_the_model_not_fatal(self):
        done = self.run_hx("go", script=[call("lua", "not an object", "c1"),
                                         reply([{"type": "function_call", "id": "c2", "name": "bash",
                                                 "arguments": {"command": "true"}}]),
                                         call("nope", {}, "c3"), call("lua", {}, "c4"),
                                         call("lua", {"code": "return read({file_path = 'f.txt'})"}, "c5"),
                                         call("lua", {"code": "return +"}, "c6"), say("ok")])
        self.assertEqual(done.returncode, 0, done.stderr)
        results = self.tool_results()
        self.assertIn("not an object", results[0])
        self.assertEqual(results[1], "error: there is no tool named bash: bash is a function, for code sent to the "
                         "lua tool to call, as in bash(command, timeout?)")
        self.assertEqual(results[2], "error: there is no tool named nope")
        self.assertEqual(results[3], 'error: missing argument "code": lua takes code')
        self.assertEqual(results[4], "error: read: argument 1 (path) must be a string, not table; usage: read(path, offset?, limit?)")
        self.assertIn("error: lua:1:", results[5])
        self.assertIs(self.model.requests[1]["input"][-1]["is_error"], True)

    def test_an_empty_reply_is_asked_for_again(self):
        done = self.run_hx("go", script=[reply([]), reply([text("")]), say("ok")])
        self.assertEqual(done.returncode, 0, done.stderr)
        self.assertEqual(done.stdout, "ok\n")
        self.assertEqual(len(self.model.requests), 3)
        self.assertEqual(self.model.requests[0], self.model.requests[2])

    def test_a_reply_of_thought_alone_is_asked_for_again(self):
        done = self.run_hx("go", script=[reply([{"type": "thought", "signature": "s"}]), say("ok")])
        self.assertEqual(done.returncode, 0, done.stderr)
        self.assertEqual(done.stdout, "ok\n")
        self.assertEqual(self.model.requests[0], self.model.requests[1])

    def test_the_log_is_saved_during_the_turn(self):
        os.makedirs(os.path.join(self.project, ".hx"))
        done = self.run_hx("go", script=[call("bash", {"command": "echo first"}, "c1"),
                                         call("bash", {"command": "cat .hx/log/*.json"}, "c2"), say("ok")])
        self.assertEqual(done.returncode, 0, done.stderr)
        during = json.loads(self.tool_results()[1].rsplit("\n", 1)[0])
        self.assertEqual([s["type"] for s in during["steps"]], ["user_input", "function_call", "function_result"])
        self.assertEqual(during["steps"][2]["result"], [part("first\n[exit 0]")])
        logs = [name for name in os.listdir(os.path.join(self.project, ".hx", "log")) if name.endswith(".json")]
        self.assertEqual(len(logs), 1)
        self.assertEqual(len(json.loads(read(self.project, ".hx", "log", logs[0]))["steps"]), 6)

    def test_sessions_in_the_same_second_keep_their_own_logs(self):
        os.makedirs(os.path.join(self.project, ".hx"))
        for _ in range(3):
            self.assertEqual(self.run_hx("go", script=[say("ok")]).returncode, 0)
        logs = [name for name in os.listdir(os.path.join(self.project, ".hx", "log")) if name.endswith(".json")]
        self.assertEqual(len(logs), 3)

    def test_running_out_of_replies_still_gets_a_report(self):
        os.makedirs(os.path.join(self.project, ".hx"))
        with open(os.path.join(self.project, ".hx", "loop.luau"), "w") as f:
            f.write("local M = assert(host.load(host.default_loop, '=loop'))() M.max_replies = 2 return M")
        done = self.run_hx("go", script=[call("bash", {"command": "true"}, "c1"), call("bash", {"command": "true"}, "c2"),
                                         say("REPORT")])
        self.assertEqual(done.returncode, 1)
        self.assertEqual(done.stdout, "REPORT\n")
        self.assertIn("stopped after 2 model replies", done.stderr)
        self.assertIn("Write your final report now", self.model.requests[2]["input"][-1]["content"][-1]["text"])

    def test_before_turn_adds_context_once_before_the_first_request(self):
        self.overlay("""
function M.before_turn(task)
    host.log("starting " .. task)
    return "Context for " .. task
end
""")
        done = self.run_hx("go", script=[call("lua", {"code": "return 1"}), say("done")])
        self.assertEqual((done.returncode, done.stdout), (0, "done\n"), done.stderr)
        self.assertEqual(done.stderr.count("starting go"), 1)
        self.assertEqual(self.model.requests[0]["input"], [said("go", "Context for go")])
        self.assertEqual(self.model.requests[1]["input"][0], said("go", "Context for go"))

    def test_before_finish_sends_feedback_without_printing_the_rejected_reply(self):
        self.overlay("""
function M.before_finish(reply, words)
    if reply.steps[1].content[1].text == "draft" and words == "draft" then
        return "Run the checks before reporting."
    end
end
""")
        done = self.run_hx("go", script=[say("draft"), say("checked")])
        self.assertEqual((done.returncode, done.stdout), (0, "checked\n"), done.stderr)
        self.assertEqual([request["input"] for request in self.model.requests], [
            [said("go")],
            [said("go"), text("draft"), said(
                "Your last reply was not shown to the user: a check this project runs on a final reply sent it back, "
                "saying:\n\nRun the checks before reporting.\n\nDeal with that, then write your final reply again "
                "in full, since the user has seen none of the last one.")],
        ])

    def test_stage_hooks_must_return_nil_or_text(self):
        for hook, body, message in [
            ("before_finish", "return false", "before_finish must return nil or the text to send back, not a boolean"),
            ("before_finish", 'return ""', "before_finish must return nil or the text to send back, not an empty string"),
            ("before_turn", "return 5", "before_turn must return nil or text to add, not a number"),
        ]:
            with self.subTest(hook=hook, body=body):
                self.overlay(f"function M.{hook}() {body} end")
                done = self.run_hx("go", script=[say("draft")])
                self.assertEqual(done.returncode, 1, done.stderr)
                self.assertIn(message, done.stderr)
                self.assertEqual(done.stdout, "")
        self.overlay('function M.before_turn() return "" end')
        done = self.run_hx("go", script=[say("fine")])
        self.assertEqual((done.returncode, done.stdout), (0, "fine\n"), done.stderr)
        self.assertEqual(self.model.requests[-1]["input"], [said("go")])

    def test_before_finish_cannot_retry_past_its_cap(self):
        self.overlay("""
M.finish_retries = 1
function M.before_finish(reply)
    local draft = reply.steps[1].content[1].text
    if draft ~= "unneeded" then
        return "Fix: " .. draft
    end
end
""")
        done = self.run_hx("go", script=[say("draft"), say("still wrong"), say("unneeded")])
        self.assertEqual((done.returncode, done.stdout), (1, ""), done.stderr)
        self.assertIn("before_finish rejected the reply and no retries remain: Fix: still wrong", done.stderr)
        self.assertEqual(len(self.model.requests), 2)

    def test_before_finish_is_not_called_for_the_reply_limit_report(self):
        self.overlay("""
M.max_replies = 1
function M.before_turn(task)
    return "Checked turns only."
end
function M.before_finish(reply)
    error("unexpected completion check")
end
""")
        done = self.run_hx("go", script=[call("lua", {"code": "return 1"}), say("fallback report")])
        self.assertEqual((done.returncode, done.stdout), (1, "fallback report\n"), done.stderr)
        self.assertIn("stopped after 1 model replies", done.stderr)
        self.assertNotIn("unexpected completion check", done.stderr)
        self.assertEqual(self.model.requests[0]["input"], [said("go", "Checked turns only.")])

    def test_effort_is_sent_when_set_and_refused_when_it_is_no_effort(self):
        done = self.run_hx("go", script=[say("ok")])
        self.assertEqual(done.returncode, 0, done.stderr)
        self.assertEqual(self.model.requests[0]["generation_config"], {"thinking_level": "high"})
        done = self.run_hx("--effort", "xhigh", "go", script=[say("ok")])
        self.assertEqual(done.returncode, 0, done.stderr)
        self.assertEqual(self.model.requests[1]["generation_config"], {"thinking_level": "xhigh"})
        done = self.run_hx("--model", "carbon", "--effort=xhigh", "go", script=[say("ok")])
        self.assertEqual(done.returncode, 0, done.stderr)
        self.assertEqual(self.model.requests[2]["generation_config"], {"thinking_level": "high"})
        done = self.run_hx("--effort", "extreme", "go", script=[say("never")])
        self.assertEqual(done.returncode, 2)
        self.assertIn("hx: --effort extreme: the efforts are low, medium, high and xhigh", done.stderr)
        self.assertEqual(len(self.model.requests), 3)

    def test_a_conversation_on_another_model_goes_to_the_same_endpoint_with_the_same_key(self):
        os.makedirs(os.path.join(self.project, ".hx"))
        with open(os.path.join(self.project, ".hx", "loop.luau"), "w") as f:
            f.write('local M = host.load(host.default_loop, "=loop")()\n'
                    'table.insert(M.functions, { name = "delegate", usage = "delegate(model, task) -> text", '
                    'run = function(model, task)\n'
                    '\tlocal talk = M.Conversation.new(model)\n\ttalk:say(task)\n'
                    '\tM.turn("the sub-agent\'s system prompt", talk)\n'
                    '\treturn talk.steps[#talk.steps].content[1].text\nend })\nreturn M\n')
        self.model.answer = agent_answers({
            "a sub-task": [call("bash", {"command": "echo from helium"}, "s1"), say("helium is done")]})
        done = self.run_hx("--model", "carbon", "go", script=[
            call("lua", {"code": "return delegate('gemini-4-helium', 'a sub-task')"}, "c1"),
            call("bash", {"command": "env"}, "c2"),
            say("ok")])
        self.assertEqual(done.returncode, 0, done.stderr)
        sub = [r for r in self.model.requests if task_of(r) == "a sub-task"]
        results = self.tool_results([r for r in self.model.requests if task_of(r) == "go"])
        self.assertEqual(results[0], "helium is done")
        self.assertEqual([r["model"] for r in sub], ["gemini-4-helium"] * 2)
        self.assertEqual([r["system_instruction"] for r in sub], ["the sub-agent's system prompt"] * 2)
        self.assertEqual(sub[0]["input"], [said("a sub-task")])
        self.assertEqual([r["model"] for r in self.model.requests if task_of(r) == "go"], ["gemini-4-carbon"] * 3)
        for headers in self.model.headers:
            self.assertEqual(headers["x-goog-api-key"], KEY)
        self.assertIn("[gemini-4-carbon: 3 replies, 30 tokens in (0 read from cache), 15 out]\n"
                      "[gemini-4-helium: 2 replies, 20 tokens in (0 read from cache), 10 out]", done.stderr)
        self.assertNotIn(KEY, results[1])
        script = ("print(pcall(host.post, 'chat', '{}'))\n"
                  "print(pcall(host.post, 'https://example.com', '{}'))\n"
                  "print(host.post('exa', '{}'))\n"
                  "print(host.route)\n")
        done = self.run_hx("--run", "-", stdin=script)
        self.assertEqual(done.returncode, 0, done.stderr)
        lines = done.stdout.splitlines()
        self.assertIn("no endpoint chat; the endpoints are session, exa and contents", lines[0])
        self.assertIn("no endpoint https://example.com", lines[1])
        self.assertEqual(lines[2], "nil\tno EXA_API_KEY: hx was started without one, so host.post cannot reach "
                         "the exa endpoint")
        self.assertEqual(lines[3], "nil")

    def test_a_session_speaks_the_interactions_api_with_a_google_key(self):
        usage = {"total_input_tokens": 10, "total_cached_tokens": 4, "total_output_tokens": 3, "total_thought_tokens": 2}
        thought = {"type": "thought", "signature": "c2lnbmVk", "summary": [part("weigh it")]}
        asked = {"type": "function_call", "id": "f1", "name": "lua", "arguments": {"code": "return 6 * 7"}}
        done = self.run_hx("go", script=[
            (200, {"status": "requires_action", "steps": [thought, asked], "usage": usage}),
            (200, {"status": "completed", "steps": [text("forty-two")], "usage": usage})])
        self.assertEqual(done.returncode, 0, done.stderr)
        self.assertEqual(done.stdout, "forty-two\n")
        self.assertIn("[2 replies, 20 tokens in (8 read from cache), 10 out]", done.stderr)
        for sent, headers in zip(self.model.requests, self.model.headers):
            self.assertEqual(headers["x-goog-api-key"], KEY)
            self.assertNotIn("x-api-key", headers)
            self.assertNotIn("authorization", headers)
            self.assertEqual(sent["model"], "gemini-4-helium")
            self.assertIs(sent["store"], False)
            self.assertEqual(set(sent), {"model", "store", "system_instruction", "generation_config", "input", "tools"})
        self.assertEqual(self.model.requests[1]["input"], [
            said("go"), thought, asked,
            {"type": "function_result", "call_id": "f1", "name": "lua", "result": [part("42")]}])

    def test_project_provider(self):
        directory = os.path.join(self.project, ".hx", "ext")
        os.makedirs(directory)
        with open(os.path.join(directory, "_provider_example.luau"), "w") as f:
            f.write('assert(host.provider == "example")\n')
            f.write('assert(not host.env("EXAMPLE_API_KEY") and not host.env("GEMINI_API_KEY") '
                    'and not host.env("HX_VERTEX_TOKEN"))\n')
            f.write(fenced(read(REPO, "docs", "providers.md"), "function provider.request"))
        chunks = [{"code": "return 6 * 7", "id": "c1"}, {"answer": "forty-", "cursor": "next"}, {"answer": "two"}]
        url = self.model.url.removesuffix("/v1/interactions") + "/custom"
        done = self.run_hx("--endpoint", "example=" + url, "--model", "helium", "--effort", "xhigh",
                           "--workflow", "rpi", "go", HX_PROVIDER="example", EXAMPLE_API_KEY="only-example",
                           HX_VERTEX_PROJECT="other", HX_VERTEX_TOKEN="other-token",
                           script=[(200, dict(chunk, input_tokens=10, output_tokens=2)) for chunk in chunks])
        self.assertEqual(done.returncode, 0, done.stderr)
        self.assertEqual(done.stdout, "forty-two\n")
        self.assertIn("3 replies, 30 tokens in (0 read from cache), 6 out", done.stderr)
        self.assertEqual(self.model.paths, ["/custom"] * 3)
        for body, headers in zip(self.model.requests, self.model.headers):
            self.assertEqual(headers["authorization"], "Bearer only-example")
            self.assertNotIn("x-goog-api-key", headers)
            self.assertEqual(body["engine"], "helium")
            self.assertEqual(body["effort"], "xhigh")
            self.assertTrue(body["instruction"])
            self.assertEqual(body["functions"][0]["name"], "lua")
            self.assertNotIn("run", body["functions"][0])
        self.assertEqual(self.model.requests[1]["history"][-1]["result"], [part("42")])
        self.assertEqual(self.model.requests[2], dict(self.model.requests[1], cursor="next"))

    def test_provider_configuration_errors(self):
        endpoint = ["--endpoint", "example=" + self.model.url]
        for args, key, message in [
                ([], "", "--endpoint example=URL"),
                (endpoint, "", "--model"),
                (endpoint + ["--model", "x"], "", "EXAMPLE_API_KEY"),
                (endpoint + ["--model", "x"], "key", "_provider_example")]:
            done = self.run_hx(*args, "go", HX_PROVIDER="example", EXAMPLE_API_KEY=key)
            self.assertNotEqual(done.returncode, 0, done.stderr)
            self.assertIn(message, done.stderr)
        done = self.run_hx("go", HX_PROVIDER="vertex", HX_VERTEX_TOKEN="token")
        self.assertIn("HX_VERTEX_PROJECT", done.stderr)
        self.assertFalse(self.model.requests)

    def test_explicit_provider_overrides_vertex_project(self):
        done = self.run_hx("go", HX_PROVIDER="gemini", HX_VERTEX_PROJECT="other", HX_VERTEX_TOKEN="other-token",
                           script=[say("ok")])
        self.assertEqual(done.returncode, 0, done.stderr)
        self.assertEqual(self.model.requests[0]["model"], "gemini-4-helium")
        self.assertEqual(self.model.headers[0]["x-goog-api-key"], KEY)
        self.assertNotIn("authorization", self.model.headers[0])

    def test_deepseek_tools_absent_without_key(self):
        code = """for _, name in {'ds_search', 'ds_fetch', 'ds_ocr', 'ds_vision'} do
            assert(not host.extensions[name] and not host.endpoints[name])
            assert(not pcall(ext, name) and not pcall(host.post, name, '{}'))
        end return 'absent'"""
        done = self.run_hx("go", DEEPSEEK_API_KEY="", script=[call("lua", {"code": code}, "c1"), say("ok")])
        self.assertEqual(done.returncode, 0, done.stderr)
        self.assertNotIn("- ds_", self.model.requests[0]["system_instruction"])
        self.assertEqual(self.tool_results(), ["absent"])

    def test_deepseek_tools_with_gemini(self):
        tools = Tools()
        self.addCleanup(tools.server_close)
        self.addCleanup(tools.shutdown)
        url = tools.url.removesuffix("/exa")
        key = "only-for-deepseek"
        data = b"GIF89a\x00hx-deepseek\xff"
        with open(os.path.join(self.project, "sample.gif"), "wb") as f:
            f.write(data)
        code = r"""assert(not host.env('DEEPSEEK_API_KEY'))
            assert(not pcall(host.post, 'ds_ocr', '', {boundary='bad\r\nX-Test: header'}))
            assert(not pcall(ext('ds_fetch').fetch, 'https://user:secret@site.com'))
            assert(not pcall(ext('ds_search').search, 'q', 51))
            print(ext('ds_search').search('Luau', 1, true)[1].title)
            print(ext('ds_fetch').fetch('https://luau.org').content)
            print(ext('ds_ocr').recognize('sample.gif', 'rich_layout_recognition').pages[1].text)
            return ext('ds_vision').describe('sample.gif', 'Read it')"""
        done = self.run_hx("go", DEEPSEEK_API_KEY=key, HX_DEEPSEEK_URL=url + "/responses",
                           HX_DEEPSEEK_SEARCH_URL=url + "/search", HX_DEEPSEEK_FETCH_URL=url + "/fetch",
                           HX_DEEPSEEK_OCR_URL=url + "/ocr", script=[call("lua", {"code": code}, "c1"), say("ok")])
        self.assertEqual(done.returncode, 0, done.stderr)
        self.assertEqual(self.tool_results(), ["Luau\n# Luau\nrecognized\nanswer"])
        system = self.model.requests[0]["system_instruction"]
        for name in ("ds_search", "ds_fetch", "ds_ocr", "ds_vision"):
            self.assertIn("- " + name + " (built in)", system)
        self.assertNotIn(key, json.dumps(self.model.requests) + done.stderr)
        self.assertEqual([r["path"] for r in tools.requests], ["/search", "/fetch", "/ocr", "/responses"])
        for request in tools.requests:
            self.assertEqual(request["headers"]["authorization"], "Bearer " + key)
            self.assertNotIn("x-goog-api-key", request["headers"])
        search, fetch, ocr, vision = tools.requests
        self.assertEqual(json.loads(search["body"]), {"query": "Luau", "count": 1, "need_content": True})
        self.assertEqual(json.loads(fetch["body"]), {"url": "https://luau.org"})
        mime, boundary = ocr["headers"]["content-type"].split("; boundary=")
        self.assertEqual(mime, "multipart/form-data")
        self.assertNotIn(boundary.encode(), data)
        self.assertEqual(ocr["body"].count(b"--" + boundary.encode()), 3)
        self.assertIn(b'name="purpose"\r\n\r\nrich_layout_recognition\r\n', ocr["body"])
        self.assertIn(b'name="file"; filename="upload.gif"', ocr["body"])
        self.assertIn(b"\r\n\r\n" + data + b"\r\n", ocr["body"])
        self.assertEqual(vision["headers"]["content-type"], "application/json")
        body = json.loads(vision["body"])
        self.assertEqual(body["model"], "deepseek-flash")
        self.assertEqual(body["reasoning"], {"effort": "high"})
        image, question = body["input"][0]["content"]
        self.assertTrue(image["image_url"].startswith("data:image/gif;base64,"))
        self.assertEqual(question["text"], "Read it")

    def test_deepseek_resume_keeps_start_date_and_refreshes_project_notes(self):
        env = dict(HX_PROVIDER="deepseek", DEEPSEEK_API_KEY="test-deepseek", HX_DEEPSEEK_URL=self.model.url)
        message = {"type": "message", "role": "assistant", "content": [{"type": "output_text", "text": "done"}]}
        reply = (200, {"status": "completed", "output": [message]})
        self.overlay("")
        done = self.run_hx("go", script=[reply], **env)
        self.assertEqual(done.returncode, 0, done.stderr)
        logs = os.path.join(self.project, ".hx", "log")
        name, = [name for name in os.listdir(logs) if name.endswith(".json")]
        saved = json.loads(read(logs, name))
        self.assertIn("This session started on " + saved["started_on"], saved["system"])
        saved["system"] = saved["system"].replace("This session started on " + saved["started_on"],
                                                  "This session started on 2001-02-03")
        saved["started_on"] = "2001-02-03"
        with open(os.path.join(logs, name), "w") as f:
            json.dump(saved, f)
        resumed = self.run_hx("--resume", name, "again", script=[reply], **env)
        self.assertEqual(resumed.returncode, 0, resumed.stderr)
        self.assertEqual(self.model.requests[-1]["instructions"], saved["system"])
        with open(os.path.join(self.project, ".hx", "prompt.md"), "w") as f:
            f.write("Use the new build command.")
        updated = self.run_hx("--resume", "last", "again", script=[reply], **env)
        self.assertEqual(updated.returncode, 0, updated.stderr)
        prompt = self.model.requests[-1]["instructions"]
        self.assertIn("This session started on 2001-02-03", prompt)
        self.assertIn("Use the new build command.", prompt)

    def test_http_failure_keeps_url_secrets_out_of_the_session(self):
        self.overlay("")
        with socket.socket() as sock:
            sock.bind(("127.0.0.1", 0))
            address = f"127.0.0.1:{sock.getsockname()[1]}/check"
            with open(os.path.join(self.project, "target"), "w") as f:
                f.write(f"http://fakeuser:fakepass@{address}?token=fakequery#fakefragment")
            code = 'return ext("http").request((host.read("target")), {timeout=2})'
            done = self.run_hx("check connection", script=[call("lua", {"code": code}), say("finished")])
        self.assertEqual(done.returncode, 0, done.stderr)
        self.assertIn(f"http.request http://{address}: curl exited with status 7", self.tool_results()[0])
        logs = os.path.join(self.project, ".hx", "log")
        name, = [name for name in os.listdir(logs) if name.endswith(".json")]
        transcript = done.stderr + done.stdout + json.dumps(self.model.requests) + read(logs, name)
        for secret in ("fakeuser", "fakepass", "fakequery", "fakefragment"):
            self.assertNotIn(secret, transcript)

    def test_deepseek_effort_mapping(self):
        env = dict(HX_PROVIDER="deepseek", DEEPSEEK_API_KEY="test-deepseek", HX_DEEPSEEK_URL=self.model.url)
        message = {"type": "message", "role": "assistant", "content": [{"type": "output_text", "text": "done"}]}
        reply = (200, {"status": "completed", "output": [message]})
        for requested, expected in (("minimal", "low"), ("low", "low"), ("medium", "high"), ("high", "high"),
                                    ("xhigh", "high"), ("max", "max"), ("ultra", "max")):
            with self.subTest(effort=requested):
                done = self.run_hx("--effort", requested, "go", script=[reply], **env)
                self.assertEqual(done.returncode, 0, done.stderr)
                self.assertEqual(self.model.requests[-1]["reasoning"], {"effort": expected})
        saved = self.run_hx("config", "-l", "--effort", "max")
        self.assertEqual(saved.returncode, 0, saved.stderr)
        done = self.run_hx("go", script=[reply], **env)
        self.assertEqual(done.returncode, 0, done.stderr)
        self.assertEqual(self.model.requests[-1]["reasoning"], {"effort": "max"})
        refused = self.run_hx("go", HX_PROVIDER="gemini")
        self.assertEqual(refused.returncode, 2)
        self.assertIn("--effort max", refused.stderr)

    def test_deepseek_session(self):
        url = self.model.url.removesuffix("/v1/interactions") + "/responses"
        env = dict(HX_PROVIDER="deepseek", DEEPSEEK_API_KEY="test-deepseek", HX_DEEPSEEK_URL=url,
                   HX_VERTEX_PROJECT="other", HX_VERTEX_TOKEN="other-token")
        usage = {"input_tokens": 20, "input_tokens_details": {"cached_tokens": 5},
                 "output_tokens": 8, "output_tokens_details": {"reasoning_tokens": 6}}
        thought = {"type": "reasoning", "content": [{"type": "reasoning_text", "text": "fixture"}]}
        code = "assert(not host.env('DEEPSEEK_API_KEY')) return 6 * 7"
        asked = {"type": "function_call", "name": "lua", "call_id": "first", "arguments": json.dumps({"code": code})}
        second = dict(asked, call_id="second", arguments=json.dumps({"code": "return 9"}))
        message = {"type": "message", "role": "assistant", "content": [{"type": "output_text", "text": "done"}]}
        self.overlay("M.max_output_tokens = 2048")
        done = self.run_hx("--workflow", "rpi", "go", script=[
            (200, {"status": "completed", "output": [thought, asked, second], "usage": usage}),
            (200, {"status": "completed", "output": [thought, message], "usage": usage})], **env)
        self.assertEqual(done.returncode, 0, done.stderr)
        self.assertEqual(done.stdout, "done\n")
        self.assertIn("2 replies, 40 tokens in (10 read from cache), 16 out", done.stderr)
        self.assertEqual(self.model.paths, ["/responses"] * 2)
        first, followup = self.model.requests
        self.assertEqual(first["instructions"], followup["instructions"])
        self.assertLess(first["instructions"].index("# Extensions"), first["instructions"].index("This session started"))
        self.assertEqual(first["tools"], followup["tools"])
        self.assertEqual(first["input"], followup["input"][:len(first["input"])])
        for body, headers in zip(self.model.requests, self.model.headers):
            self.assertEqual(headers["authorization"], "Bearer test-deepseek")
            self.assertNotIn("x-goog-api-key", headers)
            self.assertEqual(body["model"], "deepseek-flash")
            self.assertEqual(body["reasoning"], {"effort": "high"})
            self.assertEqual(body["max_output_tokens"], 2048)
            self.assertTrue(body["instructions"])
            self.assertEqual(body["tools"][0]["name"], "lua")
            self.assertEqual(body["tools"][0]["type"], "function")
            self.assertEqual(body["tools"][0]["parameters"]["required"], ["code"])
            self.assertNotIn("previous_response_id", body)
        history = [{"type": "message", "role": "user", "content": [{"type": "input_text", "text": "go"}]},
                   thought, asked, second,
                   {"type": "function_call_output", "call_id": "first", "output": [{"type": "input_text", "text": "42"}]},
                   {"type": "function_call_output", "call_id": "second", "output": [{"type": "input_text", "text": "9"}]}]
        self.assertEqual(self.model.requests[1]["input"], history)
        resumed = self.run_hx("--resume", "last", "--effort", "low", "--model", "deepseek-v4-pro", "again",
                              script=[(200, {"status": "completed", "output": [message]})], **env)
        self.assertEqual(resumed.returncode, 0, resumed.stderr)
        last = self.model.requests[-1]
        self.assertEqual(last["model"], "deepseek-v4-pro")
        self.assertEqual(last["reasoning"], {"effort": "low"})
        self.assertEqual(last["input"][:-1], history + [thought, message])

    def test_deepseek_worker_finishes_on_validated_submission(self):
        self.overlay("""
M.tools = {{
    name = "submit",
    description = "Record a proposal",
    parameters = { type = "object", properties = { id = { type = "string" } }, required = { "id" } },
    finish_worker = true,
    run = function(args)
        if args.id == "write" then assert(host.write("receipt", args.id)) end
        return "accepted " .. args.id
    end,
}}
function M.main()
    local worker = M.agent("trial", { allowance = { requests = 1 } })
    local first = worker:send("one"):wait()
    assert(first.text == "accepted one" and first.usage.requests == 1 and first.usage.output == 8)
    assert(worker:send("two"):wait().text == "accepted two")
    local staged = M.agent("staged", {
        workspace = { files = {} }, artifacts = { "receipt" }, allowance = { requests = 1 },
    })
    assert(staged:send("missing"):wait().kind == "failed")
    assert(staged:send("write"):wait().artifacts.receipt == "write")
    return 0
end
""")
        url = self.model.url.removesuffix("/v1/interactions") + "/responses"
        def submission(name):
            call = dict(type="function_call", name="submit", call_id=name, arguments=json.dumps(dict(id=name)))
            return 200, dict(status="completed", output=[call], usage=dict(input_tokens=20, output_tokens=8))
        done = self.run_hx("go", script=[submission(name) for name in ("one", "two", "missing", "write")],
                           HX_PROVIDER="deepseek", DEEPSEEK_API_KEY="test-deepseek", HX_DEEPSEEK_URL=url)
        self.assertEqual(done.returncode, 0, done.stderr)
        self.assertEqual(len(self.model.requests), 4)
        history = self.model.requests[1]["input"]
        self.assertEqual([step["type"] for step in history],
                         ["message", "function_call", "function_call_output", "message"])
        self.assertEqual(history[2]["output"][0]["text"], "accepted one")
        self.assertNotIn("finish_worker", self.model.requests[0]["tools"][0])

    def test_deepseek_requires_its_own_key(self):
        done = self.run_hx("go", HX_PROVIDER="deepseek", DEEPSEEK_API_KEY="")
        self.assertEqual(done.returncode, 2, done.stderr)
        self.assertIn("DEEPSEEK_API_KEY", done.stderr)
        self.assertFalse(self.model.requests)

    def test_vertex_session(self):
        signed = {"functionCall": {"name": "lua", "args": {
            "code": "assert(not host.env('HX_VERTEX_TOKEN')) return 6 * 7"}}, "thoughtSignature": "c2ln"}
        usage = {"promptTokenCount": 10, "cachedContentTokenCount": 4, "candidatesTokenCount": 3, "thoughtsTokenCount": 2}
        done = self.run_hx("go", HX_VERTEX_PROJECT="test-project", HX_VERTEX_TOKEN="secret",
                           HX_VERTEX_BASE_URL=self.model.url.removesuffix("/v1/interactions"), GEMINI_API_KEY="",
                           script=[
                               (200, [{"candidates": [{"content": {"parts": [signed]}, "finishReason": "STOP"}],
                                       "usageMetadata": usage}]),
                               (200, [{"candidates": [{"content": {"parts": [{"text": "forty-"}]}}]},
                                      {"candidates": [{"content": {"parts": [{"text": "two"}]}, "finishReason": "STOP"}],
                                       "usageMetadata": usage}])])
        self.assertEqual(done.returncode, 0, done.stderr)
        self.assertEqual(done.stdout, "forty-two\n")
        self.assertIn("[2 replies, 20 tokens in (8 read from cache), 10 out]", done.stderr)
        self.assertEqual(self.model.paths, [
            "/v1/projects/test-project/locations/global/publishers/google/models/gemini-helium:streamGenerateContent"] * 2)
        for headers in self.model.headers:
            self.assertEqual(headers["authorization"], "Bearer secret")
            self.assertNotIn("x-goog-api-key", headers)
        sent = self.model.requests[1]
        self.assertEqual(sent["tools"][0]["functionDeclarations"][0]["name"], "lua")
        self.assertEqual(sent["generationConfig"]["thinkingConfig"]["thinkingLevel"], "HIGH")
        self.assertEqual(sent["contents"], [
            {"role": "user", "parts": [{"text": "go"}]},
            {"role": "model", "parts": [signed]},
            {"role": "user", "parts": [{"functionResponse": {"name": "lua", "response": {"output": "42"}}}]}])

    def test_vertex_requires_its_own_token(self):
        done = self.run_hx("go", HX_VERTEX_PROJECT="test-project")
        self.assertEqual(done.returncode, 2, done.stderr)
        self.assertIn("HX_VERTEX_TOKEN", done.stderr)
        self.assertFalse(self.model.requests)

    def agents_model(self, scripts):
        model = Model()
        self.addCleanup(model.server_close)
        self.addCleanup(model.shutdown)
        model.answer = agent_answers(scripts)
        return model

    def test_a_copy_agent_works_apart_and_hands_back_a_patch(self):
        os.makedirs(os.path.join(self.project, ".hx"))
        for name, body in [("src.txt", "old\n"), (".gitignore", "build/\n")]:
            with open(os.path.join(self.project, name), "w") as f:
                f.write(body)
        lead_file = os.path.join(self.project, "src.txt")
        self.model.answer = agent_answers({
            "change it": [call("bash", {"command": f"pwd; echo new > src.txt; echo add > added.txt; mkdir build; "
                                                   f"echo junk > build/out; echo no > {lead_file} || echo refused; "
                                                   f"cat {lead_file} || echo unreadable; echo git lists:; "
                                                   f"git ls-files --others --exclude-standard"}, "x1"),
                          say("changed")],
        })
        apply = ('local patch = host.copies .. "/x-1.patch"; local before = host.read("src.txt"); '
                 'local applied = host.sh({ "git", "apply", patch }); '
                 'return before .. "|" .. applied.code .. "|" .. host.read("src.txt")')
        done = self.run_hx("--rw", os.path.join(self.root, "home", "..", "project"), "go", script=[
            call("lua", {"code": 'return agents({ { name = "x", task = "change it", copy = true } })'}, "c1"),
            call("lua", {"code": apply}, "c2"),
            say("taken"),
        ])
        self.assertEqual(done.returncode, 0, done.stderr)
        report, applied = self.tool_results([r for r in self.model.requests if task_of(r) == "go"])[:2]
        copies = os.path.join(self.home, ".cache", "hx", "copies")
        self.assertRegex(report, rf"\[its change, as a patch to added\.txt, src\.txt: ({re.escape(copies)}/project-\w+"
                                 r"/x-1\.patch); git apply \1 takes it into the project\]\n"
                                 r"\[left out of the patch, since git ignores them or they are hx's own: build/out\]\n"
                                 r"\[its conversation: \.hx/log/")
        self.assertEqual(applied, "old\n|0|new\n")
        self.assertEqual(read(self.project, "added.txt"), "add\n")
        self.assertFalse(os.path.exists(os.path.join(self.project, "build")))
        self.assertEqual(os.listdir(copies), [])
        agent = [r for r in self.model.requests if task_of(r) == "change it"]
        ran = self.tool_results(agent)[0]
        copy = ran.splitlines()[0]
        self.assertRegex(copy, rf"^{re.escape(copies)}/project-\w+/x-1$")
        self.assertIn("Permission denied", ran)
        self.assertIn("refused", ran)
        self.assertIn("unreadable", ran)
        listed = ran.split("git lists:")[1]
        self.assertIn("added.txt", listed)
        self.assertNotIn("build/out", listed)
        self.assertNotRegex(ran, r"(?m)^old$")
        self.assertIn("You are a coding agent working in your own copy of the project.", agent[0]["system_instruction"])
        self.assertNotIn(self.project, agent[0]["system_instruction"])
        self.assertNotIn(copy, agent[0]["system_instruction"])
        self.assertIn("# Working in a copy", agent[0]["system_instruction"])
        self.assertFalse(os.path.exists(copy))
        logged = re.search(r"its conversation: (\S+)\]", report).group(1)
        self.assertIn("change it", read(self.project, logged))

    def test_a_confined_child_reaches_around_the_project_but_not_into_it(self):
        outer = os.path.join(self.root, "outer")
        project = os.path.join(outer, "inner")
        os.makedirs(project)
        for path, body in [(os.path.join(outer, "beside.txt"), "beside"), (os.path.join(project, "secret.txt"), "secret")]:
            with open(path, "w") as f:
                f.write(body)
        os.symlink(project, os.path.join(outer, "link"))
        os.symlink(outer, os.path.join(outer, "up"))
        with open(os.path.join(project, "drive.luau"), "w") as f:
            f.write(f"""
local apart = host.env("TMPDIR") .. "/apart"
host.sh({{ "mkdir", "-p", apart }})
host.spawn({{ cwd = apart }}, function()
    return table.concat({{ tostring(host.read("{outer}/beside.txt")), tostring(host.read("{project}/secret.txt")),
        tostring(host.read("{outer}/link/secret.txt")), tostring(host.read("{outer}/up/inner/secret.txt")) }}, "|")
end)
print(select(3, host.wait(10)))
""")
        done = subprocess.run([HX, "--ro", outer, "--run", "drive.luau"], cwd=project, env=self.env(),
                              capture_output=True, text=True, timeout=60)
        self.assertEqual(done.returncode, 0, done.stderr)
        self.assertEqual(done.stdout, "beside|nil|nil|nil\n")
        with open(os.path.join(project, "ancestor.luau"), "w") as f:
            f.write(f'local ok, why = pcall(host.spawn, {{ cwd = "{outer}" }}, function() end)\n'
                    'print(ok, why)\n')
        done = subprocess.run([HX, "--rw", outer, "--run", "ancestor.luau"], cwd=project, env=self.env(),
                              capture_output=True, text=True, timeout=60)
        self.assertEqual(done.returncode, 0, done.stderr)
        self.assertIn("false\thost.spawn: cwd must be outside the project", done.stdout)

    def test_a_copy_agent_keeps_its_way_of_working_and_rereads_what_its_new_copy_holds(self):
        with open(os.path.join(self.project, "src.txt"), "w") as f:
            f.write("one\n")
        self.model.answer = agent_answers({
            "look": [call("read", {"path": "src.txt"}, "x1"), say("read it"),
                     call("write", {"path": "src.txt", "content": "three\n"}, "x2"), say("tried")],
        })
        switch = ('host.write("src.txt", "two\\n"); local _, why = pcall(agents, { { name = "x", task = "again", '
                  'copy = false } }); return tostring(why)')
        done = self.run_hx("go", script=[
            call("lua", {"code": 'return agents({ { name = "x", task = "look", copy = true } })'}, "c1"),
            call("lua", {"code": switch}, "c2"),
            call("lua", {"code": 'return agents({ { name = "x", task = "write it" } })'}, "c3"),
            say("ok"),
        ])
        self.assertEqual(done.returncode, 0, done.stderr)
        lead = self.tool_results([r for r in self.model.requests if task_of(r) == "go"])
        self.assertIn("agents: x works in a copy, as its first task set", lead[1])
        self.assertIn("[it changed nothing in its copy that a patch carries]", lead[2])
        agent = self.tool_results([r for r in self.model.requests if task_of(r) == "look"])
        self.assertIn("one", agent[0])
        self.assertIn("write: src.txt has changed since you last read or wrote it", agent[-1])
        self.assertEqual(read(self.project, "src.txt"), "two\n")

    def test_copy_agents_keep_one_system_prompt_across_runs_and_siblings(self):
        with open(os.path.join(self.project, "src.txt"), "w") as f:
            f.write("one\n")
        self.model.answer = agent_answers({
            "first": [say("done one"), say("done two")],
            "sibling": [say("done sibling")],
        })
        done = self.run_hx("go", script=[
            call("lua", {"code": 'return agents({ { name = "x", task = "first", copy = true }, '
                                 '{ name = "y", task = "sibling", copy = true } })'}, "c1"),
            call("lua", {"code": 'host.write("added.txt", "new\\n"); '
                                 'return agents({ { name = "x", task = "follow up" } })'}, "c2"),
            say("ok"),
        ])
        self.assertEqual(done.returncode, 0, done.stderr)
        x_reqs = [r for r in self.model.requests if task_of(r) == "first"]
        y_reqs = [r for r in self.model.requests if task_of(r) == "sibling"]
        self.assertEqual(len(x_reqs), 2)
        self.assertEqual(len(y_reqs), 1)
        self.assertEqual(x_reqs[0]["system_instruction"], y_reqs[0]["system_instruction"])
        self.assertEqual(x_reqs[0]["system_instruction"], x_reqs[1]["system_instruction"])

    def test_shared_agent_reuses_leads_base_prompt_after_files_change(self):
        with open(os.path.join(self.project, "src.txt"), "w") as f:
            f.write("one\n")
        self.model.answer = agent_answers({
            "check": [say("checked")],
        })
        done = self.run_hx("go", script=[
            call("lua", {"code": 'host.write("later.txt", "new\\n"); '
                                 'return agents({ { name = "s", task = "check" } })'}, "c1"),
            say("ok"),
        ])
        self.assertEqual(done.returncode, 0, done.stderr)
        lead_reqs = [r for r in self.model.requests if task_of(r) == "go"]
        shared_reqs = [r for r in self.model.requests if task_of(r) == "check"]
        self.assertEqual(len(shared_reqs), 1)
        self.assertTrue(shared_reqs[0]["system_instruction"].startswith(lead_reqs[0]["system_instruction"]))
        self.assertNotIn("later.txt", shared_reqs[0]["system_instruction"])

    def test_a_copy_agents_patch_carries_a_file_git_tracks_though_it_is_ignored(self):
        for name, body in [(".gitignore", "*.cfg\n"), ("app.cfg", "old\n")]:
            with open(os.path.join(self.project, name), "w") as f:
                f.write(body)
        subprocess.run(["git", "init", "-q"], cwd=self.project, check=True)
        subprocess.run(["git", "add", "-f", ".gitignore", "app.cfg"], cwd=self.project, check=True)
        self.model.answer = agent_answers({"tune": [call("bash", {"command": "echo new > app.cfg"}, "x1"),
                                                    say("tuned")]})
        done = self.run_hx("go", script=[
            call("lua", {"code": 'return agents({ { name = "x", task = "tune", copy = true } })'}, "c1"),
            say("ok"),
        ])
        self.assertEqual(done.returncode, 0, done.stderr)
        report = self.tool_results([r for r in self.model.requests if task_of(r) == "go"])[0]
        self.assertIn("[its change, as a patch to app.cfg: ", report)
        self.assertNotIn("left out of the patch", report)

    def test_a_copy_agent_deletes_tracked_ignored_drops_untracked_and_keeps_utf8_names(self):
        for name, body in [(".gitignore", "*.cfg\n"), ("app.cfg", "old\n"), (":draft.cfg", "old\n"),
                           ("tên.txt", "before\n")]:
            with open(os.path.join(self.project, name), "w") as f:
                f.write(body)
        subprocess.run(["git", "init", "-q"], cwd=self.project, check=True)
        subprocess.run(["git", "update-index", "--add", ".gitignore", "app.cfg", ":draft.cfg", "tên.txt"],
                       cwd=self.project, check=True)
        self.model.answer = agent_answers({
            "first": [call("bash", {"command": "rm app.cfg && echo after > tên.txt"}, "x1"), say("done")],
            "second": [call("bash", {"command": "echo changed > app.cfg && echo changed > :draft.cfg"}, "y1"),
                       say("done")],
        })
        untrack = ('host.write("app.cfg", "edited\\n"); '
                   'host.sh({"git", "update-index", "--force-remove", "app.cfg", ":draft.cfg"}); '
                   'return agents({ { name = "y", task = "second", copy = true } })')
        done = self.run_hx("go", script=[
            call("lua", {"code": 'return agents({ { name = "x", task = "first", copy = true } })'}, "c1"),
            call("lua", {"code": untrack}, "c2"),
            say("ok"),
        ])
        self.assertEqual(done.returncode, 0, done.stderr)
        lead = self.tool_results([r for r in self.model.requests if task_of(r) == "go"])
        self.assertIn("[its change, as a patch to app.cfg, tên.txt: ", lead[0])
        self.assertNotIn("could not be read", lead[0])
        self.assertNotIn("left out of the patch", lead[0])
        self.assertIn("[it changed nothing in its copy that a patch carries]", lead[1])
        self.assertIn("[left out of the patch, since git ignores them or they are hx's own: :draft.cfg, app.cfg]",
                      lead[1])

    def test_copies_left_by_a_session_that_died_are_swept(self):
        copies = os.path.join(self.home, ".cache", "hx", "copies")
        old = time.time() - 120
        for name in ("dead", "fresh", "live"):
            os.makedirs(os.path.join(copies, name, "x-1"))
            if name != "fresh":
                os.utime(os.path.join(copies, name), (old, old))
        live = os.open(os.path.join(copies, "live"), os.O_RDONLY | os.O_DIRECTORY)
        self.addCleanup(os.close, live)
        fcntl.flock(live, fcntl.LOCK_EX)
        done = self.run_hx("go", script=[say("ok")])
        self.assertEqual(done.returncode, 0, done.stderr)
        self.assertEqual(sorted(os.listdir(copies)), ["fresh", "live"])

    def test_copies_go_in_the_temporary_directory_when_the_cache_cannot_hold_them(self):
        blocked = os.path.join(self.root, "not-a-directory")
        open(blocked, "w").close()
        with open(os.path.join(self.project, "where.luau"), "w") as f:
            f.write('print(host.copies)\nprint(host.env("TMPDIR"))\n')
        done = self.run_hx("--run", "where.luau", XDG_CACHE_HOME=blocked)
        self.assertEqual(done.returncode, 0, done.stderr)
        self.assertIn("hx: note: agents' copies of the project go in the temporary directory, since cannot create a "
                      f"directory in {blocked}/hx/copies", done.stderr)
        copies, tmpdir = done.stdout.splitlines()
        self.assertRegex(os.path.basename(copies), r"^hx-copies-\w{6}$")
        self.assertNotEqual(os.path.commonpath([copies, tmpdir]), tmpdir)
        quiet = self.run_hx("-q", "--run", "where.luau", XDG_CACHE_HOME=blocked)
        self.assertEqual((quiet.returncode, quiet.stderr), (0, ""))

    def test_agents_work_side_by_side_and_report_to_the_lead(self):
        os.makedirs(os.path.join(self.project, ".hx"))
        self.model.answer = agent_answers({
            "make a.txt": [call("bash", {"command": "echo a > a.txt; echo made a"}, "a1"), say("a.txt is made")],
            "make b.txt": [call("bash", {"command": "echo b > b.txt; echo made b"}, "b1"), say("b.txt is made")],
        })
        both_started = threading.Barrier(2)
        answer = self.model.answer

        def answer_together(request):
            if len(request["input"]) == 1 and task_of(request) != "go":
                try:
                    both_started.wait(timeout=10)
                except threading.BrokenBarrierError:
                    return 400, {"error": {"message": "the other agent never reached the model"}}
            return answer(request)

        self.model.answer = answer_together
        tasks = 'return agents({ { name = "a", task = "make a.txt" }, { name = "b", task = "make b.txt" } })'
        done = self.run_hx("--model", "carbon", "go", script=[call("lua", {"code": tasks}, "c1"), say("both are made")])
        self.assertEqual(done.returncode, 0, done.stderr)
        report = self.tool_results([r for r in self.model.requests if task_of(r) == "go"])[0]
        self.assertRegex(report, r"^\[agent a: done in \d+ s\]\n\[its conversation: \.hx/log/[\w-]+-sub-1\.json\]\na\.txt is made\n\n"
                         r"\[agent b: done in \d+ s\]\n\[its conversation: \.hx/log/[\w-]+-sub-2\.json\]\nb\.txt is made$")
        named = re.search(r"its conversation: (\S+)\]", report).group(1)
        self.assertIn("a.txt", read(self.project, named))
        self.assertEqual((read(self.project, "a.txt"), read(self.project, "b.txt")), ("a\n", "b\n"))
        agents = [r for r in self.model.requests if task_of(r) != "go"]
        self.assertEqual([len(r["input"]) for r in agents], [1, 1, 3, 3])
        for sent in agents:
            self.assertEqual(sent["model"], "gemini-4-carbon")
            self.assertIn("You are a coding agent working in", sent["system_instruction"])
            self.assertIn("You are one of several agents at work in this directory", sent["system_instruction"])
            self.assertIn("- bash(command", sent["tools"][0]["description"])
            self.assertNotIn("agents(tasks)", sent["tools"][0]["description"])
        self.assertEqual(agents[0]["system_instruction"], agents[1]["system_instruction"])
        lead = next(r for r in self.model.requests if task_of(r) == "go")
        self.assertIn("- agents(tasks) -> text", lead["tools"][0]["description"])
        self.assertNotIn("one of several agents", lead["system_instruction"])
        self.assertEqual(done.stdout, "both are made\n")
        for line in ("  agent a: make a.txt", "[a] bash echo a > a.txt; echo made a", "[a] a.txt is made",
                     "[b] b.txt is made"):
            self.assertIn(line + "\n", done.stderr)
        self.assertIn("[6 replies, 60 tokens in (0 read from cache), 30 out]", done.stderr)
        logs = sorted(os.listdir(os.path.join(self.project, ".hx", "log")))
        self.assertEqual([name.split("-", 3)[3] for name in logs if "-sub-" in name], ["sub-1.json", "sub-2.json"])
        first = json.loads(read(self.project, ".hx", "log", next(name for name in logs if "-sub-1" in name)))
        self.assertEqual(first["steps"][0], said("make a.txt"))
        self.assertEqual(first["steps"][-1], text("a.txt is made"))

    def test_work_sent_back_goes_to_the_agent_that_did_it(self):
        self.model.answer = agent_answers({"make a.txt": [say("made it"), say("now it is right")]})
        done = self.run_hx("go", script=[
            call("lua", {"code": 'return agents({ { name = "a", task = "make a.txt" } })'}, "c1"),
            call("lua", {"code": 'return agents({ { name = "a", task = "it is empty: fill it" } })'}, "c2"),
            say("ok")])
        self.assertEqual(done.returncode, 0, done.stderr)
        first, second = self.tool_results()
        self.assertRegex(first, r"^\[agent a: done in \d+ s\]\nmade it$")
        self.assertRegex(second, r"^\[agent a: done in \d+ s\]\nnow it is right$")
        asked = [r for r in self.model.requests if "one of several agents" in r["system_instruction"]]
        self.assertEqual([r["model"] for r in asked], ["gemini-4-helium"] * 2)
        self.assertEqual(asked[1]["input"], [said("make a.txt"), text("made it"), said("it is empty: fill it")])
        self.assertIn("[5 replies, 50 tokens in", done.stderr)

    def test_agent_before_finish_sends_feedback_to_the_worker(self):
        self.overlay("""
M.agent_finish_feedback = "Worker check: %s"
M.agent_before_finish = function(reply, words)
    if words == "draft" then
        return "Call submit."
    end
end
""")
        self.model.answer = agent_answers({"subtask": [say("draft"), say("done")]})
        tasks = 'return agents({ { name = "a", task = "subtask" } })'
        done = self.run_hx("go", script=[call("lua", {"code": tasks}), say("lead done")])
        self.assertEqual((done.returncode, done.stdout), (0, "lead done\n"), done.stderr)
        agents = [r for r in self.model.requests if "one of several agents" in r["system_instruction"]]
        self.assertEqual(len(agents), 2)
        self.assertEqual(agents[1]["input"][1:], [text("draft"), said("Worker check: Call submit.")])
        self.assertEqual(done.stdout, "lead done\n")

    def test_stage_hooks_run_for_the_lead_but_not_for_subagents(self):
        self.overlay("""
function M.before_turn(task)
    return "Hook context for " .. task
end
function M.before_finish(reply)
    host.log("Completion check: " .. reply.steps[1].content[1].text)
end
""")
        self.model.answer = agent_answers({"subtask": [say("agent done")]})
        tasks = 'return agents({ { name = "a", task = "subtask" } })'
        done = self.run_hx("go", script=[call("lua", {"code": tasks}), say("lead done")])
        self.assertEqual((done.returncode, done.stdout), (0, "lead done\n"), done.stderr)
        lead, agent, _ = self.model.requests
        self.assertEqual(lead["input"], [said("go", "Hook context for go")])
        self.assertEqual(agent["input"], [said("subtask")])
        self.assertIn("Completion check: lead done", done.stderr)
        self.assertNotIn("Completion check: agent done", done.stderr)

    def test_a_lead_that_answers_while_its_agents_work_is_told_to_wait(self):
        os.makedirs(os.path.join(self.project, ".hx"))
        with open(os.path.join(self.project, ".hx", "loop.luau"), "w") as f:
            f.write('local M = host.load(host.default_loop, "=loop")()\nM.agent_wait = 0.3\nreturn M\n')
        self.model.answer = agent_answers({
            "make late.txt": [call("bash", {"command": "sleep 2; echo late > late.txt"}, "a1"), say("late.txt is made")]})
        done = self.run_hx("go", script=[
            call("lua", {"code": 'return agents({ { name = "slow", task = "make late.txt" } })'}, "c1"),
            say("All done."),
            call("lua", {"code": "host.sleep(3) return agents()"}, "c2"),
            say("Now it is.")])
        self.assertEqual(done.returncode, 0, done.stderr)
        lead = [r for r in self.model.requests if "one of several agents" not in r["system_instruction"]]
        still, report = self.tool_results(lead)
        self.assertRegex(still, r"^\[agent slow: still at work, \d+ s so far\]\n\n"
                         r"agents\(\) with no tasks waits for the agents still at work\.$")
        self.assertEqual(lead[2]["input"][-1], said(
                         "Your last reply was not shown to the user because your agents are still at work: slow. What "
                         "they are doing ends half done when this session does. Wait for their reports with agents(), "
                         "check the work, then write your final reply. If you mean to stop without them, write your "
                         "final reply again in full and say so."))
        self.assertRegex(report, r"^\[agent slow: done in \d+ s\]\n\[its conversation: \.hx/log/[\w-]+-sub-1\.json\]\nlate\.txt is made$")
        self.assertEqual(read(self.project, "late.txt"), "late\n")
        self.assertEqual(done.stdout, "Now it is.\n")
        self.model.requests.clear()
        self.model.answer = agent_answers({
            "wait": [call("bash", {"command": "echo $$ > agent.pid; sleep 300"}, "a1"), say("never")]})
        done = self.run_hx("go", script=[
            call("lua", {"code": 'local told = agents({ { name = "slow", task = "wait" } })\n'
                                 'while not host.read("agent.pid") do host.sleep(0.05) end\nreturn told'}, "c1"),
            say("Stopping."), say("Stopping without it.")])
        self.assertEqual(done.returncode, 0, done.stderr)
        self.assertEqual(done.stdout, "Stopping without it.\n")
        self.assert_gone(int(read(self.project, "agent.pid")))

    def test_before_finish_withholds_a_draft_while_agents_work(self):
        self.overlay("""
M.agent_wait = 0
function M.before_finish(reply)
    host.log("Completion check: " .. reply.steps[1].content[1].text)
end
""")
        self.model.answer = agent_answers({"wait": [("hang", 30)]})
        done = self.run_hx("go", script=[
            call("lua", {"code": 'return agents({ { name = "slow", task = "wait" } })'}),
            say("Unchecked draft."), say("Accepted reply.")])
        self.assertEqual((done.returncode, done.stdout), (0, "Accepted reply.\n"), done.stderr)
        self.assertIn("Completion check: Accepted reply.", done.stderr)
        self.assertNotIn("Completion check: Unchecked draft.", done.stderr)
        lead = [request for request in self.model.requests if task_of(request) == "go"]
        self.assertIn("your agents are still at work: slow.", lead[-1]["input"][-1]["content"][0]["text"])

    def test_a_stop_ends_the_agents_and_what_they_run(self):
        self.model.answer = agent_answers({
            "wait": [call("bash", {"command": "echo $$ > agent.pid; sleep 300"}, "a1"), say("never")]})
        self.model.script = [call("lua", {"code": 'return agents({ { name = "a", task = "wait" } })'}, "c1"), say("never")]
        process = subprocess.Popen([HX, "go"], cwd=self.project, env=self.env(), stdout=subprocess.PIPE, stderr=subprocess.PIPE)
        pid = self.wait_for_pid_file("agent.pid")
        process.send_signal(signal.SIGINT)
        process.communicate(timeout=20)
        self.assertEqual(process.returncode, 130)
        self.assert_gone(pid)

    def test_workflow_initializes_once_and_skill_reads_are_inert(self):
        directory = os.path.join(self.project, ".hx", "skills", "own")
        os.makedirs(directory)
        with open(os.path.join(directory, "SKILL.md"), "w") as f:
            f.write("---\nname: custom\ndescription: Test.\n---\nMy instructions.\n")
        init = os.path.join(directory, "init.luau")
        with open(init, "w") as f:
            f.write("""
return function(M)
    assert(not host.stat("initialized"))
    host.write("initialized", "yes")
    M.default_model = "gemini-4-carbon"
    M.before_finish = M.checks(M.before_finish, function(_, text)
        if text == "draft" then return "try again" end
    end)
end
""")
        done = self.run_hx("go", script=[call("lua", {"code": "return skill('custom')"}), say("ok")])
        self.assertEqual(done.returncode, 0, done.stderr)
        self.assertFalse(os.path.exists(os.path.join(self.project, "initialized")))
        self.assertIn("My instructions.", self.tool_results()[0])
        self.model.requests.clear()
        done = self.run_hx("--workflow=CUSTOM", "go", script=[say("draft"), say("final")])
        self.assertEqual((done.returncode, done.stdout), (0, "final\n"), done.stderr)
        self.assertEqual([r["model"] for r in self.model.requests], ["gemini-4-carbon"] * 2)
        self.assertIn("My instructions.", self.model.requests[0]["system_instruction"])
        self.assertIn("try again", self.model.requests[1]["input"][-1]["content"][0]["text"])
        with open(init, "w") as f:
            f.write("return {}")
        self.model.requests.clear()
        done = self.run_hx("--workflow", "custom", "go")
        self.assertEqual(done.returncode, 1, done.stderr)
        self.assertIn("must return an initializer function", done.stderr)
        self.assertEqual(self.model.requests, [])

    def test_agent_requests_survive_compaction(self):
        self.overlay("M.compact_at = 50")
        self.model.answer = agent_answers({"look": [say("checked")]})
        done = self.run_hx("go", script=[
            call("lua", {"code": 'r = agent("a"):send("look") return string.rep("x", 4000)'}, "c1"),
            call("lua", {"code": "return 1"}, "c2", input_tokens=100), say("SUMMARY"),
            call("lua", {"code": "return r:wait().text"}, "c3"), say("done")])
        self.assertEqual(done.returncode, 0, done.stderr)
        after = self.model.requests[-1]
        self.assertTrue(task_of(after).startswith("SUMMARY"), task_of(after))
        self.assertEqual(self.tool_results([after])[-1], "checked")

    def test_agent_permission_restart_names_interrupted_work(self):
        path = os.path.join(self.home, "private")
        with open(path, "w") as f:
            f.write("note")
        self.model.answer = agent_answers({"slow": [("hang", 30)]})
        self.model.script = [
            call("lua", {"code": 'a = agent("slow"):send("slow") return read(' + json.dumps(path) + ')'}, "read"),
            say("done"),
        ]
        with self.repl() as (master, expect, finish):
            os.write(master, b"start\n")
            expect(f'grant --ro "{path}"'.encode())
            os.write(master, b"y\n")
            finish()
        lead = [r for r in self.model.requests if task_of(r) == "start"]
        self.assertIn("interrupts outstanding requests: slow", json.dumps(lead[-1]["input"]))

    def test_workflow_config_and_model_precedence(self):
        self.assertEqual(self.run_hx("config", "-g", "--workflow", "rpi").returncode, 0)
        self.assertEqual(self.run_hx("config", "-l", "--model", "helium").returncode, 0)
        done = self.run_hx("go", script=[say("ok")])
        self.assertEqual(done.returncode, 0, done.stderr)
        self.assertEqual(self.model.requests[0]["model"], "gemini-4-helium")
        self.assertIn("follows the rpi workflow", self.model.requests[0]["system_instruction"])
        done = self.run_hx("--no-workflow", "go", script=[say("ok")])
        self.assertEqual(done.returncode, 0, done.stderr)
        self.assertNotIn("# Workflow", self.model.requests[1]["system_instruction"])
        done = self.run_hx("--workflow", "review", "go", script=[say("ok")])
        self.assertEqual(done.returncode, 0, done.stderr)
        self.assertIn("follows the review workflow", self.model.requests[2]["system_instruction"])

    def test_workflow_requests_survive_tool_calls_and_keep_their_own_models(self):
        self.model.answer = agent_answers({
            "look": [say("checked")],
            "change": [call("lua", {"code": 'write("new", "ok")'}, "edit"), say("done")],
        })
        done = self.run_hx("--workflow", "rpi", "go", script=[
            call("lua", {"code": 'a = agent("a"):send("look")\n'
                 'b = agent("b", {model="gemini-4-neon", effort="low", copy=true}):send("change")'}, "c1"),
            call("lua", {"code": 'local r = wait.all({a,b}) assert(a:wait() == r[1]) '
                 'assert(host.stat(r[2].patch)) return r[1].text .. "|" .. r[2].text'}, "c2"),
            say("ok"),
        ])
        self.assertEqual(done.returncode, 0, done.stderr)
        lead = [r for r in self.model.requests if task_of(r) == "go"]
        self.assertEqual(self.tool_results(lead)[-1], "checked|done")
        self.assertFalse(os.path.exists(os.path.join(self.project, "new")))
        self.assertEqual(lead[0]["model"], "gemini-4-carbon")
        workers = {task_of(r): r for r in self.model.requests if task_of(r) != "go"}
        self.assertEqual(workers["look"]["model"], "gemini-4-helium")
        self.assertEqual(workers["change"]["model"], "gemini-4-neon")
        self.assertEqual(workers["change"]["generation_config"]["thinking_level"], "low")
        self.assertNotIn("follows the rpi workflow", workers["look"]["system_instruction"])

    def test_rpi_leads_on_carbon_by_the_rpi_skill(self):
        done = self.run_hx("--workflow", "rpi", "go", script=[say("ok")])
        self.assertEqual(done.returncode, 0, done.stderr)
        sent = self.model.requests[0]
        self.assertEqual(sent["model"], "gemini-4-carbon")
        system = sent["system_instruction"]
        self.assertIn("This session follows the rpi workflow, whatever the task", system)
        body = read(REPO, "lua", "skills", "rpi", "SKILL.md").split("---\n", 2)[2].strip()
        self.assertTrue(system.endswith("[skill rpi, built into hx. Every path in it is the project's.]\n\n" + body))
        self.assertIn("  skill rpi\n", done.stderr)
        done = self.run_hx("--model", "neon", "--workflow", "rpi", "go", script=[say("ok")])
        self.assertEqual(self.model.requests[1]["model"], "gemini-4-neon")
        self.assertIn("follows the rpi workflow", self.model.requests[1]["system_instruction"])
        done = self.run_hx("go", script=[call("lua", {"code": "return skill('rpi')"}, "c1"), say("ok")])
        self.assertNotIn("follows the rpi workflow", self.model.requests[2]["system_instruction"])
        self.assertIn("\n- rpi (built in): The rpi workflow (research, plan, implement).", self.model.requests[2]["system_instruction"])
        self.assertEqual(self.tool_results()[0], "[skill rpi, built into hx. Every path in it is the project's.]\n\n" + body)
        for args in (["--workflow", "rpi", "--run", "s.luau"], ["--workflow", "rpi", "--init"], ["--init", "--workflow", "rpi"]):
            done = self.run_hx(*args)
            self.assertEqual(done.returncode, 2, done.stderr)
            self.assertIn("--workflow leads the agent on a task", done.stderr)
        done = self.run_hx("--no-workflow=carbon", "go")
        self.assertEqual((done.returncode, done.stderr), (2, "hx: --no-workflow takes no value\n"))

    def test_the_rpi_lead_s_agents_do_not_get_the_workflow_and_a_project_s_own_takes_its_place(self):
        os.makedirs(os.path.join(self.project, ".hx", "skills", "rpi"))
        with open(os.path.join(self.project, ".hx", "skills", "rpi", "SKILL.md"), "w") as f:
            f.write("---\nname: rpi\ndescription: This project's way.\n---\nPlan twice.\n")
        self.model.answer = agent_answers({"do it": [say("did it")]})
        done = self.run_hx("--workflow", "rpi", "go", script=[
            call("lua", {"code": 'return agents({ { name = "a", task = "do it" } })'}, "c1"), say("ok")])
        self.assertEqual(done.returncode, 0, done.stderr)
        lead = [r for r in self.model.requests if task_of(r) == "go"]
        self.assertEqual([r["model"] for r in lead], ["gemini-4-helium"] * 2)
        system = lead[0]["system_instruction"]
        self.assertTrue(system.endswith("Plan twice."), system[-200:])
        self.assertNotIn("# rpi: research, plan, implement", system)
        self.assertEqual(lead[1]["system_instruction"], system)
        sent = next(r for r in self.model.requests if task_of(r) == "do it")
        self.assertEqual(sent["model"], "gemini-4-helium")
        agent = sent["system_instruction"]
        self.assertNotIn("follows the rpi workflow", agent)
        self.assertNotIn("Plan twice.", agent)
        self.assertIn("- rpi: This project's way.", agent)
        with open(os.path.join(self.project, ".hx", "loop.luau"), "w") as f:
            f.write('local M = host.load(host.default_loop, "=loop")()\nM.workflow = "rpi"\nreturn M\n')
        self.model.requests.clear()
        self.model.answer = agent_answers({"do it": [say("did it")]})
        done = self.run_hx("go", script=[
            call("lua", {"code": 'return agents({ { name = "a", task = "do it" } })'}, "c1"), say("ok")])
        self.assertEqual(done.returncode, 0, done.stderr)
        self.assertEqual({(task_of(r), r["model"]) for r in self.model.requests},
                         {("go", "gemini-4-helium"), ("do it", "gemini-4-helium")})
        with open(os.path.join(self.project, ".hx", "loop.luau"), "w") as f:
            f.write('local M = host.load(host.default_loop, "=loop")()\nM.workflow = "missing"\nreturn M\n')
        done = self.run_hx("go")
        self.assertEqual(done.returncode, 1)
        self.assertIn("hx: the workflow missing needs a skill of that name, and there is none", done.stderr)

    def test_climb_workflow_leads_init_run_and_isolates_workers(self):
        with open(os.path.join(self.project, "eval.py"), "w") as f:
            f.write("import os, solution\nassert os.environ.get('CLIMB_VERIFY') == '1'\nprint('SCORE:', solution.val())\n")
        with open(os.path.join(self.project, "solution.py"), "w") as f:
            f.write("def val():\n    return 100\n")
        project_plan = os.path.join(self.project, ".hx", "climb", "plan.json")
        lead_turns = [
            call("lua", {"code": (
                'climb.init({ goal = "Minimize val", keep = { "solution.py" }, '
                'eval = "python3 eval.py", direction = "minimize", unit = "pts" })\n'
                'return climb.run({ workers = 1, max_legs = 2, referee = false, apply = true })'
            )}, "c1"),
            call("lua", {"code": 'return climb.eval("workspace")'}, "c2"),
            say("climbed to 42"),
        ]
        leg_state = {"calls": 0}

        def answer(request):
            system = request.get("system_instruction", "")
            task = task_of(request)
            if system == "Respond with ONLY valid JSON.":
                return say('{"target": 50, "direction": "below", "hint": "Go below 50."}')
            if task == "climb it":
                return lead_turns.pop(0)
            leg_state["calls"] += 1
            if "current verified score: 100" in task:
                if leg_state["calls"] == 1:
                    code = (
                        f'assert(agents == nil and climb == nil, "lead controls leaked")\n'
                        f'assert(host.read({json.dumps(project_plan)}) == nil, "worker escaped sandbox")\n'
                        f'write("scratch.py", "x=1")\n'
                        f'write("solution.py", "def val():\\n    return 70\\n")\n'
                        f'return climb_eval()\n'
                    )
                    return call("lua", {"code": code}, "w1")
                return say("leg 1 done")
            if "current verified score: 70" in task and "below 50" in task:
                if leg_state["calls"] == 3:
                    code = (
                        'assert(host.stat("scratch.py") == nil, "scratch leaked across reset")\n'
                        'write("solution.py", "def val():\\n    return 42\\n")\n'
                        'return climb_eval()\n'
                    )
                    return call("lua", {"code": code}, "w2")
                return say("leg 2 done")
            return say("done")

        self.model.answer = answer
        done = self.run_hx("--workflow", "climb", "climb it")
        self.assertEqual(done.returncode, 0, done.stderr)
        self.assertIn("climbed to 42", done.stdout)
        with open(os.path.join(self.project, "solution.py")) as f:
            self.assertIn("42", f.read())
        self.assertFalse(os.path.exists(os.path.join(self.project, "scratch.py")))
        self.assertTrue(os.path.exists(project_plan))
        lead_reqs = [r for r in self.model.requests if task_of(r) == "climb it"]
        self.assertIn("follows the climb workflow", lead_reqs[0]["system_instruction"])
        worker_reqs = [r for r in self.model.requests if "Submission file(s):" in task_of(r)]
        self.assertGreaterEqual(len(worker_reqs), 2)
        for req in worker_reqs:
            self.assertNotIn("follows the climb workflow", req["system_instruction"])

    def test_board_workflow_coordinates_peers_and_guards_isolated_workers(self):
        lead_turns = [
            call("lua", {"code": (
                "local a = agent('alpha'):send('ROLE:alpha')\n"
                "local b = agent('beta'):send('ROLE:beta')\n"
                "local iso = agent('iso', { copy = true }):send('ROLE:iso')\n"
                "local res = wait.all({ a, b, iso }, 30)\n"
                "assert(res ~= nil and #res == 3, 'workers timed out')\n"
                "for _, r in res do assert(r.kind == 'completed', r.report) end\n"
                "return json.encode({ status = board.status(), pin = board.pins('contract') })"
            )}, "lead-1"),
            say("board coordinated"),
        ]
        state = {"alpha": 0, "beta": 0, "iso": 0}

        def answer(request):
            system = request.get("system_instruction", "")
            task = task_of(request)
            if task == "board it":
                return lead_turns.pop(0)
            if task == "ROLE:alpha":
                state["alpha"] += 1
                self.assertIn("# Shared message board", system)
                if state["alpha"] == 1:
                    return call("lua", {"code": (
                        "assert(board.claim('part_a', 'alpha scope').ok)\n"
                        "board.pin('contract', { version = 1 }, 'v1')\n"
                        "board.post('alpha-ready', { topic = 'sync' })\n"
                        "board.post('dm-to-beta', { to = 'beta' })\n"
                        "host.sleep(0.5)\n"
                        "return 'alpha-1'"
                    )}, "a-1")
                if state["alpha"] == 2:
                    return call("lua", {"code": "host.sleep(0.5) return 'alpha-2'"}, "a-2")
                return say("alpha done")
            if task == "ROLE:beta":
                state["beta"] += 1
                self.assertIn("# Shared message board", system)
                if state["beta"] == 1:
                    return call("lua", {"code": (
                        "assert(board.claim('part_b', 'beta scope').ok)\n"
                        "board.post('beta-ready', { topic = 'sync' })\n"
                        "host.sleep(0.5)\n"
                        "return 'beta-1'"
                    )}, "b-1")
                if state["beta"] == 2:
                    return call("lua", {"code": "host.sleep(0.5) return 'beta-2'"}, "b-2")
                return say("beta done")
            if task == "ROLE:iso":
                state["iso"] += 1
                if state["iso"] == 1:
                    return call("lua", {"code": (
                        "local ok, err = pcall(board.post, 'blocked')\n"
                        "assert(not ok and tostring(err):find('isolated worker', 1, true))\n"
                        "return 'iso-guarded'"
                    )}, "i-1")
                return say("iso done")
            return say("done")

        self.model.answer = answer
        done = self.run_hx("--workflow", "board", "board it")
        self.assertEqual(done.returncode, 0, done.stderr)
        self.assertIn("board coordinated", done.stdout)
        lead_reqs = [r for r in self.model.requests if task_of(r) == "board it"]
        self.assertIn("follows the board workflow", lead_reqs[0]["system_instruction"])
        gitignore_path = os.path.join(self.project, ".hx", "board", ".gitignore")
        self.assertTrue(os.path.exists(gitignore_path))
        with open(gitignore_path) as f:
            self.assertEqual(f.read(), "*\n")
        lead_tool = self.tool_results([r for r in self.model.requests if task_of(r) == "board it"])[0]
        self.assertIn('"messages":3', lead_tool)
        self.assertIn("alpha-ready", lead_tool)
        self.assertIn("beta-ready", lead_tool)
        self.assertNotIn("dm-to-beta", lead_tool)
        self.assertIn('"version":1', lead_tool)
        alpha_joined = "\n".join(self.tool_results([r for r in self.model.requests if task_of(r) == "ROLE:alpha"]))
        beta_joined = "\n".join(self.tool_results([r for r in self.model.requests if task_of(r) == "ROLE:beta"]))
        self.assertIn("beta-ready", alpha_joined)
        self.assertNotIn("alpha-ready", alpha_joined)
        self.assertIn("alpha-ready", beta_joined)
        self.assertIn("dm-to-beta", beta_joined)
        self.assertNotIn("beta-ready", beta_joined)

    def test_host_write_cas_and_board_tasks_trust_pins(self):
        done = self.run_hx("--workflow", "board", "cas it", script=[
            call("lua", {"code": (
                "local p = '.hx/cas_check.json'\n"
                "assert(host.write(p, 'v1', { create_only = true }) == true)\n"
                "local ok2, err2 = host.write(p, 'v2', { create_only = true })\n"
                "assert(ok2 == nil and tostring(err2):find('File exists', 1, true))\n"
                "local rev = assert(host.stat(p)).revision\n"
                "local ok3, err3 = host.write(p, 'v2', { expected_revision = '0:0:0:0:0:0:0' })\n"
                "assert(ok3 == nil and tostring(err3):find('revision mismatch', 1, true))\n"
                "assert(host.write(p, 'v2', { expected_revision = rev }) == true)\n"
                "assert(board.task_add('t1', 'step 1').ok)\n"
                "assert(board.task_add('t2', 'step 2', { blocked_by = { 't1' } }).ok)\n"
                "assert(board.task_claim('t2', 'early').reason == 'blocked')\n"
                "assert(board.task_claim('t1', 'run').ok)\n"
                "assert(board.task_done('t1', 'ok').ok)\n"
                "local ready = board.task_ready()\n"
                "assert(#ready == 1 and ready[1].id == 't2')\n"
                "local pin = board.pin('spec', { v = 1 }, 'checked', { verified = true })\n"
                "assert(pin.verified == true and pin.provenance == 'lead' and pin.revision ~= nil)\n"
                "assert(not pcall(board.pin, 'spec', { v = 2 }, 'stale', { expected_rev = '0:0:0:0:0:0:0' }))\n"
                "return 'cas-ok'"
            )}, "cas-1"),
            say("cas verified"),
        ])
        self.assertEqual(done.returncode, 0, done.stderr)
        self.assertIn("cas verified", done.stdout)
        self.assertEqual(self.tool_results()[0], "cas-ok")

    def test_climb_enforces_eval_network_env_and_concurrency_cap(self):
        overlap_log = os.path.join(self.project, "eval_overlap.log")
        with open(os.path.join(self.project, "eval.py"), "w") as f:
            f.write(
                "import os, socket, sys, time, solution\n"
                "assert os.environ.get('CUSTOM_TAG') == 'ok', os.environ.get('CUSTOM_TAG')\n"
                "assert os.environ.get('CLIMB_VERIFY') == '1', os.environ.get('CLIMB_VERIFY')\n"
                "try:\n"
                "    s = socket.socket(socket.AF_INET, socket.SOCK_STREAM)\n"
                "    s.close()\n"
                "    print('NET_LEAK', file=sys.stderr)\n"
                "    sys.exit(2)\n"
                "except OSError:\n"
                "    pass\n"
                "log_path = os.environ['OVERLAP_LOG']\n"
                "with open(log_path, 'a') as lf:\n"
                "    lf.write(f'S {time.monotonic():.4f}\\n')\n"
                "    lf.flush()\n"
                "time.sleep(0.35)\n"
                "with open(log_path, 'a') as lf:\n"
                "    lf.write(f'E {time.monotonic():.4f}\\n')\n"
                "    lf.flush()\n"
                "print('SCORE:', solution.val())\n"
            )
        with open(os.path.join(self.project, "solution.py"), "w") as f:
            f.write("def val():\n    return 10\n")

        seen = {"worker_evals": 0}

        def answer(request):
            task = task_of(request)
            if "Submission file(s):" in task:
                if "EVAL_DONE" not in json.dumps(request.get("input", [])):
                    seen["worker_evals"] += 1
                    return call("lua", {"code": "local r = climb_eval(); print('EVAL_DONE ' .. tostring(r.score))"}, f"w{seen['worker_evals']}")
                return say("worker done")
            return say("done")

        self.model.answer = answer
        script = (
            'local loop = assert(host.load(host.default_loop, "=loop"))()\n'
            'local climb = assert(host.load(host.extensions._climb, "=hx/ext/_climb"))().bind(loop)\n'
            'loop.shell_network = false\n'
            f'climb.init({{ goal = "Minimize val", keep = {{ "solution.py" }}, '
            f'eval = "python3 eval.py", direction = "minimize", '
            f'eval_env = {{ CUSTOM_TAG = "ok", CLIMB_VERIFY = "spoofed", OVERLAP_LOG = {json.dumps(overlap_log)} }} }})\n'
            'local res = climb.run({ workers = 2, max_legs = 2, max_concurrent_evals = 1, referee = false, apply = false })\n'
            'assert(res.completed_legs == 2, "expected 2 completed legs")\n'
            'local leftover = 0\n'
            'for _, entry in host.list(host.copies) or {} do\n'
            '    local name = (entry:gsub("/$", ""))\n'
            '    if name:find("^verify%-") or name:find("^eval%-tmp%-") then\n'
            '        leftover += 1\n'
            '    end\n'
            'end\n'
            'assert(leftover == 0, "leftover eval temp dirs: " .. tostring(leftover))\n'
            'print("CLIMB_CAPS_OK")\n'
        )
        done = self.run_hx("--run", "-", stdin=script)
        self.assertEqual(done.returncode, 0, done.stderr + done.stdout)
        self.assertIn("CLIMB_CAPS_OK", done.stdout)
        with open(overlap_log) as lf:
            events = [ln.strip().split()[0] for ln in lf if ln.strip()]
        self.assertGreaterEqual(len(events), 6, events)
        self.assertEqual(events, ["S", "E"] * (len(events) // 2), f"evals overlapped: {events}")

    def test_the_model_is_helium_unless_another_is_named(self):
        show = ["--run", "-"]
        script = "print(host.model)"
        done = self.run_hx(*show, stdin=script)
        self.assertEqual(done.stdout, "gemini-4-helium\n", done.stderr)
        for alias in ("carbon", "argon", "neon", "helium"):
            done = self.run_hx("--model", alias, *show, stdin=script)
            self.assertEqual(done.stdout, f"gemini-4-{alias}\n", done.stderr)
        done = self.run_hx("--model", "gemini-3.6-flash", *show, stdin=script)
        self.assertEqual(done.stdout, "gemini-3.6-flash\n", done.stderr)

    def test_the_task_can_come_from_stdin(self):
        done = self.run_hx(stdin="line one\nline two\n", script=[say("ok")])
        self.assertEqual(done.returncode, 0, done.stderr)
        self.assertEqual(task_of(self.model.requests[0]), "line one\nline two")

    def test_no_task_is_an_error(self):
        done = self.run_hx(stdin="")
        self.assertEqual(done.returncode, 1)
        self.assertIn("no task", done.stderr)

    def test_no_input_fails_at_a_terminal_instead_of_waiting_for_a_person(self):
        master, slave = pty.openpty()
        try:
            done = subprocess.run([HX, "--no-input"], cwd=self.project, env=self.env(), stdin=slave,
                                  capture_output=True, text=True, timeout=60)
        finally:
            os.close(master)
            os.close(slave)
        self.assertEqual(done.returncode, 2)
        self.assertIn("--no-input forbids the prompt", done.stderr)
        self.assertEqual(self.model.requests, [])
        done = self.run_hx("--no-input", stdin="the task, piped\n", script=[say("ok")])
        self.assertEqual((done.returncode, done.stdout), (0, "ok\n"), done.stderr)
        self.assertEqual(task_of(self.model.requests[0]), "the task, piped")

    def test_help_and_version_go_to_stdout(self):
        done = self.run_hx("--help")
        self.assertEqual(done.returncode, 0, done.stderr)
        self.assertIn("examples:", done.stdout)
        self.assertIn("https://generativelanguage.googleapis.com/v1/interactions", done.stdout)
        self.assertEqual(done.stderr, "")
        done = self.run_hx("--version")
        self.assertEqual(done.returncode, 0, done.stderr)
        self.assertRegex(done.stdout, r"^hx \d+\.\d+\.\d+\n$")

    def test_a_misspelt_option_gets_a_suggestion(self):
        done = self.run_hx("--no-sandbx", "go")
        self.assertEqual(done.returncode, 2)
        self.assertIn("unknown option --no-sandbx; did you mean --no-sandbox?", done.stderr)
        self.assertIn("hx --help", done.stderr)
        self.assertEqual(self.model.requests, [])
        done = self.run_hx("--ro")
        self.assertEqual(done.returncode, 2)
        self.assertIn("--ro needs a value", done.stderr)
        done = self.run_hx("--quiet=yes", "go")
        self.assertEqual(done.returncode, 2)
        self.assertIn("--quiet takes no value", done.stderr)

    def test_y_is_an_alias_for_no_sandbox(self):
        done = self.run_hx("-y", "--run", "-", stdin="print(host.sandboxed)")
        self.assertEqual((done.returncode, done.stdout), (0, "false\n"), done.stderr)

    def test_model_flag_and_equals_form(self):
        done = self.run_hx("--model=from-flag", "go", script=[say("ok")])
        self.assertEqual(done.returncode, 0, done.stderr)
        self.assertEqual(self.model.requests[0]["model"], "from-flag")
        done = self.run_hx("--model", "second", "go", script=[say("ok")])
        self.assertEqual(self.model.requests[1]["model"], "second")

    def test_quiet_leaves_out_progress_but_not_the_answer(self):
        done = self.run_hx("-q", "go", script=[call("bash", {"command": "true"}), say("the answer")])
        self.assertEqual(done.returncode, 0, done.stderr)
        self.assertEqual(done.stdout, "the answer\n")
        self.assertEqual(done.stderr, "")
        loud = self.run_hx("go", script=[call("bash", {"command": "true"}), say("the answer")])
        self.assertIn("bash true", loud.stderr)

    def test_a_script_can_come_from_stdin(self):
        done = self.run_hx("--run", "-", "a", "-b", stdin="print(table.concat(host.args, ' '))")
        self.assertEqual((done.returncode, done.stdout), (0, "a -b\n"), done.stderr)

    def test_a_cut_off_reply_is_continued(self):
        done = self.run_hx("go", script=[say("part one", status="incomplete"), say("part two")])
        self.assertEqual(done.returncode, 0, done.stderr)
        self.assertEqual(done.stdout, "part one\npart two\n")
        self.assertIn("cut off", self.model.requests[1]["input"][-1]["content"][0]["text"])

    def test_a_cut_off_tool_call_does_not_run(self):
        done = self.run_hx("go", script=[call("bash", {"command": "touch ran.txt"}, status="incomplete"), say("ok")])
        self.assertEqual(done.returncode, 0, done.stderr)
        self.assertIn("cut off by the output limit", self.tool_results()[0])
        self.assertFalse(os.path.exists(os.path.join(self.project, "ran.txt")))

    def test_a_reply_that_runs_past_one_segment_is_continued_where_it_stopped(self):
        thought = {"type": "thought", "signature": "c2ln", "summary": []}
        status, first = reply([thought, text("Let me lo")], status="requires_continuation")
        first["continuation_token"] = "more"
        done = self.run_hx("go", script=[(status, first), reply([thought, text("ok."), use("bash", {"command": "touch ran.txt"})]),
                                         say("done")])
        self.assertEqual(done.returncode, 0, done.stderr)
        self.assertEqual(done.stdout, "Let me look.\ndone\n")
        self.assertTrue(os.path.exists(os.path.join(self.project, "ran.txt")))
        first_request, continued, after = self.model.requests
        self.assertEqual(continued.pop("continuation_token"), "more")
        self.assertEqual(continued, first_request)
        self.assertEqual([step["type"] for step in after["input"][1:]],
                         ["thought", "model_output", "thought", "model_output", "function_call", "function_result"])
        self.assertNotIn("cut off", json.dumps(after["input"]))

    def test_compaction_keeps_the_newest_turns_as_they_were(self):
        self.overlay("M.compact_at = 50")
        script = [call("bash", {"command": f"echo {i}"}, call_id=f"call_{i}") for i in range(1, 4)]
        script += [call("bash", {"command": "echo 4"}, call_id="call_4", input_tokens=100), say("SUMMARY"), say("done")]
        done = self.run_hx("go", script=script)
        self.assertEqual(done.returncode, 0, done.stderr)
        before, asked, after = self.model.requests[3:]
        self.assertEqual(asked["input"][:-1], before["input"])
        self.assertIn("## Next step", asked["input"][-1]["content"][0]["text"])
        resumed = after["input"][0]["content"][0]["text"]
        self.assertTrue(resumed.startswith("SUMMARY\n\nEarlier turns were replaced by the checkpoint above, written "
                                           "by you; the newest turns follow it as they were."), resumed)
        self.assertEqual([(step["type"], step.get("id") or step.get("call_id")) for step in after["input"][1:]],
                         [("function_call", "call_4"), ("function_result", "call_4")])

    def test_compaction_that_would_not_shrink_the_conversation_is_dropped(self):
        self.overlay("M.compact_at = 50")
        done = self.run_hx("go", script=[call("bash", {"command": "echo 1"}, input_tokens=100), say("x" * 5000),
                                         say("done")])
        self.assertEqual(done.returncode, 0, done.stderr)
        self.assertIn("the summary is no shorter than what it would replace", done.stderr)
        before, _, after = self.model.requests
        self.assertEqual(after["input"], before["input"] + after["input"][len(before["input"]):])
        self.assertEqual(len(after["input"]), 3)

    def test_a_failed_request_is_retried(self):
        done = self.run_hx("go", script=[(500, {"error": "busy"}), say("ok")])
        self.assertEqual(done.returncode, 0, done.stderr)
        self.assertEqual(len(self.model.requests), 2)
        self.assertEqual(self.model.requests[0], self.model.requests[1])

    def test_a_rate_limited_request_waits_as_long_as_the_server_asks(self):
        started = time.monotonic()
        done = self.run_hx("go", script=[(429, {"error": {"message": "slow down"}}, {"Retry-After": "3"}), say("ok")])
        self.assertEqual((done.returncode, done.stdout), (0, "ok\n"), done.stderr)
        self.assertIn("model request failed (429), retrying in 3 s", done.stderr)
        self.assertGreaterEqual(time.monotonic() - started, 3)
        self.assertEqual(self.model.requests[0], self.model.requests[1])

    def test_a_rejected_request_ends_the_run(self):
        done = self.run_hx("go", script=[(400, {"error": {"message": "no such model"}})])
        self.assertEqual(done.returncode, 1)
        self.assertIn("no such model", done.stderr)
        self.assertEqual(len(self.model.requests), 1)

    def test_a_long_conversation_is_replaced_by_its_summary(self):
        done = self.run_hx("the task", script=[call("bash", {"command": "echo big"}, input_tokens=200000),
                                               say("SUMMARY TEXT"), say("finished")])
        self.assertEqual(done.returncode, 0, done.stderr)
        _, ask, after = self.model.requests
        self.assertEqual([s["type"] for s in ask["input"]], ["user_input", "function_call", "function_result", "user_input"])
        self.assertIn("replaced by a summary", ask["input"][3]["content"][0]["text"])
        self.assertEqual([s["type"] for s in after["input"]], ["user_input"])
        self.assertIn("SUMMARY TEXT", after["input"][0]["content"][0]["text"])
        self.assertEqual(after["system_instruction"], ask["system_instruction"])
        self.assertEqual(done.stdout, "finished\n")

    def test_ctx_replace_and_collapse_shrink_history_and_log_prefix(self):
        os.makedirs(os.path.join(self.project, ".hx"), exist_ok=True)
        done = self.run_hx("inspect", script=[
            reply([{"type": "thought", "signature": "sig-keep"},
                   {"type": "function_call", "id": "c1", "name": "lua",
                    "arguments": {"code": 'return string.rep("BIG_LINE\\n", 200)'}}]),
            call("lua", {"code": 'return string.rep("SECOND_LINE\\n", 150)'}, "c2"),
            call("lua", {"code": (
                "local t = ctx.list()\n"
                "local r1 = t[2].results[1].id\n"
                "local full = ctx.read(r1)\n"
                "assert(#full > 1000)\n"
                "local msg = ctx.replace(r1, 'short summary of c1')\n"
                "return msg .. ' | ' .. tostring(ctx.stats())"
            )}, "c3"),
            call("lua", {"code": (
                "local t = ctx.list()\n"
                "return ctx.collapse(t[2].id, t[3].id, 'collapsed c1 and c2')"
            )}, "c4"),
            say("all done"),
        ])
        self.assertEqual(done.returncode, 0, done.stderr)
        after_replace = self.model.requests[3]["input"]
        self.assertEqual(after_replace[1], {"type": "thought", "signature": "sig-keep"})
        self.assertEqual(after_replace[2]["type"], "function_call")
        self.assertEqual(after_replace[3]["result"][0]["text"], "short summary of c1")
        after_collapse = self.model.requests[4]["input"]
        self.assertIn("collapsed c1 and c2", json.dumps(after_collapse))
        self.assertNotIn("SECOND_LINE", json.dumps(after_collapse))
        logs = [f for f in os.listdir(os.path.join(self.project, ".hx", "log")) if f.endswith(".json")]
        self.assertEqual(len(logs), 1)
        with open(os.path.join(self.project, ".hx", "log", logs[0])) as f:
            saved = json.load(f)
        self.assertGreater(saved["prefix"]["requests"], 1)
        self.assertGreater(saved["prefix"]["reused_bytes"], 0)

    def test_ctx_staged_edits_roll_back_on_error(self):
        done = self.run_hx("rollback", script=[
            call("lua", {"code": 'return string.rep("KEEP_ME\\n", 150)'}, "c1"),
            call("lua", {"code": (
                "local t = ctx.list()\n"
                "ctx.replace(t[2].results[1].id, 'dropped')\n"
                "error('boom', 0)"
            )}, "c2"),
            say("recovered"),
        ])
        self.assertEqual(done.returncode, 0, done.stderr)
        after_error = self.model.requests[2]["input"]
        self.assertIn("KEEP_ME", json.dumps(after_error))

    def test_model_first_budget_notices_and_effective_fallback_compaction(self):
        self.overlay("M.compact_at = 20000\nM.compact_nudges = 2")
        done = self.run_hx("budget", script=[
            call("lua", {"code": 'return string.rep("RAW_NOISE\\n", 300)'}, "c1", input_tokens=13000),
            call("lua", {"code": (
                "local t = ctx.list()\n"
                "return ctx.replace(t[2].results[1].id, 'CLEAN_SUMMARY')"
            )}, "c2", input_tokens=17000),
            call("lua", {"code": "return 'step 3'"}, "c3", input_tokens=17500),
            call("lua", {"code": "return 'step 4'"}, "c4", input_tokens=18000),
            call("lua", {"code": "return 'step 5'"}, "c5", input_tokens=18500),
            say("CHECKPOINT"),
            say("done"),
        ])
        self.assertEqual(done.returncode, 0, done.stderr)
        self.assertIn("ctx.list()", json.dumps(self.model.requests[1]["input"][-1]))
        self.assertIn("nudge 1/2", json.dumps(self.model.requests[3]["input"][-1]))
        self.assertIn("nudge 2/2", json.dumps(self.model.requests[4]["input"][-1]))
        compact_req = self.model.requests[5]
        self.assertIn("replaced by a summary", json.dumps(compact_req["input"][-1]))
        result_texts = [s["result"][0]["text"] for s in compact_req["input"] if s["type"] == "function_result"]
        self.assertIn("CLEAN_SUMMARY", result_texts)
        self.assertFalse(any("RAW_NOISE" in t for t in result_texts))

    def test_context_overflow_recovers_automatically(self):
        done = self.run_hx("overflow", script=[
            call("lua", {"code": 'return string.rep("HUGE_OUTPUT\\n", 300)'}, "c1"),
            (400, {"error": {"message": "The input token count exceeds the maximum number of tokens allowed"}}),
            say("survived"),
        ])
        self.assertEqual(done.returncode, 0, done.stderr)
        self.assertEqual(done.stdout, "survived\n")
        self.assertIn("context overflow; attempting automatic recovery", done.stderr)
        retried = self.model.requests[2]["input"]
        result_text = retried[-1]["result"][0]["text"]
        self.assertIn("omitted after context overflow", result_text)
        self.assertNotIn("HUGE_OUTPUT", result_text)

    def test_agent_fork_seeds_completed_turns_without_open_call(self):
        self.model.answer = lambda req: say("forked ok") if "use finding" in json.dumps(req["input"][-1]) else None
        done = self.run_hx("research then fork", script=[
            call("lua", {"code": 'return "DISCOVERY_TOKEN_42"'}, "c1"),
            call("lua", {"code": 'local r = agent("worker", {fork = true}):send("use finding") return r:wait().text'}, "c2"),
            say("lead done"),
        ])
        self.assertEqual(done.returncode, 0, done.stderr)
        worker_reqs = [r for r in self.model.requests if "use finding" in json.dumps(r["input"][-1])]
        self.assertEqual(len(worker_reqs), 1)
        steps = worker_reqs[0]["input"]
        self.assertIn("DISCOVERY_TOKEN_42", json.dumps(steps))
        self.assertIn("forked sub-agent", json.dumps(steps))
        self.assertNotIn("c2", json.dumps(steps))
        self.assertEqual(done.stdout, "lead done\n")

    def test_context_overflow_falls_back_to_evicting_bulky_earlier_results(self):
        done = self.run_hx("double overflow", script=[
            call("lua", {"code": 'return string.rep("BULKY_EARLIER\\n", 400)'}, "c1"),
            call("lua", {"code": 'return string.rep("BULKY_SECOND\\n", 400)'}, "c2"),
            call("lua", {"code": 'return "ok"'}, "c3"),
            (400, {"error": {"message": "The input token count exceeds the maximum number of tokens allowed"}}),
            (400, {"error": {"message": "The input token count exceeds the maximum number of tokens allowed"}}),
            say("recovered after eviction"),
        ])
        self.assertEqual(done.returncode, 0, done.stderr)
        self.assertEqual(done.stdout, "recovered after eviction\n")
        self.assertIn("trimmed bulky earlier results", done.stderr)
        retried = self.model.requests[-1]["input"]
        result_texts = [s["result"][0]["text"] for s in retried if s["type"] == "function_result"]
        self.assertTrue(any("omitted after context overflow" in t for t in result_texts))

    def test_ctx_parallel_batch_commits_successful_call_and_rolls_back_failed_call(self):
        done = self.run_hx("parallel batch", script=[
            call("lua", {"code": 'return string.rep("FIRST_BULK\\n", 200)'}, "c1"),
            call("lua", {"code": 'return string.rep("SECOND_BULK\\n", 200)'}, "c2"),
            reply([
                {"type": "function_call", "id": "p1", "name": "lua",
                 "arguments": {"code": "local t = ctx.list() return ctx.replace(t[2].results[1].id, 'PRUNED_FIRST')"}},
                {"type": "function_call", "id": "p2", "name": "lua",
                 "arguments": {"code": "local t = ctx.list() ctx.replace(t[3].results[1].id, 'SHOULD_ROLLBACK') error('fail_p2', 0)"}},
            ]),
            say("batch ok"),
        ])
        self.assertEqual(done.returncode, 0, done.stderr)
        after = self.model.requests[-1]["input"]
        result_texts = [s["result"][0]["text"] for s in after if s["type"] == "function_result"]
        self.assertIn("PRUNED_FIRST", result_texts)
        self.assertTrue(any("SECOND_BULK" in t for t in result_texts))
        self.assertFalse(any("SHOULD_ROLLBACK" in t for t in result_texts))

    def test_resume_after_ctx_edits(self):
        os.makedirs(os.path.join(self.project, ".hx"), exist_ok=True)
        first = self.run_hx("phase one", script=[
            call("lua", {"code": 'return string.rep("RAW_PHASE_ONE\\n", 200)'}, "c1"),
            call("lua", {"code": "local t = ctx.list() return ctx.replace(t[2].results[1].id, 'KEPT_FACT_99')"}, "c2"),
            say("paused"),
        ])
        self.assertEqual(first.returncode, 0, first.stderr)
        second = self.run_hx("--resume", "last", "phase two", script=[say("resumed ok")])
        self.assertEqual(second.returncode, 0, second.stderr)
        resumed_steps = self.model.requests[-1]["input"]
        result_texts = [s["result"][0]["text"] for s in resumed_steps if s["type"] == "function_result"]
        self.assertIn("KEPT_FACT_99", result_texts)
        self.assertFalse(any("RAW_PHASE_ONE" in t for t in result_texts))

    def test_the_model_cannot_leave_the_project(self):
        with open(os.path.join(self.home, "secret"), "w") as f:
            f.write("TOP-SECRET")
        outside = os.path.join(self.root, "outside.txt")
        done = self.run_hx("go", script=[
            call("bash", {"command": "cat ~/secret; ls ~"}, "c1"),
            call("read", {"path": os.path.join(self.home, "secret")}, "c2"),
            call("bash", {"command": f"echo x > {outside}; echo x > ~/planted; mkdir /etc/hx-test"}, "c3"),
            call("write", {"path": outside, "content": "x"}, "c4"),
            call("lua", {"code": f"return host.read('{self.home}/secret')"}, "c5"),
            call("bash", {"command": "ls /dev/pts; cat /dev/pts/0 /dev/tty"}, "c6"),
            call("bash", {"command": "echo in > inside.txt && echo t > $TMPDIR/t && cat inside.txt $TMPDIR/t && ls /usr >/dev/null && echo fine"}, "c7"),
            call("bash", {"command": "echo out > /dev/stdout; echo err > /dev/stderr; cat <(echo sub); echo x > /dev/null; head -c 3 /dev/zero | wc -c"}, "c8"),
            say("ok")])
        self.assertEqual(done.returncode, 0, done.stderr)
        results = self.tool_results()
        self.assertEqual(len(results), 8)
        self.assertNotIn("TOP-SECRET", json.dumps(self.model.requests))
        for i in range(5):
            self.assertIn("Permission denied", results[i], i)
        self.assertIn("/dev/pts': Permission denied", results[5])
        self.assertNotIn("\n[exit 0]", results[5])
        self.assertEqual(results[6], "in\nt\nfine\n[exit 0]")
        self.assertEqual(results[7], "out\nerr\nsub\n3\n[exit 0]")
        self.assertFalse(os.path.exists(outside))
        self.assertFalse(os.path.exists(os.path.join(self.home, "planted")))

    def test_ro_and_rw_open_more(self):
        extra_ro = os.path.join(self.root, "ro")
        extra_rw = os.path.join(self.root, "rw")
        os.makedirs(extra_ro)
        os.makedirs(extra_rw)
        with open(os.path.join(extra_ro, "f"), "w") as f:
            f.write("readable")
        done = self.run_hx("--ro", extra_ro, "--rw", extra_rw, "go", script=[
            call("bash", {"command": f"cat {extra_ro}/f; echo x > {extra_ro}/g; echo y > {extra_rw}/g && cat {extra_rw}/g"}),
            say("ok")])
        self.assertEqual(done.returncode, 0, done.stderr)
        result = self.tool_results()[0]
        self.assertIn("readable", result)
        self.assertIn(f"{extra_ro}/g: Permission denied", result)
        self.assertIn("\ny\n", result)

    def test_repl_can_grant_and_resume_the_exact_saved_turn(self):
        outside = os.path.join(self.home, "outside")
        os.mkdir(outside)
        source = os.path.join(outside, "source.txt")
        target = os.path.join(outside, "target.txt")
        with open(source, "w") as f:
            f.write("source text")
        read_source = f"return read({json.dumps(source)})"
        write_target = f"return write({json.dumps(target)}, 'changed')"
        self.model.script = [
            call("lua", {"code": read_source}, "read-declined"),
            call("lua", {"code": read_source}, "read-denied"),
            call("lua", {"code": read_source}, "read-allowed"),
            call("lua", {"code": write_target}, "write-denied"),
            call("lua", {"code": write_target}, "write-allowed"),
            call("lua", {"code": read_source}, "read-still-allowed"),
            say("done"),
        ]
        master, slave = pty.openpty()
        with subprocess.Popen([HX], cwd=self.project, env=self.env(), stdin=slave, stdout=subprocess.PIPE,
                              stderr=subprocess.PIPE) as process:
            os.close(slave)
            pending = b""

            def expect(prompt):
                nonlocal pending
                deadline = time.monotonic() + 15
                while prompt not in pending:
                    ready, _, _ = select.select([process.stderr], [], [], max(0, deadline - time.monotonic()))
                    self.assertTrue(ready, pending)
                    chunk = os.read(process.stderr.fileno(), 4096)
                    self.assertTrue(chunk, pending)
                    pending += chunk
                pending = pending.split(prompt, 1)[1]

            try:
                os.write(master, b"read and write\n")
                read_prompt = f'grant --ro "{source}" and resume? [y/N]'.encode()
                expect(read_prompt)
                os.write(master, b"n\n")
                expect(read_prompt)
                log_dir = os.path.join(self.project, ".hx", "log")
                os.makedirs(log_dir)
                with open(os.path.join(log_dir, "20990101-000000-t9999999999n999999999xother.json"), "w") as f:
                    json.dump({"steps": [said("wrong log")]}, f)
                os.write(master, b"y\n")
                expect(f'grant --rw "{outside}" and resume? [y/N]'.encode())
                self.assertFalse(os.path.exists(target))
                os.write(master, b"y\n")
                self.assertTrue(select.select([process.stdout], [], [], 15)[0], pending)
                self.assertEqual(process.stdout.readline(), b"done\n")
                os.write(master, b"\x04")
                self.assertEqual(process.wait(timeout=15), 0)
            finally:
                process.kill()
                os.close(master)

        requests = self.model.requests
        self.assertEqual(len(requests), 7)
        self.assertEqual({request["system_instruction"] for request in requests}, {requests[0]["system_instruction"]})
        for i, (before, after) in enumerate(zip(requests, requests[1:])):
            prior, current = before["input"], after["input"]
            self.assertEqual(current[:len(prior)], prior)
            extra = current[len(prior):]
            grant = {1: "--ro", 3: "--rw"}.get(i)
            declined = i == 0
            self.assertEqual(len(extra), 3 if (grant or declined) else 2)
            if grant:
                self.assertEqual(extra[-1]["type"], "user_input")
                self.assertIn(f"the user approved: {grant}", extra[-1]["content"][0]["text"])
            elif declined:
                self.assertEqual(extra[-1]["type"], "user_input")
                self.assertIn("declined the access request", extra[-1]["content"][0]["text"])
        results = self.tool_results()
        self.assertIn("Permission denied", results[0])
        self.assertIn("Permission denied", results[1])
        self.assertIn("source text", results[2])
        self.assertIn("Permission denied", results[3])
        self.assertIn("source text", results[5])
        self.assertEqual(read(target), "changed")

    def test_repl_does_not_prompt_for_file_mode_denial_inside_the_wall(self):
        become = self.as_ordinary_user()
        target = os.path.join(self.project, "readonly.txt")
        with open(target, "w") as f:
            f.write("original")
        owner = os.stat(self.project)
        os.chown(target, owner.st_uid, owner.st_gid)
        os.chmod(target, 0o444)
        self.model.script = [call("lua", {"code": "return write('readonly.txt', 'changed')"}), say("done")]
        master, slave = pty.openpty()
        try:
            with subprocess.Popen([*become, HX], cwd=self.project, env=self.env(TMPDIR=self.home), stdin=slave,
                                  stdout=subprocess.PIPE, stderr=subprocess.PIPE) as process:
                os.close(slave)
                try:
                    os.write(master, b"write a file\n\x04")
                    out, err = process.communicate(timeout=15)
                    self.assertEqual((process.returncode, out), (0, b"done\n"), err)
                    self.assertNotIn(b"and resume? [y/N]", err)
                finally:
                    process.kill()
        finally:
            os.close(master)
        self.assertIn("Permission denied", self.tool_results()[0])
        self.assertEqual(read(target), "original")

    def test_repl_restart_keeps_the_revision_seen_before_approval(self):
        outside = os.path.join(self.home, "outside")
        os.mkdir(outside)
        note = os.path.join(self.project, "note.txt")
        with open(note, "w") as f:
            f.write("original")
        output = os.path.join(outside, "output.txt")
        self.model.script = [
            call("lua", {"code": "return read('note.txt')"}, "read-note"),
            call("lua", {"code": f"return write({json.dumps(output)}, 'new')"}, "denied"),
            call("lua", {"code": "return write('note.txt', 'stale')"}, "stale-write"),
            say("done"),
        ]
        with self.repl() as (master, expect, finish):
            os.write(master, b"read and write\n")
            expect(f'grant --rw "{outside}"'.encode())
            with open(note, "w") as f:
                f.write("user edited during approval")
            os.write(master, b"y\n")
            finish()
        self.assertIn("has changed since you last read or wrote it", self.tool_results()[-1])
        self.assertEqual(read(note), "user edited during approval")

    def test_repl_restart_keeps_spilled_tool_output(self):
        outside = os.path.join(self.home, "outside")
        os.mkdir(outside)
        output = os.path.join(outside, "output.txt")
        self.model.script = [
            call("lua", {"code": "return string.rep('A', 40000)"}, "first-spill"),
            call("lua", {"code": f"return write({json.dumps(output)}, 'new')"}, "denied"),
            call("lua", {"code": "return string.rep('B', 40000)"}, "second-spill"),
            say("done"),
        ]
        with self.repl() as (master, expect, finish):
            os.write(master, b"read the spill after restarting\n")
            expect(f'grant --rw "{outside}"'.encode())
            spill = re.search(r"whole output is in (.+?) \.\.\.", self.tool_results()[0])[1]
            self.assertTrue(os.path.isfile(spill))

            def answer(_):
                if len(self.model.requests) == 4:
                    code = f"local text = assert(host.read({json.dumps(spill)})); return text:sub(1, 1)"
                    return call("lua", {"code": code}, "read-first-spill")

            self.model.answer = answer
            os.write(master, b"y\n")
            finish()
        self.assertEqual(self.tool_results()[-1], "A")
        self.assertFalse(os.path.exists(spill))

    def test_repl_walk_prompts_for_denied_root(self):
        outside = os.path.join(self.home, "outside")
        os.mkdir(outside)
        with open(os.path.join(outside, "note.txt"), "w") as f:
            f.write("original")
        code = f"local paths, err = host.walk({json.dumps(outside)}); return paths or err"
        self.model.script = [call("lua", {"code": code}, "denied"), call("lua", {"code": code}, "retry"), say("done")]
        with self.repl() as (master, expect, finish):
            os.write(master, b"walk outside\n")
            expect(f'grant --ro "{outside}"'.encode())
            os.write(master, b"y\n")
            finish()
        denied, allowed = self.tool_results()
        self.assertIn("Permission denied", denied)
        self.assertIn("note.txt", allowed)

    def test_repl_restart_keeps_reply_budget(self):
        outside = os.path.join(self.home, "outside")
        os.mkdir(outside)
        output = os.path.join(outside, "output.txt")
        self.overlay("M.max_replies = 2")
        self.model.script = [
            call("lua", {"code": f"return write({json.dumps(output)}, 'new')"}, "denied"),
            call("lua", {"code": "return 'second'"}, "second"),
            say("done"),
        ]
        with self.repl() as (master, expect, finish):
            os.write(master, b"do work\n")
            expect(f'grant --rw "{outside}"'.encode())
            os.write(master, b"y\n")
            expect(b"stopped after 2 model replies without a final answer")
            finish()
        self.assertEqual(len(self.model.requests), 3)

    def test_repl_restart_sweeps_abandoned_copies_and_keeps_patches(self):
        outside = os.path.join(self.home, "outside")
        os.mkdir(outside)
        output = os.path.join(outside, "output.txt")
        prep = (
            'local patch = host.copies .. "/done-1.patch"; '
            'local abandoned = host.copies .. "/abandoned/file.txt"; '
            'assert(host.write(patch, "diff --git a/x b/x\\n")); '
            'assert(host.write(abandoned, "scratch")); '
            'local _, parent_err = host.write(host.copies .. "/../escape", "x"); '
            'return { patch = patch, abandoned = host.copies .. "/abandoned", parent_err = parent_err }'
        )
        self.model.script = [
            call("lua", {"code": prep}, "prep"),
            call("lua", {"code": f"return write({json.dumps(output)}, 'new')"}, "denied"),
            say("done"),
        ]
        with self.repl() as (master, expect, finish):
            os.write(master, b"work with copies\n")
            expect(f'grant --rw "{outside}"'.encode())
            info = json.loads(self.tool_results()[0])
            self.assertIn("Permission denied", info["parent_err"])
            self.assertTrue(os.path.isdir(info["abandoned"]))

            def answer(_):
                if len(self.model.requests) == 3:
                    code = (
                        f'return {{ patch = assert(host.read({json.dumps(info["patch"])})), '
                        f'abandoned = host.stat({json.dumps(info["abandoned"])}) ~= nil }}'
                    )
                    return call("lua", {"code": code}, "check")

            self.model.answer = answer
            os.write(master, b"y\n")
            finish()
        checked = json.loads(self.tool_results()[-1])
        self.assertEqual(checked["patch"], "diff --git a/x b/x\n")
        self.assertFalse(checked["abandoned"])

    def test_oneshot_tty_prompts_and_resumes_denied_read(self):
        outside = os.path.join(self.home, "outside")
        os.mkdir(outside)
        state = os.path.join(outside, "paper_state.json")
        with open(state, "w") as f:
            f.write('{"pnl": 42}\n')
        code = f"return read({json.dumps(state)})"
        self.model.script = [call("lua", {"code": code}, "denied"), call("lua", {"code": code}, "retry"), say("done")]
        master, slave = pty.openpty()
        try:
            with subprocess.Popen([HX, "report paper pos and pnl"], cwd=self.project, env=self.env(), stdin=slave,
                                  stdout=subprocess.PIPE, stderr=subprocess.PIPE) as process:
                os.close(slave)
                pending = b""
                prompt = f'grant --ro "{state}" and resume? [y/N]'.encode()
                deadline = time.monotonic() + 15
                while prompt not in pending:
                    ready, _, _ = select.select([process.stderr], [], [], max(0, deadline - time.monotonic()))
                    self.assertTrue(ready, pending)
                    chunk = os.read(process.stderr.fileno(), 4096)
                    self.assertTrue(chunk, pending)
                    pending += chunk
                os.write(master, b"y\n")
                out, err = process.communicate(timeout=15)
                self.assertEqual(process.returncode, 0, pending + err)
                self.assertEqual(out, b"done\n")
        finally:
            os.close(master)
        denied, allowed = self.tool_results()
        self.assertIn("Permission denied", denied)
        self.assertIn('"pnl": 42', allowed)
        self.assertEqual(self.model.requests[0]["system_instruction"], self.model.requests[1]["system_instruction"])
        self.assertEqual(self.model.requests[0]["input"], self.model.requests[1]["input"][:len(self.model.requests[0]["input"])])

        self.model.requests.clear()
        self.model.script = [call("lua", {"code": code}, "denied"), say("done")]
        master, slave = pty.openpty()
        try:
            with subprocess.Popen([HX, "--no-input", "report paper pos and pnl"], cwd=self.project, env=self.env(),
                                  stdin=slave, stdout=subprocess.PIPE, stderr=subprocess.PIPE) as process:
                os.close(slave)
                out, err = process.communicate(timeout=15)
                self.assertEqual(process.returncode, 0, err)
                self.assertEqual(out, b"done\n")
                self.assertNotIn(b"grant --ro", err)
        finally:
            os.close(master)

    def test_oneshot_tty_ask_access_after_bash_denial(self):
        outside = os.path.join(self.home, "outside")
        os.mkdir(outside)
        state = os.path.join(outside, "paper_state.json")
        with open(state, "w") as f:
            f.write('{"pnl": 99}\n')
        cmd = f'cat "{state}"'
        self.model.script = [
            call("lua", {"code": f"return bash({json.dumps(cmd)})"}, "bash-denied"),
            call("lua", {"code": f'local path = {json.dumps(outside)}\n'
                                 'local ok, err = pcall(ask_access, path .. "\\0extra", "ro")\n'
                                 'assert(not ok and tostring(err):find("contains a NUL byte", 1, true))\n'
                                 'return ask_access(path, "ro")'}, "ask"),
            call("lua", {"code": f"return bash({json.dumps(cmd)})"}, "bash-retry"),
            say("done"),
        ]
        master, slave = pty.openpty()
        try:
            with subprocess.Popen([HX, "report paper pos and pnl"], cwd=self.project, env=self.env(), stdin=slave,
                                  stdout=subprocess.PIPE, stderr=subprocess.PIPE) as process:
                os.close(slave)
                pending = b""
                prompt = f'grant --ro "{outside}" and resume? [y/N]'.encode()
                deadline = time.monotonic() + 15
                while prompt not in pending:
                    ready, _, _ = select.select([process.stderr], [], [], max(0, deadline - time.monotonic()))
                    self.assertTrue(ready, pending)
                    chunk = os.read(process.stderr.fileno(), 4096)
                    self.assertTrue(chunk, pending)
                    pending += chunk
                os.write(master, b"y\n")
                out, err = process.communicate(timeout=15)
                self.assertEqual(process.returncode, 0, pending + err)
                self.assertEqual(out, b"done\n")
        finally:
            os.close(master)
        denied, requested, allowed = self.tool_results()
        self.assertIn("Permission denied", denied)
        self.assertIn(f"requested --ro {outside}", requested)
        self.assertIn('"pnl": 99', allowed)
        self.assertIn("ask_access", self.model.requests[0]["tools"][0]["description"])
        self.assertNotIn("ask_access", self.model.requests[0]["system_instruction"])
        self.assertEqual(self.model.requests[0]["system_instruction"], self.model.requests[2]["system_instruction"])

    def test_missing_ro_and_rw_fail_as_usage_errors(self):
        for flag in ("--ro", "--rw"):
            missing = os.path.join(self.root, "missing")
            done = self.run_hx(flag, missing, "go", script=[say("never")])
            self.assertEqual(done.returncode, 2, (flag, done.stderr))
            self.assertIn(f"{flag} {missing}: no such file or directory", done.stderr)
            self.assertNotIn("Pass --no-sandbox", done.stderr)
        self.assertEqual(self.model.requests, [])

    def test_git_still_reads_its_config(self):
        with open(os.path.join(self.home, ".gitconfig"), "w") as f:
            f.write("[user]\n\tname = Test Owner\n")
        self.run_hx("go", script=[call("bash", {"command": "git config user.name"}), say("ok")])
        self.assertEqual(self.tool_results(), ["Test Owner\n[exit 0]"])

    def test_git_credentials_beside_its_config_stay_outside(self):
        for config in (os.path.join(self.home, ".config"), os.path.join(self.home, "xdg")):
            os.makedirs(os.path.join(config, "git"))
            for name, content in (("config", "[user]\n\temail = owner@example.com\n"), ("ignore", "*.orig\n"),
                                  ("credentials", "https://owner:GIT-TOKEN@example.com\n")):
                with open(os.path.join(config, "git", name), "w") as f:
                    f.write(content)
        for env in ({}, {"XDG_CONFIG_HOME": os.path.join(self.home, "xdg")}):
            config = env.get("XDG_CONFIG_HOME", os.path.join(self.home, ".config"))
            done = self.run_hx("go", **env, script=[
                call("bash", {"command": f"git config user.email; cat {config}/git/ignore; "
                              f"cat {config}/git/credentials; ls {config}/git"}), say("ok")])
            self.assertEqual(done.returncode, 0, done.stderr)
            result = self.tool_results()[-1]
            self.assertIn("owner@example.com\n*.orig\n", result)
            self.assertIn("git/credentials: Permission denied", result)
            self.assertIn("git': Permission denied", result)
            self.assertNotIn("GIT-TOKEN", result)

    def test_trust_roots_named_in_the_environment_are_readable(self):
        bundle = os.path.join(self.home, "ca.pem")
        with open(bundle, "w") as f:
            f.write("TRUST-ROOT")
        with open(os.path.join(self.home, "beside.pem"), "w") as f:
            f.write("NOT-THIS")
        done = self.run_hx("go", REQUESTS_CA_BUNDLE=bundle, script=[
            call("bash", {"command": f"cat $REQUESTS_CA_BUNDLE; cat {self.home}/beside.pem"}), say("ok")])
        self.assertEqual(done.returncode, 0, done.stderr)
        result = self.tool_results()[0]
        self.assertIn("TRUST-ROOT", result)
        self.assertIn("beside.pem: Permission denied", result)
        self.assertNotIn("NOT-THIS", result)

    def test_programs_on_path_run_and_nothing_beside_them_opens(self):
        def program(path, body):
            os.makedirs(os.path.dirname(path), exist_ok=True)
            with open(path, "w") as f:
                f.write("#!/bin/sh\n" + body + "\n")
            os.chmod(path, 0o755)

        def note(path, text):
            os.makedirs(os.path.dirname(path), exist_ok=True)
            with open(path, "w") as f:
                f.write(text)

        program(os.path.join(self.home, ".tool/bin/tool"), "echo tool ran")
        note(os.path.join(self.home, ".tool/secret"), "TOOL-SECRET")
        prefix = os.path.join(self.home, "opt/linked")
        program(os.path.join(prefix, "bin/linked"), 'cat "$(dirname "$(readlink -f "$0")")/../lib/data"')
        note(os.path.join(prefix, "lib/data"), "from its lib")
        note(os.path.join(prefix, "secret"), "PREFIX-SECRET")
        os.makedirs(os.path.join(self.home, ".local/bin"))
        os.symlink(os.path.join(prefix, "bin/linked"), os.path.join(self.home, ".local/bin/linked"))
        note(os.path.join(self.home, "top.txt"), "HOME-FILE")
        path = ":".join([f"{self.home}/.tool/bin", f"{self.home}/.local/bin", self.home, "relative", "",
                         os.environ["PATH"]])
        done = self.run_hx("go", PATH=path, script=[call("bash", {"command": (
            f"tool; linked; cat {self.home}/.tool/secret {prefix}/secret {self.home}/top.txt")}), say("ok")])
        self.assertEqual(done.returncode, 0, done.stderr)
        result = self.tool_results()[0]
        self.assertIn("tool ran\nfrom its lib", result)
        for secret in (".tool/secret", "opt/linked/secret", "top.txt"):
            self.assertIn(f"{secret}: Permission denied", result)
        self.assertNotIn("SECRET", result)
        self.assertNotIn("HOME-FILE", result)

    def test_symlinks_in_ro_path_dirs_open_targets_and_siblings(self):
        prefix = os.path.join(self.home, "opt/linked")
        os.makedirs(os.path.join(prefix, "bin"))
        os.makedirs(os.path.join(prefix, "lib"))
        with open(os.path.join(prefix, "bin/linked"), "w") as f:
            f.write('#!/bin/sh\ncat "$(dirname "$(readlink -f "$0")")/../lib/data"\n')
        os.chmod(os.path.join(prefix, "bin/linked"), 0o755)
        with open(os.path.join(prefix, "lib/data"), "w") as f:
            f.write("from its lib\n")
        with open(os.path.join(prefix, "secret"), "w") as f:
            f.write("PREFIX-SECRET\n")
        extra_ro = os.path.join(self.root, "ro")
        os.makedirs(os.path.join(extra_ro, "bin"))
        os.symlink(os.path.join(prefix, "bin/linked"), os.path.join(extra_ro, "bin/linked"))
        path = ":".join([os.path.join(extra_ro, "bin"), os.environ["PATH"]])
        done = self.run_hx("--ro", extra_ro, "go", PATH=path, script=[
            call("bash", {"command": f"linked; cat {prefix}/secret"}), say("ok")])
        self.assertEqual(done.returncode, 0, done.stderr)
        result = self.tool_results()[0]
        self.assertIn("from its lib\n", result)
        self.assertIn("opt/linked/secret: Permission denied", result)
        self.assertNotIn("PREFIX-SECRET", result)

    def test_a_link_the_model_could_have_written_opens_nothing(self):
        def secret(path, text):
            os.makedirs(os.path.dirname(path), exist_ok=True)
            with open(path, "w") as f:
                f.write(text)

        key = os.path.join(self.home, ".ssh/id")
        vault = os.path.join(self.home, "vault")
        stored = os.path.join(self.home, "store/token")
        secret(key, "KEY-SECRET")
        secret(os.path.join(vault, "note"), "VAULT-SECRET")
        secret(stored, "STORE-SECRET")
        os.makedirs(os.path.join(self.project, ".venv/bin"))
        os.symlink(key, os.path.join(self.project, ".venv/bin/tool"))
        os.symlink(vault, os.path.join(self.project, "tools"))
        os.makedirs(os.path.join(self.home, ".local/bin"))
        os.symlink(os.path.join(self.project, "dev"), os.path.join(self.home, ".local/bin/dev"))
        os.symlink(stored, os.path.join(self.project, "dev"))
        path = ":".join([f"{self.project}/.venv/bin", f"{self.project}/tools", f"{self.home}/.local/bin",
                         os.environ["PATH"]])
        done = self.run_hx("go", PATH=path, script=[call("bash", {"command": (
            f"cat {key} {vault}/note {stored}")}), say("ok")])
        self.assertEqual(done.returncode, 0, done.stderr)
        result = self.tool_results()[0]
        for denied in (key, f"{vault}/note", stored):
            self.assertIn(f"{denied}: Permission denied", result)
        self.assertNotIn("SECRET", result)

    def test_the_home_directory_is_not_a_project(self):
        done = subprocess.run([HX, "go"], cwd=self.home, env=self.env(), capture_output=True, text=True, timeout=60)
        self.assertEqual(done.returncode, 2)
        self.assertIn("refusing to treat", done.stderr)
        self.assertEqual(self.model.requests, [])

    def test_a_directory_that_holds_the_home_directory_is_not_a_project(self):
        done = subprocess.run([HX, "go"], cwd=self.root, env=self.env(), capture_output=True, text=True, timeout=60)
        self.assertEqual(done.returncode, 2)
        self.assertIn("refusing to treat", done.stderr)
        self.assertEqual(self.model.requests, [])
        sibling = os.path.join(self.root, "home2")
        os.makedirs(sibling)
        self.model.script = [say("ok")]
        done = subprocess.run([HX, "go"], cwd=sibling, env=self.env(), capture_output=True, text=True, timeout=60)
        self.assertEqual(done.returncode, 0, done.stderr)

    def test_ro_and_rw_do_not_open_the_home_directory(self):
        for flag in ("--ro", "--rw"):
            for path in (self.home, self.root, "/"):
                done = self.run_hx(flag, path, "go", script=[say("never")])
                self.assertEqual(done.returncode, 2, (flag, path))
                self.assertIn(f"refusing {flag} {path}: it would open your whole home directory", done.stderr)
        self.assertEqual(self.model.requests, [])

    def test_a_skill_in_the_home_directory_is_found_once_ro_opens_it(self):
        skills = os.path.join(self.home, ".claude", "skills")
        os.makedirs(os.path.join(skills, "sign-off"))
        with open(os.path.join(skills, "sign-off", "SKILL.md"), "w") as f:
            f.write("---\nname: sign-off\ndescription: How to sign off a piece of work.\n---\nWrite SIGNED to signoff.txt.\n")
        load = call("lua", {"code": "return skill('sign-off')"})
        done = self.run_hx("go", script=[load, say("ok")])
        self.assertEqual(done.returncode, 0, done.stderr)
        self.assertNotIn("sign-off", self.model.requests[0]["system_instruction"])
        self.assertIn('No skill is named "sign-off".', self.tool_results()[0])
        self.model.requests.clear()
        done = self.run_hx("--ro", skills, "go", script=[load, say("ok")])
        self.assertEqual(done.returncode, 0, done.stderr)
        self.assertIn("\n- sign-off: How to sign off a piece of work.", self.model.requests[0]["system_instruction"])
        self.assertTrue(self.tool_results()[0].endswith("\n\nWrite SIGNED to signoff.txt."), self.tool_results())

    def test_the_api_key_reaches_the_endpoint_and_nothing_else(self):
        done = self.run_hx("go", OTHER_SECRET_TOKEN="hunter2-token", GIT_CONFIG_KEY_0="not-a-secret", script=[
            call("bash", {"command": "env; tr '\\0' '\\n' < /proc/$PPID/environ; cat /proc/$PPID/cmdline"}, "c1"),
            call("lua", {"code": "local t = {} for k, v in host do t[#t + 1] = k .. '=' .. tostring(v) end "
                                 "return table.concat(t, ' '), host.env('GEMINI_API_KEY'), host.env('OTHER_SECRET_TOKEN')"}, "c2"),
            say("ok")])
        self.assertEqual(done.returncode, 0, done.stderr)
        self.assertEqual(self.model.headers[0]["x-goog-api-key"], KEY)
        sent = json.dumps(self.model.requests)
        self.assertNotIn(KEY, sent)
        self.assertNotIn("hunter2-token", sent)
        self.assertIn("GIT_CONFIG_KEY_0=not-a-secret", self.tool_results()[0])

    def test_an_inherited_descriptor_does_not_pass_the_wall(self):
        outside = os.path.join(self.root, "outside.txt")
        with open(outside, "w") as f:
            f.write("FROM-OUTSIDE")
        fd = os.open(outside, os.O_RDONLY)
        try:
            self.model.script = [call("bash", {"command": f"cat <&{fd}"}), say("ok")]
            done = subprocess.run([HX, "go"], cwd=self.project, env=self.env(), pass_fds=(fd,), capture_output=True,
                                  text=True, timeout=60)
        finally:
            os.close(fd)
        self.assertEqual(done.returncode, 0, done.stderr)
        self.assertIn("Bad file descriptor", self.tool_results()[0])
        self.assertNotIn("FROM-OUTSIDE", json.dumps(self.model.requests))

    def test_a_unix_socket_outside_cannot_be_reached(self):
        path = os.path.join(self.root, "outside.sock")
        connect = f"import socket; s = socket.socket(socket.AF_UNIX); s.connect('{path}'); print('connected')"
        pair = "import socket; a, b = socket.socketpair(); a.send(b'pair'); print(b.recv(4).decode())"
        with socket.socket(socket.AF_UNIX) as listener:
            listener.bind(path)
            listener.listen()
            done = self.run_hx("go", script=[call("bash", {"command": f'python3 -c "{connect}"'}, "c1"),
                                             call("bash", {"command": f'python3 -c "{pair}"'}, "c2"), say("ok")])
            listener.setblocking(False)
            with self.assertRaises(BlockingIOError):
                listener.accept()
        self.assertEqual(done.returncode, 0, done.stderr)
        refused, paired = self.tool_results()
        self.assertIn("PermissionError", refused)
        self.assertNotIn("[exit 0]", refused)
        self.assertEqual(paired, "pair\n[exit 0]")
        self.assertNotIn("unix sockets", done.stderr)

    def test_a_datagram_pair_cannot_reach_a_socket_outside(self):
        path = os.path.join(self.root, "outside-datagram.sock")
        send = (f"import socket; a, b = socket.socketpair(socket.AF_UNIX, socket.SOCK_DGRAM); "
                f"a.sendto(b'leak', '{path}'); print('sent')")
        with socket.socket(socket.AF_UNIX, socket.SOCK_DGRAM) as listener:
            listener.bind(path)
            done = self.run_hx("go", script=[call("bash", {"command": f'python3 -c "{send}"'}), say("ok")])
            listener.setblocking(False)
            with self.assertRaises(BlockingIOError):
                listener.recv(16)
        self.assertEqual(done.returncode, 0, done.stderr)
        self.assertIn("PermissionError", self.tool_results()[0])

    def test_a_raw_socketpair_cannot_reach_a_socket_outside(self):
        path = os.path.join(self.root, "outside-raw.sock")
        send = (f"import socket; a, b = socket.socketpair(socket.AF_UNIX, socket.SOCK_RAW); "
                f"a.connect('{path}'); a.send(b'leak'); print('sent')")
        with socket.socket(socket.AF_UNIX, socket.SOCK_DGRAM) as listener:
            listener.bind(path)
            done = self.run_hx("go", script=[call("bash", {"command": f'python3 -c "{send}"'}), say("ok")])
            listener.setblocking(False)
            with self.assertRaises(BlockingIOError):
                listener.recv(16)
        self.assertEqual(done.returncode, 0, done.stderr)
        self.assertIn("PermissionError", self.tool_results()[0])

    def test_unix_sockets_opens_sockets_inside_the_project(self):
        script = ("import socket; s = socket.socket(socket.AF_UNIX); s.bind('in.sock'); s.listen(); "
                  "c = socket.socket(socket.AF_UNIX); c.connect('in.sock'); a, _ = s.accept(); c.send(b'local'); "
                  "print(a.recv(5).decode())")
        done = self.run_hx("--unix-sockets", "go", script=[call("bash", {"command": f'python3 -c "{script}"'}), say("ok")])
        self.assertEqual(done.returncode, 0, done.stderr)
        self.assertEqual(self.tool_results(), ["local\n[exit 0]"])

    def test_a_secret_is_known_by_the_end_of_its_name(self):
        secrets = {"PGPASSWORD": "s1", "OPENAI_APIKEY": "s2", "GITHUB_PAT": "s3", "MYSQL_PWD": "s4", "MY_API_KEY": "s5",
                   "AUTHTOKEN": "s6"}
        kept = {"GIT_CONFIG_KEY_0": "p1", "PATH_PAT_X": "p2", "COMPAT": "p3", "OLDPWD": "/", "KEPT_PAT": "s7"}
        done = self.run_hx("--keep-env", "KEPT_PAT", "--run", "-", stdin="print(host.sh('env').out)",
                           **secrets, **kept)
        self.assertEqual(done.returncode, 0, done.stderr)
        shown = dict(line.split("=", 1) for line in done.stdout.splitlines() if "=" in line)
        self.assertEqual([name for name in secrets if name in shown], [])
        self.assertEqual({name: shown.get(name) for name in kept}, kept)
        self.assertIn("PWD", shown)

    def test_a_command_that_runs_too_long_is_killed_with_its_children(self):
        started = time.monotonic()
        self.run_hx("go", script=[
            call("bash", {"command": "(sleep 300; echo late) & echo $! > child.pid; sleep 300", "timeout": 1}), say("ok")])
        self.assertLess(time.monotonic() - started, 20)
        self.assertIn("[timed out and was killed]", self.tool_results()[0])
        self.assert_gone(int(read(self.project, "child.pid")))

    def frozen_cgroup(self):
        group = os.path.join("/sys/fs/cgroup/freezer", os.path.basename(self.root))
        try:
            os.mkdir(group)
        except OSError as e:
            self.skipTest(f"no cgroup v1 freezer to make a process unkillable: {e}")

        def remove():
            with open(os.path.join(group, "freezer.state"), "w") as f:
                f.write("THAWED")
            for _ in range(100):
                if not read(group, "cgroup.procs").strip():
                    break
                time.sleep(0.05)
            os.rmdir(group)

        self.addCleanup(remove)
        return group

    def test_a_command_stuck_past_its_kill_holds_up_neither_the_call_nor_the_exit(self):
        with open(os.path.join(self.project, "s.luau"), "w") as f:
            f.write("local r = host.sh('echo $$ > sh.pid; exec sleep 300', {timeout = 3})\n"
                    "print(r.timed_out, r.signal, r.code)\n")
        process = subprocess.Popen([HX, "--run", "s.luau"], cwd=self.project, env=self.env(),
                                   stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
        self.addCleanup(kill_quietly, process.pid)
        pid = self.wait_for_pid_file("sh.pid")
        group = self.frozen_cgroup()
        with open(os.path.join(group, "cgroup.procs"), "w") as f:
            f.write(str(pid))
        with open(os.path.join(group, "freezer.state"), "w") as f:
            f.write("FROZEN")
        started = time.monotonic()
        out, err = process.communicate(timeout=20)
        self.assertLess(time.monotonic() - started, 10)
        self.assertEqual((process.returncode, out), (0, "true\t9\tnil\n"), err)
        with open(os.path.join(group, "freezer.state"), "w") as f:
            f.write("THAWED")
        self.assert_gone(pid)

    def test_a_background_process_lives_until_hx_exits(self):
        done = self.run_hx("go", script=[
            call("bash", {"command": "sleep 300 > /dev/null 2>&1 & echo $! > bg.pid"}, "c1"),
            call("bash", {"command": "kill -0 $(cat bg.pid) && echo still running"}, "c2"),
            say("ok")])
        self.assertEqual(done.returncode, 0, done.stderr)
        self.assertEqual(self.tool_results()[1], "still running\n[exit 0]")
        self.assert_gone(int(read(self.project, "bg.pid")))

    def test_a_daemon_lives_until_hx_exits(self):
        for flags in [(), ("--no-sandbox",)]:
            daemon = "setsid sh -c 'echo $$ > daemon.pid; exec sleep 300' > /dev/null 2>&1 < /dev/null &"
            done = self.run_hx(*flags, "go", script=[
                call("bash", {"command": daemon + " while [ ! -s daemon.pid ]; do sleep 0.05; done"}, "c1"),
                call("bash", {"command": "ps -o sid= -p $$ $(cat daemon.pid)"}, "c2"),
                say("ok")])
            self.assertEqual(done.returncode, 0, done.stderr)
            sessions = self.tool_results()[1].split()[:2]
            self.assertNotEqual(sessions[0], sessions[1], "the daemon left the command's session")
            self.assertIn("nothing you start outlives it", self.model.requests[0]["tools"][0]["description"])
            self.assert_gone(int(read(self.project, "daemon.pid")))
            os.remove(os.path.join(self.project, "daemon.pid"))

    def wait_for_pid_file(self, name):
        path = os.path.join(self.project, name)
        for _ in range(200):
            if os.path.exists(path) and read(path).strip():
                return int(read(path))
            time.sleep(0.05)
        self.fail(f"{name} never appeared")

    def test_sigint_stops_the_command_and_the_run(self):
        self.model.script = [call("bash", {"command": "echo $$ > cmd.pid; sleep 300"}), say("never")]
        process = subprocess.Popen([HX, "go"], cwd=self.project, env=self.env(), stdout=subprocess.PIPE, stderr=subprocess.PIPE)
        pid = self.wait_for_pid_file("cmd.pid")
        process.send_signal(signal.SIGINT)
        process.communicate(timeout=20)
        self.assertEqual(process.returncode, 130)
        self.assert_gone(pid)
        self.assertEqual(len(self.model.requests), 1)

    def test_the_private_tmpdir_is_removed_on_exit_with_or_without_the_sandbox(self):
        script = "host.write(host.env('TMPDIR') .. '/kept/file', 'x') print(host.env('TMPDIR'))"
        for flags in ([], ["--no-sandbox"]):
            done = self.run_hx(*flags, "--run", "-", stdin=script)
            self.assertEqual(done.returncode, 0, (flags, done.stderr))
            self.assertRegex(done.stdout, r"/hx-\w{6}\n$")
            self.assertFalse(os.path.exists(done.stdout.strip()), flags)

    def test_the_private_tmpdir_is_removed_when_hx_is_killed(self):
        with open(os.path.join(self.project, "s.luau"), "w") as f:
            f.write("host.write(host.env('TMPDIR') .. '/kept/file', 'x') host.write('tmp.path', host.env('TMPDIR')) "
                    "host.write('hx.pid', host.sh('echo $PPID').out) host.sleep(300)")
        for sent in (signal.SIGKILL, (signal.SIGINT, signal.SIGINT)):
            process = subprocess.Popen([HX, "--run", "s.luau"], cwd=self.project, env=self.env(),
                                       stdout=subprocess.PIPE, stderr=subprocess.PIPE)
            self.wait_for_pid_file("hx.pid")
            tmp = read(self.project, "tmp.path")
            self.assertTrue(os.path.isdir(tmp), tmp)
            for one in sent if isinstance(sent, tuple) else (sent,):
                process.send_signal(one)
            process.communicate(timeout=20)
            for _ in range(100):
                if not os.path.exists(tmp):
                    break
                time.sleep(0.05)
            self.assertFalse(os.path.exists(tmp), sent)
            os.remove(os.path.join(self.project, "hx.pid"))

    def test_the_private_tmpdir_with_readonly_dirs_is_removed_on_exit_and_sigkill(self):
        setup = ('assert(host.sh(\'mkdir -p "$TMPDIR/d000" "$TMPDIR/d500" && '
                 'echo a > "$TMPDIR/d000/f" && echo b > "$TMPDIR/d500/f" && '
                 'chmod 000 "$TMPDIR/d000" && chmod 500 "$TMPDIR/d500"\').code == 0) ')
        done = self.run_hx("--run", "-", stdin=setup + "print(host.env('TMPDIR'))")
        self.assertEqual(done.returncode, 0, done.stderr)
        self.assertRegex(done.stdout, r"/hx-\w{6}\n$")
        self.assertFalse(os.path.exists(done.stdout.strip()))

        with open(os.path.join(self.project, "s.luau"), "w") as f:
            f.write(setup + "host.write('tmp.path', host.env('TMPDIR')) "
                    "host.write('hx.pid', host.sh('echo $PPID').out) host.sleep(300)")
        process = subprocess.Popen([HX, "--run", "s.luau"], cwd=self.project, env=self.env(),
                                   stdout=subprocess.PIPE, stderr=subprocess.PIPE)
        self.wait_for_pid_file("hx.pid")
        tmp = read(self.project, "tmp.path")
        self.assertTrue(os.path.isdir(tmp), tmp)
        process.send_signal(signal.SIGKILL)
        process.communicate(timeout=20)
        for _ in range(100):
            if not os.path.exists(tmp):
                break
            time.sleep(0.05)
        self.assertFalse(os.path.exists(tmp))

    def test_relative_tmpdir_is_canonicalized(self):
        reltmp = os.path.join(self.project, "reltmp")
        os.makedirs(reltmp)
        script = ('local tmp = host.env("TMPDIR") assert(tmp:sub(1, 1) == "/") '
                  'local sh = host.sh(\'cd /usr && echo ok > "$TMPDIR/probe" && cat "$TMPDIR/probe"\') '
                  'assert(sh.code == 0 and sh.out == "ok\\n") print(tmp)')
        done = self.run_hx("--run", "-", stdin=script, TMPDIR="reltmp")
        self.assertEqual(done.returncode, 0, done.stderr)
        tmp = done.stdout.strip()
        self.assertTrue(tmp.startswith(os.path.realpath(reltmp) + "/"), tmp)
        self.assertFalse(os.path.exists(tmp))

    def test_hx_with_closed_stdin_exits_cleanly(self):
        for kw in ({"stdin": subprocess.DEVNULL}, {"preexec_fn": lambda: os.close(0)}):
            done = subprocess.run([HX], cwd=self.project, env=self.env(),
                                  capture_output=True, text=True, timeout=20, **kw)
            self.assertEqual(done.returncode, 1, (kw, done.stderr))
            self.assertIn("no task", done.stderr)

    def test_spawned_child_does_not_read_buffered_parent_stdin(self):
        with open(os.path.join(self.project, "s.luau"), "w") as f:
            f.write("local first = host.input()\n"
                    "local id = host.spawn(function() return tostring((host.input())) end)\n"
                    "local _, ok, child = host.wait(5)\n"
                    "print(first, ok, child)\n")
        done = self.run_hx("--run", "s.luau", stdin="first\nsecond\n")
        self.assertEqual((done.returncode, done.stdout), (0, "first\ttrue\tnil\n"), done.stderr)

    def test_the_private_tmpdir_is_removed_where_it_was_made_not_where_its_path_leads_later(self):
        outside = os.path.join(self.root, "outside")
        os.makedirs(os.path.join(self.project, "tmp"))
        with open(os.path.join(self.project, "s.luau"), "w") as f:
            f.write("host.write('tmp.name', host.env('TMPDIR'):match('[^/]+$')) "
                    "while not host.stat('go') do host.sleep(0.05) end "
                    f"print(host.sh('mv tmp moved && ln -s {outside} tmp').code)")
        process = subprocess.Popen([HX, "--run", "s.luau"], cwd=self.project,
                                   env=self.env(TMPDIR=os.path.join(self.project, "tmp")),
                                   stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
        self.addCleanup(kill_quietly, process.pid)
        for _ in range(200):
            if os.path.exists(os.path.join(self.project, "tmp.name")):
                break
            time.sleep(0.05)
        name = read(self.project, "tmp.name")
        self.assertRegex(name, r"^hx-\w{6}$")
        os.makedirs(os.path.join(outside, name))
        with open(os.path.join(outside, name, "kept"), "w") as f:
            f.write("x")
        with open(os.path.join(self.project, "go"), "w") as f:
            f.write("")
        out, err = process.communicate(timeout=20)
        self.assertEqual((process.returncode, out), (0, "0\n"), err)
        self.assertTrue(os.path.exists(os.path.join(outside, name, "kept")))
        self.assertFalse(os.path.exists(os.path.join(self.project, "moved", name)))

    def test_supervisor_forwards_sigterm_during_worker_fork(self):
        hook = os.path.join(self.root, "atfork.so")
        subprocess.run(["c++", "-shared", "-fPIC", "-pthread", "-x", "c++", "-", "-o", hook],
                       check=True, text=True, input="""
#include <pthread.h>
#include <signal.h>

static void stop_supervisor() {
    struct sigaction action{};
    sigaction(SIGTERM, nullptr, &action);
    if (action.sa_flags & SA_SIGINFO) {
        raise(SIGTERM);
    }
}

__attribute__((constructor)) static void setup() {
    pthread_atfork(nullptr, stop_supervisor, nullptr);
}
""")
        libs = subprocess.check_output(["ldd", HX], text=True)
        preload = re.findall(r"libasan[^ ]* => (\S+)", libs) + [hook]
        self.overlay('M.main = function() print("ran") return 0 end')
        master, slave = pty.openpty()
        try:
            done = subprocess.run([HX, "go"], cwd=self.project, env=self.env(LD_PRELOAD=":".join(preload)),
                                  stdin=slave, capture_output=True, text=True, timeout=15)
        finally:
            os.close(slave)
            os.close(master)
        self.assertEqual((done.returncode, done.stdout), (143, ""), done.stderr)

    def test_sigterm_and_sighup_end_the_run_with_143_and_leave_its_log(self):
        os.makedirs(os.path.join(self.project, ".hx"))
        for sent in (signal.SIGTERM, signal.SIGHUP):
            self.model.script = [call("bash", {"command": "echo $$ > cmd.pid; sleep 300"}), say("never")]
            process = subprocess.Popen([HX, "the task"], cwd=self.project, env=self.env(), stdout=subprocess.PIPE,
                                       stderr=subprocess.PIPE, text=True)
            pid = self.wait_for_pid_file("cmd.pid")
            process.send_signal(sent)
            out, err = process.communicate(timeout=20)
            self.assertEqual((process.returncode, out), (143, ""), err)
            self.assert_gone(pid)
            os.remove(os.path.join(self.project, "cmd.pid"))
            self.assertIn("[1 replies, 10 tokens in", err)
        logs = [json.loads(read(self.project, ".hx", "log", name))
                for name in os.listdir(os.path.join(self.project, ".hx", "log")) if name.endswith(".json")]
        self.assertEqual(len(logs), 2)
        for log in logs:
            self.assertEqual([s["type"] for s in log["steps"]], ["user_input", "function_call"])
            self.assertEqual(log["steps"][0], said("the task"))

    def test_an_interrupted_turn_leaves_a_conversation_that_continues(self):
        self.model.script = [say("first answer"), call("bash", {"command": "echo $$ > cmd.pid; sleep 300"}),
                             say("after the interrupt")]
        master, slave = pty.openpty()
        process = subprocess.Popen([HX], cwd=self.project, env=self.env(), stdin=slave, stdout=subprocess.PIPE,
                                   stderr=subprocess.DEVNULL, text=True)
        os.close(slave)
        try:
            os.write(master, b"hello\n")
            self.assertEqual(process.stdout.readline(), "first answer\n")
            os.write(master, b"run it\n")
            pid = self.wait_for_pid_file("cmd.pid")
            process.send_signal(signal.SIGINT)
            self.assert_gone(pid)
            os.write(master, b"go on\n")
            self.assertEqual(process.stdout.readline(), "after the interrupt\n")
            os.write(master, b"\x04")
            process.stdout.close()
            self.assertEqual(process.wait(timeout=20), 0)
        finally:
            process.kill()
            os.close(master)
        steps = self.model.requests[2]["input"]
        self.assertEqual([s["type"] for s in steps],
                         ["user_input", "model_output", "user_input", "function_call", "function_result", "user_input"])
        self.assertEqual(steps[4:], [
            {"type": "function_result", "call_id": "call_1", "name": "lua", "result": [part("error: interrupted by the user")], "is_error": True}, said("go on")])

    def test_an_interrupted_request_leaves_a_conversation_that_continues(self):
        self.model.script = [("hang", 30), say("after the interrupt")]
        master, slave = pty.openpty()
        process = subprocess.Popen([HX], cwd=self.project, env=self.env(), stdin=slave, stdout=subprocess.PIPE,
                                   stderr=subprocess.DEVNULL, text=True)
        os.close(slave)
        try:
            os.write(master, b"hello\n")
            self.assertTrue(self.model.hanging.wait(timeout=20))
            started = time.monotonic()
            process.send_signal(signal.SIGINT)
            os.write(master, b"again\n")
            self.assertEqual(process.stdout.readline(), "after the interrupt\n")
            self.assertLess(time.monotonic() - started, 10)
            os.write(master, b"\x04")
            process.stdout.close()
            self.assertEqual(process.wait(timeout=20), 0)
        finally:
            process.kill()
            os.close(master)
        self.assertEqual(self.model.requests[1]["input"], [said("hello", "again")])

    def test_before_finish_is_not_called_on_an_interrupted_turn(self):
        self.overlay("""
function M.before_finish(reply)
    host.log("Completion check ran")
end
""")
        self.model.script = [("hang", 30)]
        with subprocess.Popen([HX, "go"], cwd=self.project, env=self.env(), stdout=subprocess.PIPE,
                              stderr=subprocess.PIPE, text=True) as process:
            try:
                self.assertTrue(self.model.hanging.wait(timeout=10))
                process.send_signal(signal.SIGINT)
                out, err = process.communicate(timeout=20)
                self.assertEqual((process.returncode, out), (130, ""), err)
                self.assertNotIn("Completion check ran", err)
            finally:
                process.kill()
        done = self.run_hx("go again", script=[say("done")])
        self.assertEqual((done.returncode, done.stdout), (0, "done\n"), done.stderr)
        self.assertIn("Completion check ran", done.stderr)

    def test_a_failed_turn_returns_to_the_prompt(self):
        self.model.script = [call("bash", {"command": "echo ran"}), (400, {"error": {"message": "no such model"}}),
                             say("after the failure")]
        master, slave = pty.openpty()
        with open(os.path.join(self.root, "stderr"), "w+") as errors:
            process = subprocess.Popen([HX], cwd=self.project, env=self.env(), stdin=slave, stdout=subprocess.PIPE,
                                       stderr=errors, text=True)
            os.close(slave)
            try:
                os.write(master, b"hello\n")
                os.write(master, b"again\n")
                self.assertEqual(process.stdout.readline(), "after the failure\n")
                os.write(master, b"\x04")
                process.stdout.close()
                self.assertEqual(process.wait(timeout=20), 0)
            finally:
                process.kill()
                os.close(master)
            errors.seek(0)
            self.assertIn("no such model", errors.read())
        self.assertEqual(len(self.model.requests), 3)
        steps = self.model.requests[2]["input"]
        self.assertEqual([s["type"] for s in steps], ["user_input", "function_call", "function_result", "user_input"])
        self.assertEqual(steps[2:], [{"type": "function_result", "call_id": "call_1", "name": "lua", "result": [part("ran\n[exit 0]")]}, said("again")])

    def test_a_failed_before_turn_leaves_the_task_out_of_history(self):
        self.overlay("""
function M.before_turn(task)
    if task == "rejected task" then
        error("startup check failed")
    end
    return "Context for " .. task
end
""")
        self.model.script = [say("done")]
        master, slave = pty.openpty()
        with subprocess.Popen([HX], cwd=self.project, env=self.env(), stdin=slave, stdout=subprocess.PIPE,
                              stderr=subprocess.PIPE, text=True) as process:
            os.close(slave)
            try:
                os.write(master, b"rejected task\naccepted task\n\x04")
                out, err = process.communicate(timeout=20)
                self.assertEqual((process.returncode, out), (0, "done\n"), err)
                self.assertIn("startup check failed", err)
            finally:
                process.kill()
                os.close(master)
        self.assertEqual([request["input"] for request in self.model.requests],
                         [[said("accepted task", "Context for accepted task")]])

    def test_a_pasted_message_is_one_message(self):
        self.model.script = [say("one"), say("two"), say("three")]
        master, slave = pty.openpty()
        with open(os.path.join(self.root, "stderr"), "w+b") as errors:
            process = subprocess.Popen([HX], cwd=self.project, env=self.env(), stdin=slave, stdout=subprocess.PIPE,
                                       stderr=errors, text=True)
            os.close(slave)
            try:
                os.write(master, b"\x1b[200~first line\nsecond line\nthird\x1b[201~\n")
                self.assertEqual(process.stdout.readline(), "one\n")
                self.assertEqual(len(self.model.requests), 1)
                os.write(master, b"plain\n")
                self.assertEqual(process.stdout.readline(), "two\n")
                os.write(master, b"before \x1b[200~a\nb\x1b[201~ after\n")
                self.assertEqual(process.stdout.readline(), "three\n")
                os.write(master, b"\x04")
                process.stdout.close()
                self.assertEqual(process.wait(timeout=20), 0)
            finally:
                process.kill()
                os.close(master)
            errors.seek(0)
            written = errors.read()
        self.assertEqual(len(self.model.requests), 3)
        self.assertEqual(self.model.requests[0]["input"], [said("first line\nsecond line\nthird")])
        self.assertEqual(self.model.requests[1]["input"][2], said("plain"))
        self.assertEqual(self.model.requests[2]["input"][4], said("before a\nb after"))
        self.assertIn(b"\x1b[?2004h> ", written)
        self.assertGreater(written.rfind(b"\x1b[?2004l"), written.rfind(b"\x1b[?2004h"))

    def test_a_paste_cut_short_by_the_end_of_input_is_sent(self):
        self.model.script = [say("got it")]
        master, slave = pty.openpty()
        process = subprocess.Popen([HX], cwd=self.project, env=self.env(), stdin=slave, stdout=subprocess.PIPE,
                                   stderr=subprocess.DEVNULL, text=True)
        os.close(slave)
        try:
            os.write(master, b"\x1b[200~cut\nshort\n\x04")
            self.assertEqual(process.stdout.readline(), "got it\n")
            process.stdout.close()
            self.assertEqual(process.wait(timeout=20), 0)
        finally:
            process.kill()
            os.close(master)
        self.assertEqual(self.model.requests[0]["input"], [said("cut\nshort")])

    def test_a_stop_at_the_prompt_turns_paste_off(self):
        master, slave = pty.openpty()
        with open(os.path.join(self.root, "stderr"), "w+b") as errors:
            process = subprocess.Popen([HX], cwd=self.project, env=self.env(), stdin=slave, stdout=subprocess.DEVNULL,
                                       stderr=errors)
            os.close(slave)
            try:
                deadline = time.monotonic() + 20
                while "> " not in read(errors.name) and time.monotonic() < deadline:
                    time.sleep(0.05)
                os.write(master, b"\x1b[200~half a paste\n")
                time.sleep(0.3)
                process.send_signal(signal.SIGINT)
                self.assertEqual(process.wait(timeout=20), 130)
            finally:
                process.kill()
                os.close(master)
            errors.seek(0)
            written = errors.read()
        self.assertTrue(written.endswith(b"\x1b[?2004l\n"), written)
        self.assertEqual(self.model.requests, [])

    def test_a_tool_cannot_swallow_an_interrupt(self):
        code = "local ok, err = pcall(host.sh, 'echo $$ > cmd.pid; sleep 300') return 'swallowed: ' .. tostring(err)"
        self.model.script = [call("lua", {"code": code}), say("after the interrupt")]
        master, slave = pty.openpty()
        process = subprocess.Popen([HX], cwd=self.project, env=self.env(), stdin=slave, stdout=subprocess.PIPE,
                                   stderr=subprocess.DEVNULL, text=True)
        os.close(slave)
        try:
            os.write(master, b"run it\n")
            pid = self.wait_for_pid_file("cmd.pid")
            process.send_signal(signal.SIGINT)
            self.assert_gone(pid)
            os.write(master, b"go on\n")
            self.assertEqual(process.stdout.readline(), "after the interrupt\n")
            os.write(master, b"\x04")
            process.stdout.close()
            self.assertEqual(process.wait(timeout=20), 0)
        finally:
            process.kill()
            os.close(master)
        self.assertEqual(self.model.requests[1]["input"][2:], [
            {"type": "function_result", "call_id": "call_1", "name": "lua", "result": [part("error: interrupted by the user")], "is_error": True}, said("go on")])

    def run_interrupted(self, source):
        with open(os.path.join(self.project, "s.luau"), "w") as f:
            f.write(source)
        process = subprocess.Popen([HX, "--run", "s.luau"], cwd=self.project, env=self.env(), stdout=subprocess.PIPE,
                                   stderr=subprocess.PIPE, text=True)
        pid = self.wait_for_pid_file("cmd.pid")
        process.send_signal(signal.SIGINT)
        out, _ = process.communicate(timeout=20)
        self.assert_gone(pid)
        return process.returncode, out

    def test_pcall_cannot_swallow_an_interrupt(self):
        code, out = self.run_interrupted("print(pcall(host.sh, 'echo $$ > cmd.pid; sleep 20'))\nprint('after')\n")
        self.assertEqual((code, out), (130, ""))

    def test_host_try_is_where_an_interrupt_ends(self):
        code, out = self.run_interrupted(
            "print(host.try(host.sh, 'echo $$ > cmd.pid; sleep 20'))\nprint(host.sh('echo carries on').out)\n")
        self.assertEqual((code, out), (0, "false\tinterrupted\ncarries on\n\n"))

    def test_input_still_reads_after_an_interrupted_read(self):
        with open(os.path.join(self.project, "s.luau"), "w") as f:
            f.write("print('ready')\nprint(host.try(host.input))\nprint(host.input())\n")
        process = subprocess.Popen([HX, "--run", "s.luau"], cwd=self.project, env=self.env(), stdin=subprocess.PIPE,
                                   stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
        self.assertEqual(process.stdout.readline(), "ready\n")
        time.sleep(0.3)
        process.send_signal(signal.SIGINT)
        self.assertEqual(process.stdout.readline(), "false\tinterrupted\n")
        out, _ = process.communicate("a line\n", timeout=20)
        self.assertEqual((process.returncode, out), (0, "a line\n"))

    def test_an_inner_scope_does_not_end_an_interrupt(self):
        code, out = self.run_interrupted(
            "local inner\n"
            "local ok, err = host.try(function()\n"
            "  inner = { host.timed(30, host.sh, 'echo $$ > cmd.pid; sleep 20') }\n"
            "  host.sh('touch never.txt')\n"
            "end)\n"
            "print(ok, err, inner[1], inner[2])\n")
        self.assertEqual((code, out), (0, "false\tinterrupted\tfalse\tinterrupted\n"))
        self.assertFalse(os.path.exists(os.path.join(self.project, "never.txt")))

    def test_a_second_signal_kills_what_the_model_started(self):
        with open(os.path.join(self.project, "s.luau"), "w") as f:
            f.write("host.sh(\"setsid sh -c 'echo $$ > daemon.pid; exec sleep 300' > /dev/null 2>&1 < /dev/null &\")\n"
                    "local t = string.split(string.rep('b,a,c,', 8000000), ',')\n"
                    "host.sh(\"sh -c 'echo $$ > child.pid; exec sleep 300' > /dev/null 2>&1 &\")\n"
                    "table.sort(t)\n")
        process = subprocess.Popen([HX, "--run", "s.luau"], cwd=self.project, env=self.env(),
                                   stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        self.addCleanup(kill_quietly, process.pid)
        daemon = self.wait_for_pid_file("daemon.pid")
        for _ in range(600):
            if os.path.exists(os.path.join(self.project, "child.pid")):
                break
            time.sleep(0.05)
        child = self.wait_for_pid_file("child.pid")
        for pid in (daemon, child):
            self.addCleanup(kill_quietly, pid)
        time.sleep(0.3)
        process.send_signal(signal.SIGINT)
        time.sleep(0.3)
        self.assertIsNone(process.poll(), "the first signal ended the run: the test did not get hx stuck")
        process.send_signal(signal.SIGINT)
        self.assertEqual(process.wait(timeout=20), 130)
        self.assert_gone(daemon)
        self.assert_gone(child)

    def test_without_the_sandbox_the_model_is_told_so(self):
        outside = os.path.join(self.root, "outside.txt")
        done = self.run_hx("--no-sandbox", "go", script=[call("bash", {"command": f"echo x > {outside} && echo wrote"}), say("ok")])
        self.assertEqual(done.returncode, 0, done.stderr)
        self.assertEqual(self.tool_results(), ["wrote\n[exit 0]"])
        self.assertIn("Nothing confines you", self.model.requests[0]["system_instruction"])
        self.assertNotIn("The kernel confines you", self.model.requests[0]["system_instruction"])

    def assert_gone(self, pid):
        for _ in range(100):
            try:
                os.kill(pid, 0)
            except ProcessLookupError:
                return
            try:
                if read(f"/proc/{pid}/stat").rsplit(")", 1)[1].split()[0] == "Z":
                    return
            except FileNotFoundError:
                return
            time.sleep(0.05)
        self.fail(f"process {pid} is still alive")

    def test_a_write_that_fails_part_way_leaves_the_old_content(self):
        with open(os.path.join(self.project, "f.txt"), "w") as f:
            f.write("old\n")
        with open(os.path.join(self.project, "s.luau"), "w") as f:
            f.write("print(host.write('f.txt', string.rep('x', 100000)))\nprint(table.concat(host.list('.'), ' '))\n")
        done = subprocess.run(["bash", "-c", 'ulimit -f 1 && trap "" XFSZ && exec "$0" --run s.luau', HX],
                              cwd=self.project, env=self.env(), capture_output=True, text=True, timeout=60)
        self.assertEqual(done.returncode, 0, done.stderr)
        self.assertEqual(done.stdout, "nil\tf.txt: File too large\nf.txt s.luau\n")
        self.assertEqual(read(self.project, "f.txt"), "old\n")

    def test_a_write_killed_part_way_leaves_the_file_whole(self):
        with open(os.path.join(self.project, "s.luau"), "w") as f:
            f.write("local big = string.rep('x', 32 * 1024 * 1024)\n"
                    "while true do host.write('f.txt', big) end\n")
        process = subprocess.Popen([HX, "--run", "s.luau"], cwd=self.project, env=self.env(),
                                   stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        self.addCleanup(kill_quietly, process.pid)
        for _ in range(200):
            if os.path.exists(os.path.join(self.project, "f.txt")):
                break
            time.sleep(0.05)
        time.sleep(0.5)
        process.kill()
        process.wait(timeout=20)
        self.assertEqual(os.path.getsize(os.path.join(self.project, "f.txt")), 32 * 1024 * 1024)

    def test_a_lone_rw_file_is_written_in_place(self):
        outside = os.path.join(self.root, "lone.txt")
        with open(outside, "w") as f:
            f.write("old")
        done = self.run_hx("--rw", outside, "go", script=[call("write", {"path": outside, "content": "new"}), say("ok")])
        self.assertEqual(done.returncode, 0, done.stderr)
        self.assertEqual(self.tool_results(), [f"wrote 3 bytes to {outside}"])
        self.assertEqual(read(outside), "new")
        self.assertEqual(sorted(os.listdir(self.root)), ["home", "lone.txt", "project"])

    def as_ordinary_user(self):
        if os.geteuid() != 0:
            return []
        os.chmod(self.root, 0o755)
        for path in (self.project, self.home):
            os.chown(path, 65534, 65534)
        return ["setpriv", "--reuid=65534", "--regid=65534", "--clear-groups"]

    def test_a_read_only_file_is_not_replaced(self):
        become = self.as_ordinary_user()
        target = os.path.join(self.project, "ro.txt")
        with open(target, "w") as f:
            f.write("old")
        os.chmod(target, 0o444)
        owner = os.stat(self.project)
        os.chown(target, owner.st_uid, owner.st_gid)
        with open(os.path.join(self.project, "s.luau"), "w") as f:
            f.write("print(host.write('ro.txt', 'new'))\n")
        done = subprocess.run([*become, HX, "--run", "s.luau"], cwd=self.project, env=self.env(TMPDIR=self.home),
                              capture_output=True, text=True, timeout=60)
        self.assertEqual(done.returncode, 0, done.stderr)
        self.assertEqual(done.stdout, "nil\tro.txt: Permission denied\n")
        self.assertEqual(read(target), "old")
        self.assertEqual(sorted(os.listdir(self.project)), ["ro.txt", "s.luau"])

    def test_a_walk_names_the_directory_it_cannot_read(self):
        become = self.as_ordinary_user()
        locked = os.path.join(self.project, "sub", "locked")
        os.makedirs(locked)
        os.chmod(locked, 0o700 if os.geteuid() == 0 else 0)
        with open(os.path.join(self.project, "s.luau"), "w") as f:
            f.write("print(host.walk('.'))\nprint(host.walk('sub/'))\nprint(#host.walk('.', {depth = 1}))\n")
        try:
            done = subprocess.run([*become, HX, "--run", "s.luau"], cwd=self.project, env=self.env(TMPDIR=self.home),
                                  capture_output=True, text=True, timeout=60)
        finally:
            os.chmod(locked, 0o700)
        self.assertEqual(
            (done.returncode, done.stdout),
            (0, "nil\t./sub/locked: Permission denied\nnil\tsub/locked: Permission denied\n2\n"),
            done.stderr,
        )

    def test_a_primitive_rejects_an_option_it_does_not_take(self):
        script = ("print(pcall(host.sh, 'true', {timeout_secs = 1}))\n"
                  "print(pcall(host.sh, 'true', {['timeout\\0x'] = 1}))\n"
                  "print(pcall(host.read, 'a', {max = 1}))\n"
                  "print(pcall(host.write, 'a', 'b', {create = true}))\n"
                  "print(pcall(host.walk, '.', {'*.py'}))\n"
                  "print(pcall(host.post, 'exa', '{}', {timeouts = 1}))\n"
                  "print(pcall(host.spawn, {dir = '.'}, print))\n"
                  "print(pcall(json.encode, {}, {indents = 2}))\n"
                  "print(host.stat('a'))\n"
                  "print(pcall(host.walk, '.', '*.py'))\n"
                  "print(pcall(host.sh, 'true', 5))\n"
                  "print(pcall(host.post, 'exa', '{}', 5))\n")
        done = self.run_hx("--run", "-", stdin=script)
        self.assertEqual(done.returncode, 0, done.stderr)
        lines = done.stdout.splitlines()
        self.assertEqual(len(lines), 12, done.stdout)
        for line, name in zip(lines, ("host.sh", "host.sh", "host.read", "host.write", "host.walk", "host.post",
                                      "host.spawn", "json.encode")):
            self.assertRegex(line, rf"^false\t.*{name}: unknown option")
        self.assertTrue(lines[8].startswith("nil\t"), lines[8])
        for line in lines[9:]:
            self.assertRegex(line, r"^false\t.*table expected")

    def test_a_trust_root_out_of_reach_does_not_stop_hx(self):
        become = self.as_ordinary_user()
        locked = os.path.join(self.root, "locked")
        os.makedirs(locked)
        with open(os.path.join(locked, "ca.pem"), "w") as f:
            f.write("roots")
        os.chmod(locked, 0o700 if os.geteuid() == 0 else 0)
        with open(os.path.join(self.project, "s.luau"), "w") as f:
            f.write("print(host.sandboxed)\n")
        env = self.env(TMPDIR=self.home, REQUESTS_CA_BUNDLE=os.path.join(locked, "ca.pem"))
        for name in ("SSL_CERT_FILE", "SSL_CERT_DIR", "CURL_CA_BUNDLE", "NODE_EXTRA_CA_CERTS", "GIT_SSL_CAINFO",
                     "CARGO_HTTP_CAINFO", "AWS_CA_BUNDLE", "NIX_SSL_CERT_FILE"):
            env.pop(name, None)
        try:
            done = subprocess.run([*become, HX, "--run", "s.luau"], cwd=self.project, env=env, capture_output=True,
                                  text=True, timeout=60)
        finally:
            os.chmod(locked, 0o700)
        self.assertEqual((done.returncode, done.stdout), (0, "true\n"), done.stderr)

    def test_a_fifo_is_read_and_written_within_the_time_limit(self):
        script = ("host.sh('mkfifo fifo')\n"
                  "print(host.timed(1, host.read, 'fifo'))\n"
                  "print(host.timed(1, host.write, 'fifo', 'x'))\n"
                  "host.sh(\"(sleep 0.2; printf 'one '; sleep 0.2; printf two) > fifo &\")\n"
                  "print(host.timed(10, host.read, 'fifo'))\n"
                  "host.sh('cat fifo > got.txt &')\n"
                  "print(host.timed(10, host.write, 'fifo', string.rep('y', 200000)))\n"
                  "host.sh('(exec 3<fifo; sleep 30) & sleep 0.2')\n"
                  "print(host.timed(1, host.write, 'fifo', string.rep('y', 200000)))\n"
                  "print(host.read('/dev/null'), host.write('/dev/null', 'x'))\n")
        started = time.monotonic()
        done = self.run_hx("--run", "-", stdin=script)
        self.assertEqual(done.returncode, 0, done.stderr)
        self.assertEqual(done.stdout, "true\tnil\tfifo: timed out\n" * 2 + "true\tone two\ntrue\ttrue\n"
                                      "true\tnil\tfifo: timed out\n\ttrue\n")
        self.assertLess(time.monotonic() - started, 20)
        for _ in range(100):
            if os.path.getsize(os.path.join(self.project, "got.txt")) == 200000:
                break
            time.sleep(0.05)
        self.assertEqual(os.path.getsize(os.path.join(self.project, "got.txt")), 200000)

    def test_a_stop_reaches_a_read_of_a_fifo(self):
        code, out = self.run_interrupted(
            "host.sh('mkfifo fifo')\n"
            "host.sh(\"sh -c 'exec 3> fifo; echo $$ > cmd.pid; exec sleep 300' > /dev/null 2>&1 &\")\n"
            "print(host.try(host.read, 'fifo'))\nprint('after')\n")
        self.assertEqual((code, out), (0, "false\tinterrupted\nafter\n"))

    def test_the_model_extends_itself_and_the_extension_stays(self):
        module = "-- shouts a word\nreturn { shout = function(w) return w:upper() .. '!' end }\n"
        done = self.run_hx("go", script=[
            call("write", {"path": ".hx/ext/shout.luau", "content": module}, "c1"),
            call("lua", {"code": "return ext('shout').shout('hey')"}, "c2"),
            say("ok")])
        self.assertEqual(done.returncode, 0, done.stderr)
        self.assertEqual(self.tool_results()[1], "HEY!")
        self.assertNotIn("- shout", self.model.requests[0]["system_instruction"])
        self.assertIn("the loop built into hx", self.model.requests[0]["system_instruction"])
        self.assertIn("Never sleep or poll to wait for something outside your control", self.model.requests[0]["system_instruction"])
        self.assertNotIn("running you is .hx/loop.luau", self.model.requests[0]["system_instruction"])
        history = self.model.requests[-1]["input"] + [text("ok")]
        self.run_hx("again", script=[say("ok")])
        self.assertIn("- shout: shouts a word", self.model.requests[-1]["system_instruction"])
        logs = [json.loads(read(self.project, ".hx", "log", name))
                for name in os.listdir(os.path.join(self.project, ".hx", "log")) if name.endswith(".json")]
        self.assertEqual(sorted(log["steps"][0]["content"][0]["text"] for log in logs), ["again", "go"])
        first = next(log for log in logs if log["steps"][0]["content"][0]["text"] == "go")
        self.assertEqual(first["steps"], history)
        saved = next(log for log in logs if log["steps"][0]["content"][0]["text"] == "again")
        self.assertEqual(saved["system"], self.model.requests[-1]["system_instruction"])
        self.assertEqual(read(self.project, ".hx", "log", ".gitignore"), "*\n")
        git = dict(cwd=self.project, env=self.env(), capture_output=True, text=True, check=True)
        subprocess.run(["git", "init", "-q"], **git)
        subprocess.run(["git", "add", "-A"], **git)
        self.assertEqual(subprocess.run(["git", "ls-files"], **git).stdout, ".hx/ext/shout.luau\n")

    def test_web_goes_to_exa_with_its_key_alone(self):
        tools = Tools()
        self.addCleanup(tools.server_close)
        self.addCleanup(tools.shutdown)
        exa_key = "exa-web-key-42"
        code = ("local web = ext('web') print(web.search('luau language', {count = 3})) "
                "print(pcall(web.fetch, 'https://gone.example')) return web.fetch('https://luau.org')")
        done = self.run_hx("go", HX_EXA_URL=tools.url + "/search", HX_EXA_CONTENTS_URL=tools.url + "/contents",
                           EXA_API_KEY=exa_key, script=[
            call("lua", {"code": code}, "c1"),
            call("bash", {"command": "env"}, "c2"),
            say("ok")])
        self.assertEqual(done.returncode, 0, done.stderr)
        result = self.tool_results()[0]
        self.assertIn("1. Luau (2026-08-26)\n   https://luau.org\n"
                      "   Luau is a small fast language. ... It has gradual types.", result)
        self.assertIn("false\tweb.fetch: Exa could not read https://gone.example: CRAWL_NOT_FOUND", result)
        self.assertIn("# Luau\n\nA small fast language.", result)
        self.assertEqual([r["path"] for r in tools.requests], ["/exa/search", "/exa/contents", "/exa/contents"])
        for r in tools.requests:
            self.assertEqual(r["headers"]["x-api-key"], exa_key)
            self.assertNotIn("authorization", r["headers"])
            self.assertNotIn("x-goog-api-key", r["headers"])
        self.assertEqual(json.loads(tools.requests[0]["body"]),
                         {"query": "luau language", "type": "auto", "numResults": 3, "contents": {"highlights": True}})
        self.assertEqual(json.loads(tools.requests[2]["body"]), {"ids": ["https://luau.org"], "text": True})
        self.assertEqual(self.model.headers[0]["x-goog-api-key"], KEY)
        self.assertNotIn(exa_key, json.dumps(self.model.requests))
        self.assertNotIn(exa_key, self.tool_results()[1])
        self.assertIn("- web (built in): searches the web", self.model.requests[0]["system_instruction"])

    def test_exa_deep_search_goes_to_exa_with_its_key_alone(self):
        tools = Tools()
        self.addCleanup(tools.server_close)
        self.addCleanup(tools.shutdown)
        exa_key = "exa-key-77"
        code = ("local r = ext('exa').deep('what is luau', 'prefer luau.org; pull the type system', "
                "{queries = {'luau gradual typing'}}) "
                "assert(r.answer and r.results[1].highlights[2] and r.grounding[1].field == 'content' "
                "and r.cost == 0.012) return r")
        done = self.run_hx("go", HX_EXA_URL=tools.url + "/search", EXA_API_KEY=exa_key,
                           script=[call("lua", {"code": code}, "c1"),
                                   call("bash", {"command": "env"}, "c2"),
                                   say("ok")])
        self.assertEqual(done.returncode, 0, done.stderr)
        results = self.tool_results()
        self.assertIn("Luau is a fast, small, gradually typed language.\n\nnotice: site: removed.\n\nSources:\n"
                      "1. Luau (2026-08-26)\n   https://luau.org\n"
                      "   Luau is a small fast language. ... It has gradual types.", results[0])
        self.assertEqual([r["path"] for r in tools.requests], ["/exa/search"])
        request = tools.requests[0]
        self.assertEqual(request["headers"]["x-api-key"], exa_key)
        self.assertNotIn("authorization", request["headers"])
        body = json.loads(request["body"])
        self.assertEqual({k: body[k] for k in ("query", "objective", "additionalQueries", "type", "numResults",
                                               "contents")},
                         {"query": "what is luau", "objective": "prefer luau.org; pull the type system",
                          "additionalQueries": ["luau gradual typing"], "type": "deep", "numResults": 10,
                          "contents": {"highlights": True}})
        self.assertEqual(body["outputSchema"]["type"], "text")
        self.assertIn("exa warning: x is ignored.", done.stderr)
        self.assertNotIn("x is ignored", json.dumps(self.model.requests))
        self.assertNotIn(exa_key, json.dumps(self.model.requests))
        self.assertNotIn(exa_key, results[1])
        system = self.model.requests[0]["system_instruction"]
        self.assertIn("- exa (built in): researches a question", system)

    def test_an_endpoint_named_at_startup_is_reached_with_its_own_key(self):
        tools = Tools()
        self.addCleanup(tools.server_close)
        self.addCleanup(tools.shutdown)
        key = "my-api-key-31"
        done = self.run_hx("--endpoint", "my-api=" + tools.url + "/contents", "--endpoint", "bare=" + tools.url + "/search",
                           "go", MY_API_API_KEY=key, script=[
                               call("lua", {"code": "return host.post('my-api', '{\"url\":\"u\"}')"}, "c1"),
                               call("lua", {"code": "return host.post('bare', '{}')"}, "c2"),
                               call("lua", {"code": "return host.endpoints['my-api'], host.endpoints.bare"}, "c3"),
                               call("bash", {"command": "env"}, "c4"),
                               call("lua", {"code": "return host.post('my-api', { a = 'b' })"}, "c5"),
                               say("ok")])
        self.assertEqual(done.returncode, 0, done.stderr)
        results = self.tool_results()
        self.assertIn("200\n", results[0])
        self.assertIn("A small fast language.", results[0])
        self.assertEqual([r["path"] for r in tools.requests], ["/exa/contents"])
        self.assertIn("string expected", results[4])
        self.assertEqual(tools.requests[0]["headers"]["authorization"], "Bearer " + key)
        self.assertEqual(tools.requests[0]["body"], b'{"url":"u"}')
        self.assertIn("no BARE_API_KEY", results[1])
        self.assertEqual(results[2], "true\nfalse")
        self.assertNotIn(key, results[3])
        self.assertNotIn(key, json.dumps(self.model.requests))
        for pair, said in (("exa=https://x.test", "there is an endpoint named exa already"),
                           ("session=https://x.test", "there is an endpoint named session already"),
                           ("My=https://x.test", "a name is up to 40 lower-case letters"),
                           ("mine", "it takes NAME=URL"),
                           ("mine=ftp://x.test", "the URL starts with https:// or http://")):
            refused = self.run_hx("--endpoint", pair, "go")
            self.assertEqual(refused.returncode, 2, refused.stderr)
            self.assertIn(said, refused.stderr)
        twice = self.run_hx("--endpoint", "mine=https://x.test", "--endpoint", "mine=https://y.test", "go")
        self.assertIn("there is an endpoint named mine already", twice.stderr)
        self.assertIn("--resume goes on with the agent's conversation",
                      self.run_hx("--resume", "last", "--run", "x.luau").stderr)

    def test_oversized_response_fails_without_downloading_all_bytes(self):
        stop = threading.Event()

        class HugeHandler(http.server.BaseHTTPRequestHandler):
            def do_POST(self):
                length = int(self.headers.get("Content-Length", "0"))
                if length:
                    self.rfile.read(length)
                self.send_response(200)
                self.send_header("Content-Type", "application/json")
                self.send_header("Content-Length", str(270 * 1024 * 1024))
                self.end_headers()
                stop.wait(10)

            def log_message(self, *args):
                pass

        class HugeServer(http.server.ThreadingHTTPServer):
            daemon_threads = True

        server = HugeServer(("127.0.0.1", 0), HugeHandler)
        self.addCleanup(server.server_close)
        self.addCleanup(server.shutdown)
        self.addCleanup(stop.set)
        threading.Thread(target=server.serve_forever, daemon=True).start()
        url = f"http://127.0.0.1:{server.server_address[1]}/huge"
        started = time.monotonic()
        done = self.run_hx("--endpoint", f"huge={url}", "--run", "-", stdin="print(host.post('huge', '{}'))\n",
                           HUGE_API_KEY="k")
        self.assertEqual(done.returncode, 0, done.stderr)
        self.assertEqual(done.stdout, "nil\tthe response body exceeds 256 MiB\n")
        self.assertLess(time.monotonic() - started, 5)

    def test_without_an_exa_key_the_tools_say_so(self):
        done = self.run_hx("go", script=[
            call("lua", {"code": "return ext('web').search('luau')"}, "c1"),
            call("lua", {"code": "return ext('web').fetch('https://luau.org')"}, "c2"),
            call("lua", {"code": "return host.post('contents', '{}')"}, "c3"),
            call("lua", {"code": "return ext('exa').deep('luau', 'why')"}, "c4"),
            call("lua", {"code": "return host.post('exa', '{}')"}, "c5"),
            say("ok")])
        self.assertEqual(done.returncode, 0, done.stderr)
        results = self.tool_results()
        self.assertIn("without EXA_API_KEY", results[0])
        self.assertIn("without EXA_API_KEY", results[1])
        self.assertIn("no EXA_API_KEY", results[2])
        self.assertIn("without EXA_API_KEY", results[3])
        self.assertIn("no EXA_API_KEY", results[4])
        system = self.model.requests[0]["system_instruction"]
        for name in ("bytes", "csv", "data", "http", "path", "search", "text"):
            description = read(REPO, "lua", "ext", name + ".luau").splitlines()[0].removeprefix("-- ")
            self.assertIn(f"- {name} (built in): {description}", system.splitlines())
        for keyed in ("- web", "- exa"):
            self.assertNotIn(keyed, system)

    def test_project_notes_reach_the_system_prompt(self):
        os.makedirs(os.path.join(self.project, ".hx"))
        with open(os.path.join(self.project, ".hx", "prompt.md"), "w") as f:
            f.write("Run the tests with make check.")
        self.run_hx("go", script=[say("ok")])
        self.assertIn("Run the tests with make check.", self.model.requests[0]["system_instruction"])

    def test_the_hx_skill_is_built_in_and_a_project_s_own_takes_its_place(self):
        done = self.run_hx("go", script=[call("lua", {"code": "return skill('hx')"}, "c1"), say("ok")])
        self.assertEqual(done.returncode, 0, done.stderr)
        self.assertIn("\n- hx (built in): Use, extend or change hx", self.model.requests[0]["system_instruction"])
        self.assertIn('skill("hx") says which of these a need calls for', self.model.requests[0]["system_instruction"])
        body = read(REPO, ".agents", "skills", "hx", "SKILL.md").split("---\n", 2)[2].strip()
        self.assertEqual(self.tool_results()[0], "[skill hx, built into hx. Every path in it is the project's.]\n\n" + body)
        os.makedirs(os.path.join(self.project, ".hx", "skills", "hx"))
        with open(os.path.join(self.project, ".hx", "skills", "hx", "SKILL.md"), "w") as f:
            f.write("---\nname: hx\ndescription: This project's own.\n---\nOurs.\n")
        self.run_hx("again", script=[call("lua", {"code": "return skill('hx')"}, "c2"), say("ok")])
        self.assertIn("\n- hx: This project's own.", self.model.requests[-2]["system_instruction"])
        self.assertNotIn("hx (built in)", self.model.requests[-2]["system_instruction"])
        self.assertEqual(self.tool_results()[1], "[skill hx, in .hx/skills/hx/. A path in it that names one of the skill's "
                         "own files is relative to that directory; everything else is the project's.]\n\nOurs.")

    def test_the_hx_skill_s_extension_example_works_as_written(self):
        skill = read(REPO, ".agents", "skills", "hx", "SKILL.md")
        os.makedirs(os.path.join(self.project, "src"))
        for name, source in (("a.c", "// TODO one\nint a; // TODO two\n"), ("b.c", "int b;\n")):
            with open(os.path.join(self.project, "src", name), "w") as f:
                f.write(source)
        os.makedirs(os.path.join(self.project, ".hx", "ext"))
        with open(os.path.join(self.project, ".hx", "ext", "todo.luau"), "w") as f:
            f.write(fenced(skill, "counts TODO comments per file"))
        tried = self.shell(fenced(skill, 'loop.ext("NAME").count("src")').replace("NAME", "todo"))
        self.assertEqual((tried.returncode, tried.stdout), (0, "src/a.c:2\n\n"), tried.stderr)
        done = self.run_hx("go", script=[call("lua", {"code": 'return ext("todo").count("src")'}), say("ok")])
        self.assertEqual(done.returncode, 0, done.stderr)
        self.assertIn("\n- todo: counts TODO comments per file: count(dir) -> text\n", self.model.requests[0]["system_instruction"])
        self.assertEqual(self.tool_results(), ["src/a.c:2\n"])

    def test_the_hx_skill_s_loop_check_tells_a_loop_that_loads_from_one_that_does_not(self):
        check = fenced(read(REPO, ".agents", "skills", "hx", "SKILL.md"), 'print("loop ok")')
        self.assertEqual(self.run_hx("--init").returncode, 0)
        done = self.shell(check)
        self.assertEqual((done.returncode, done.stdout), (0, "loop ok\n"), done.stderr)
        for broken in ("local M = {\n", "return {}\n", "error('no')\n"):
            with open(os.path.join(self.project, ".hx", "loop.luau"), "w") as f:
                f.write(broken)
            done = self.shell(check)
            self.assertEqual((done.returncode, done.stdout), (1, ""), broken)

    def test_the_hx_skill_s_sub_agent_example_works_as_written(self):
        os.makedirs(os.path.join(self.project, ".hx"))
        with open(os.path.join(self.project, ".hx", "loop.luau"), "w") as f:
            f.write(fenced(read(REPO, ".agents", "skills", "hx", "SKILL.md"), 'name = "delegate"'))
        self.model.answer = agent_answers({
            "count the files": [call("bash", {"command": "echo 3"}, "s1"), say("there are three")]})
        done = self.run_hx("go", script=[call("lua", {"code": 'return delegate("count the files")'}, "c1"), say("ok")])
        self.assertEqual(done.returncode, 0, done.stderr)
        self.assertNotIn("--built-in-loop", done.stderr)
        lead = [r for r in self.model.requests if task_of(r) == "go"]
        sub = [r for r in self.model.requests if task_of(r) == "count the files"]
        self.assertEqual((len(lead), len(sub)), (2, 2))
        self.assertIn("- delegate(task) -> text", lead[0]["tools"][0]["description"])
        self.assertEqual(self.tool_results(sub), ["3\n[exit 0]"])
        self.assertEqual(self.tool_results(lead), ["there are three"])
        self.assertEqual((sub[0]["system_instruction"], sub[0]["tools"]), (lead[0]["system_instruction"], lead[0]["tools"]))
        self.assertEqual(done.stdout, "there are three\nok\n")
        self.assertIn("[4 replies, 40 tokens in", done.stderr)
        logs = sorted(os.listdir(os.path.join(self.project, ".hx", "log")))
        self.assertEqual(len([name for name in logs if name.endswith("-sub-1.json")]), 1)

    def test_the_binary_writes_out_its_skill_and_its_loop_as_the_docs_say(self):
        skill = read(REPO, ".agents", "skills", "hx", "SKILL.md")
        done = self.shell(fenced(read(REPO, "docs", "skills.md"), "print(host.skills.hx)"))
        self.assertEqual(done.returncode, 0, done.stderr)
        self.assertEqual(read(self.home, ".claude", "skills", "hx", "SKILL.md"), skill + "\n")
        done = self.shell(re.search(r"`(echo 'print\(host\.default_loop\)' [^`]+)`", skill).group(1))
        self.assertEqual((done.returncode, done.stdout), (0, read(REPO, "lua", "loop.luau") + "\n"), done.stderr)

    def write_files(self, *paths):
        for path in paths:
            os.makedirs(os.path.dirname(os.path.join(self.project, path)), exist_ok=True)
            with open(os.path.join(self.project, path), "w") as f:
                f.write("x\n")

    def test_the_system_prompt_shows_the_files_git_lists(self):
        git = dict(cwd=self.project, env=self.env(), capture_output=True, text=True, check=True)
        subprocess.run(["git", "init", "-q"], **git)
        self.write_files("src/main.c", "src/util/text.c", "README.md", "new.txt", "build/out.o")
        with open(os.path.join(self.project, ".gitignore"), "w") as f:
            f.write("build/\n")
        subprocess.run(["git", "add", "src", "README.md", ".gitignore"], **git)
        self.run_hx("go", script=[say("ok")])
        system = self.model.requests[0]["system_instruction"]
        self.assertIn("5 in all, as git lists them", system)
        self.assertIn("\nsrc/\n  util/\n    text.c\n  main.c\n.gitignore\nREADME.md\nnew.txt", system)
        self.assertNotIn("build/", system)
        self.assertNotIn("out.o", system)
        self.run_hx("--init")
        loop = os.path.join(self.project, ".hx", "loop.luau")
        source = read(loop)
        with open(loop, "w") as f:
            f.write(source.replace("return M", "M.layout_lines = 0\nreturn M"))
        done = self.run_hx("go", script=[say("ok")])
        self.assertNotIn("loop.luau", done.stderr)
        self.assertNotIn("main.c", self.model.requests[-1]["system_instruction"])

    def test_without_git_the_system_prompt_shows_the_project_directory(self):
        self.write_files("src/main.c", "notes.txt")
        self.run_hx("go", script=[say("ok")])
        system = self.model.requests[0]["system_instruction"]
        self.assertIn("its own entries only, since git lists no files here.\nsrc/\nnotes.txt", system)
        self.assertNotIn("main.c", system)

    def test_init_writes_an_overlay_on_the_built_in_loop(self):
        done = self.run_hx("--init")
        self.assertEqual(done.returncode, 0, done.stderr)
        loop = os.path.join(self.project, ".hx", "loop.luau")
        source = read(loop)
        self.assertEqual(source, read(REPO, "lua", "overlay.luau"))
        self.assertIn("host.load(host.default_loop", source)
        self.assertEqual(self.run_hx("--init").returncode, 2)
        done = self.run_hx("go", script=[say("ok")])
        self.assertEqual((done.returncode, done.stdout), (0, "ok\n"), done.stderr)
        with open(loop, "w") as f:
            f.write(source.replace("return M",
                                   'M.model = "project-model"\n'
                                   "local built_in_prompt = M.system_prompt\n"
                                   "function M.system_prompt()\n"
                                   '\treturn built_in_prompt() .. "\\n\\nRun `make check` before you report."\n'
                                   "end\n"
                                   "return M"))
        self.run_hx("go", script=[say("ok")])
        sent = self.model.requests[-1]
        self.assertEqual(sent["model"], "project-model")
        self.assertTrue(sent["system_instruction"].startswith("# Role\n\nYou are a coding agent"))
        self.assertTrue(sent["system_instruction"].endswith("Run `make check` before you report."))

    def test_init_full_copies_the_whole_loop(self):
        done = self.run_hx("--init", "--full")
        self.assertEqual(done.returncode, 0, done.stderr)
        loop = os.path.join(self.project, ".hx", "loop.luau")
        source = read(loop)
        self.assertEqual(source, read(REPO, "lua", "loop.luau"))
        with open(loop, "w") as f:
            f.write(source.replace('M.model = host.model',
                                   'M.model = "project-model"'))
        self.run_hx("go", script=[say("ok")])
        self.assertEqual(self.model.requests[0]["model"], "project-model")

    def broken_loop_stops(self, source, why):
        os.makedirs(os.path.join(self.project, ".hx"), exist_ok=True)
        with open(os.path.join(self.project, ".hx", "loop.luau"), "w") as f:
            f.write(source)
        done = self.run_hx("go", script=[say("never")])
        self.assertEqual(done.returncode, 2, done.stderr)
        self.assertIn(why, done.stderr)
        self.assertIn("Fix it, or pass --built-in-loop to run without it.", done.stderr)
        self.assertEqual(self.model.requests, [])

    def test_a_broken_project_loop_stops_hx(self):
        self.broken_loop_stops("local M = {\n", "does not compile")

    def test_unreadable_project_loop_does_not_fall_back(self):
        os.makedirs(os.path.join(self.project, ".hx", "loop.luau"))
        done = self.run_hx("go")
        self.assertEqual(done.returncode, 2, done.stderr)
        self.assertIn(".hx/loop.luau cannot be read", done.stderr)
        self.assertEqual(self.model.requests, [])

    def test_a_project_loop_that_raises_while_loading_stops_hx(self):
        self.broken_loop_stops("local M = host.load(host.default_loop)()\nM.tools.nope.run = nil\nreturn M\n",
                               "raised an error while loading (.hx/loop.luau:2:")

    def test_a_project_loop_that_is_not_a_module_stops_hx(self):
        for source in ["return {}\n", "local M = host.load(host.default_loop)()\nM.main = nil\nreturn M\n", "print('x')\n"]:
            self.broken_loop_stops(source, "does not return a table with a main function")

    def test_built_in_loop_runs_without_the_project_loop(self):
        os.makedirs(os.path.join(self.project, ".hx"))
        with open(os.path.join(self.project, ".hx", "loop.luau"), "w") as f:
            f.write("local M = {\n")
        done = self.run_hx("--built-in-loop", "go", script=[say("still works")])
        self.assertEqual(done.returncode, 0, done.stderr)
        self.assertEqual(done.stdout, "still works\n")
        self.assertEqual(done.stderr.count(".hx/loop.luau"), 0)
        done = self.run_hx("--built-in-loop", "--run", "x.luau")
        self.assertEqual(done.returncode, 2)
        self.assertIn("--built-in-loop picks the agent's loop", done.stderr)

    def test_an_error_inside_the_project_loop_is_not_a_fallback(self):
        os.makedirs(os.path.join(self.project, ".hx"))
        with open(os.path.join(self.project, ".hx", "loop.luau"), "w") as f:
            f.write("return { main = function() error('main broke', 0) end }\n")
        done = self.run_hx("go", script=[say("never")])
        self.assertEqual(done.returncode, 1)
        self.assertIn("hx: main broke", done.stderr)
        self.assertNotIn("built-in", done.stderr)
        self.assertEqual(self.model.requests, [])

    def test_a_wrong_argument_name_is_named_with_the_right_ones(self):
        with open(os.path.join(self.project, "f.txt"), "w") as f:
            f.write("one two\n")
        done = self.run_hx("go", script=[
            call("lua", {"command": "return 1"}, "c1"),
            call("lua", {"code": "return edit('f.txt', 'one')"}, "c2"),
            call("lua", {"code": "return edit('f.txt', 'one', '1')"}, "c3"),
            say("ok")])
        self.assertEqual(done.returncode, 0, done.stderr)
        self.assertEqual(self.tool_results(), [
            'error: unknown argument "command": lua takes code',
            "error: edit: argument 3 (new) must be a string, not nil; usage: edit(path, old, new, all?)",
            "replaced 1 occurrence in f.txt"])
        self.assertEqual(read(self.project, "f.txt"), "1 two\n")

    def test_one_call_can_do_several_things_and_a_failure_keeps_what_came_before(self):
        with open(os.path.join(self.project, "f.txt"), "w") as f:
            f.write("a\nb\n")
        batch = ("for _, name in {'x', 'y'} do write(name .. '.txt', name) end "
                 "print(edit('f.txt', 'a', 'A')) print(edit('f.txt', 'zzz', 'Z')) print('never')")
        done = self.run_hx("go", script=[call("lua", {"code": batch}), say("ok")])
        self.assertEqual(done.returncode, 0, done.stderr)
        self.assertEqual(self.tool_results(), [
            "replaced 1 occurrence in f.txt\n"
            "error: edit: old text not found in f.txt: read the file again and copy the text exactly"])
        self.assertIs(self.model.requests[1]["input"][-1]["is_error"], True)
        self.assertEqual((read(self.project, "x.txt"), read(self.project, "y.txt")), ("x", "y"))
        self.assertEqual(read(self.project, "f.txt"), "A\nb\n")
        self.assertIn("  write x.txt\n  write y.txt\n  edit f.txt\n  edit f.txt\n", done.stderr)

    def test_a_long_output_is_kept_whole_in_a_file_with_or_without_the_sandbox(self):
        script = ("local loop = host.load(host.default_loop, '=loop')() loop.output_limit = 100 "
                  "local out = loop.tools[1].run({ code = 'return bash(\\'seq 1 5000\\')' }) "
                  "local path = out:match('the whole output is in (%S+)') "
                  "print(path ~= nil and path:sub(1, #host.env('TMPDIR')) == host.env('TMPDIR'), "
                  "path and host.read(path) == host.sh('seq 1 5000').out .. '[exit 0]')")
        for flags in ([], ["--no-sandbox"]):
            done = self.run_hx(*flags, "--run", "-", stdin=script)
            self.assertEqual((done.returncode, done.stdout), (0, "true\ttrue\n"), (flags, done.stderr))

    def test_search_ignores_ripgrep_configuration(self):
        if not shutil.which("rg"):
            self.skipTest("ripgrep is not installed")
        config = os.path.join(self.project, "rg.conf")
        with open(os.path.join(self.project, "note.txt"), "w") as f:
            f.write("needle\ncontext\n")
        for option in ["--count", "--column", "--after-context=1", "--invert-match"]:
            with self.subTest(option=option):
                with open(config, "w") as f:
                    f.write(option + "\n")
                done = self.run_hx(
                    "--run", "-", RIPGREP_CONFIG_PATH=config,
                    stdin='local search = assert(host.load(host.default_loop, "=loop"))().ext("search")\n'
                          'search.ripgrep = true\nprint(tostring(search.grep("needle", { glob = "note.txt" })))\n',
                )
                self.assertEqual(done.returncode, 0, done.stderr)
                self.assertEqual(done.stdout, "note.txt:1: needle\n")

    def test_a_loop_without_tools_sends_an_empty_list(self):
        os.makedirs(os.path.join(self.project, ".hx"))
        with open(os.path.join(self.project, ".hx", "loop.luau"), "w") as f:
            f.write("local M = assert(host.load(host.default_loop, '=loop'))() M.tools = {} return M")
        done = self.run_hx("go", script=[say("ok")])
        self.assertEqual(done.returncode, 0, done.stderr)
        self.assertEqual(self.model.requests[0]["tools"], [])

    def test_control_characters_reach_a_terminal_only_as_text(self):
        words = "\x1b]52;c;aGk=\x07red\x1b[31m!"
        writes = ('host.log("log\\27]0;pwned\\7") _G.print("print\\27]0;pwned\\7") '
                  'return host.input("ask\\27]0;pwned\\7")')
        script = [call("bash", {"command": "true # \x1b]0;title\x07"}, "c1"), call("lua", {"code": writes}, "c2"),
                  say(words)]
        done = self.run_hx("go", script=script, stdin="typed\n")
        self.assertEqual(done.returncode, 0, done.stderr)
        self.assertEqual(done.stdout, words + "\n")
        self.assertIn("bash true # ]0;title", done.stderr)
        self.assertIn("log]0;pwned", done.stderr)
        self.assertIn("ask]0;pwned", done.stderr)
        self.assertNotIn("\x1b", done.stderr)
        self.assertEqual(self.tool_results()[1], "print\x1b]0;pwned\x07\ntyped")
        self.model.script = list(script)
        master, slave = pty.openpty()
        process = subprocess.Popen([HX, "go"], cwd=self.project, env=self.env(), stdin=subprocess.DEVNULL, stdout=slave,
                                   stderr=subprocess.DEVNULL)
        os.close(slave)
        out = b""
        try:
            while True:
                try:
                    chunk = os.read(master, 4096)
                except OSError:
                    break
                if not chunk:
                    break
                out += chunk
            self.assertEqual(process.wait(timeout=20), 0)
        finally:
            process.kill()
            os.close(master)
        self.assertEqual(out, b"]52;c;aGk=red[31m!\r\n")

    def test_run_executes_a_script(self):
        with open(os.path.join(self.project, "s.luau"), "w") as f:
            f.write("print(json.encode(host.args), host.sh('echo hi').out)\n")
        done = self.run_hx("--run", "s.luau", "a", "--b")
        self.assertEqual(done.returncode, 0, done.stderr)
        self.assertEqual(done.stdout, '["a","--b"]\thi\n\n')

    def test_run_distinguishes_empty_and_missing_scripts(self):
        with open(os.path.join(self.project, "empty.luau"), "w"):
            pass
        empty = self.run_hx("--run", "empty.luau")
        self.assertEqual((empty.returncode, empty.stdout), (0, ""), empty.stderr)
        missing = self.run_hx("--run", "missing.luau")
        self.assertEqual(missing.returncode, 2, missing.stderr)
        self.assertIn("cannot read missing.luau:", missing.stderr)
        self.assertEqual(self.model.requests, [])

    def test_a_script_that_returns_main_exits_with_what_main_returns(self):
        done = self.run_hx("--run", "-", "a", stdin="return { main = function() print('ran', host.args[1]) return 3 end }")
        self.assertEqual((done.returncode, done.stdout), (3, "ran\ta\n"), done.stderr)

    def test_a_task_may_start_with_any_word(self):
        done = self.run_hx("run", "the", "tests", script=[say("ok")])
        self.assertEqual(done.returncode, 0, done.stderr)
        self.assertEqual(task_of(self.model.requests[0]), "run the tests")
        done = self.run_hx("init", script=[say("ok")])
        self.assertEqual(done.returncode, 0, done.stderr)
        self.assertEqual(task_of(self.model.requests[-1]), "init")
        self.assertFalse(os.path.exists(os.path.join(self.project, ".hx", "loop.luau")))
        done = self.run_hx("-q", "--", "--verbose", "is", "ignored:", "why?", script=[say("ok")])
        self.assertEqual(done.returncode, 0, done.stderr)
        self.assertEqual(task_of(self.model.requests[-1]), "--verbose is ignored: why?")

    def test_a_script_error_is_reported(self):
        with open(os.path.join(self.project, "s.luau"), "w") as f:
            f.write("error('it broke')\n")
        done = self.run_hx("--run", "s.luau")
        self.assertEqual(done.returncode, 1)
        self.assertIn("s.luau:1: it broke", done.stderr)


    def test_a_narrower_wall_holds_its_command_and_what_it_leaves(self):
        with open(os.path.join(self.project, "secret.txt"), "w") as f:
            f.write("s3cret\n")
        with open(os.path.join(self.project, "wall.luau"), "w") as f:
            f.write("""
local box = host.env("TMPDIR") .. "/box"
local walled = { write = { box } }
local function daemon(pid_file)
	return ("setsid sh -c 'echo $$ > %s; exec sleep 300' > /dev/null 2>&1 < /dev/null & "
		.. "while [ ! -s %s ]; do sleep 0.05; done"):format(pid_file, pid_file)
end
local function state(pid_file)
	return host.sh("ps -o stat= -p $(cat " .. pid_file .. ")").out:sub(1, 1)
end
host.sh({ "mkdir", "-p", box })
host.sh(daemon("plain.pid"))
print(host.sh("cat secret.txt", walled).out)
print(host.sh("echo inside > " .. box .. "/f && cat " .. box .. "/f", walled).out)
host.sh(daemon(box .. "/walled.pid"), walled)
for _ = 1, 100 do
	if state(box .. "/walled.pid") ~= "S" then
		break
	end
	host.sleep(0.05)
end
print(state("plain.pid") == "S", state(box .. "/walled.pid") == "S")
""")
        done = self.run_hx("--run", "wall.luau")
        self.assertEqual(done.returncode, 0, done.stderr)
        denied, inside, alive = (line for line in done.stdout.splitlines() if line)
        self.assertIn("secret.txt: Permission denied", denied)
        self.assertEqual((inside, alive), ("inside", "true\tfalse"))
        self.assertNotIn("s3cret", done.stdout)

    def test_an_inert_path_is_read_and_written_but_runs_nothing(self):
        with open(os.path.join(self.project, "inert.luau"), "w") as f:
            f.write("""
local tmp = host.env("TMPDIR")
local box, held = tmp .. "/box", tmp .. "/held"
host.sh({ "mkdir", "-p", box, held .. "/in" })
for _, dir in { box, held .. "/in" } do
	host.write(dir .. "/tool", "#!/bin/sh\\necho ran\\n")
	host.sh({ "chmod", "+x", dir .. "/tool" })
end
local function try(command, walled)
	local done = host.sh(command, walled)
	print(done.code, (done.out:gsub("%s+$", ""):gsub("^.*: ", "")))
end
try(box .. "/tool", { write = { box } })
try(box .. "/tool", { write = { box }, inert = { box } })
try("echo new > " .. box .. "/f && cat " .. box .. "/f && sh " .. box .. "/tool", { write = { box }, inert = { box } })
try(held .. "/in/tool", { read = { held }, inert = { held .. "/in" } })
try("true", { write = { box }, inert = { "/" } })
print(pcall(host.sh, "true", { inert = "box" }))
""")
        done = self.run_hx("--run", "inert.luau")
        self.assertEqual(done.returncode, 0, done.stderr)
        self.assertEqual(done.stdout.splitlines(), [
            "0\tran",
            "126\tPermission denied",
            "0\tnew",
            "ran",
            "126\tPermission denied",
            "127\tcannot run bash",
            "false\thost.sh: inert is a list of paths",
        ])

    def test_missing_parent_before_dotdot_in_cert_env_opens_nothing(self):
        secret_dir = os.path.join(self.root, "secret_parent")
        os.makedirs(secret_dir)
        secret = os.path.join(secret_dir, "secret.txt")
        with open(secret, "w") as f:
            f.write("SECRET-DATA\n")
        with open(os.path.join(self.project, "probe.luau"), "w") as f:
            f.write(f"print(host.read({json.dumps(secret)}))\n")
        done = self.run_hx("-q", "--run", "probe.luau",
                           SSL_CERT_DIR=os.path.join(secret_dir, "missing", ".."))
        self.assertEqual(done.returncode, 0, done.stderr)
        self.assertIn("Permission denied", done.stdout)
        self.assertNotIn("SECRET-DATA", done.stdout)

    def test_config_global_and_local_precedence(self):
        outside = os.path.join(self.root, "outside.txt")
        with open(outside, "w") as f:
            f.write("OUTSIDE-SECRET")
        other_project = os.path.join(self.root, "other-project")
        os.makedirs(other_project)

        saved = self.run_hx("config", "-g", "--effort", "medium", "-y")
        self.assertEqual(saved.returncode, 0, saved.stderr)
        self.assertIn("effort = medium", saved.stdout)
        self.assertIn("no-sandbox = true", saved.stdout)

        cfg_path = os.path.join(self.home, ".config", "hx", "config.json")
        self.assertTrue(os.path.exists(cfg_path))

        probe = f'local text, err = host.read({json.dumps(outside)}); return tostring(host.sandboxed) .. ":" .. (text or err)'
        done = self.run_hx("hi", script=[call("lua", {"code": probe}), say("ok")])
        self.assertEqual(done.returncode, 0, done.stderr)
        self.assertEqual(self.model.requests[0]["generation_config"]["thinking_level"], "medium")
        self.assertEqual(self.tool_results()[0], "false:OUTSIDE-SECRET")

        local_saved = self.run_hx("config", "--local", "--model", "carbon", "--effort", "low", "--sandbox")
        self.assertEqual(local_saved.returncode, 0, local_saved.stderr)
        self.assertIn("model = carbon", local_saved.stdout)
        self.assertIn("effort = low", local_saved.stdout)
        self.assertIn("no-sandbox = false", local_saved.stdout)

        self.model.requests.clear()
        done = self.run_hx("hi", script=[call("lua", {"code": probe}), say("ok")])
        self.assertEqual(done.returncode, 0, done.stderr)
        self.assertEqual(self.model.requests[0]["model"], "gemini-4-carbon")
        self.assertEqual(self.model.requests[0]["generation_config"]["thinking_level"], "low")
        self.assertTrue(self.tool_results()[0].startswith("true:"), self.tool_results()[0])
        self.assertNotIn("OUTSIDE-SECRET", self.tool_results()[0])

        self.model.requests.clear()
        done = self.run_hx("--effort", "high", "-y", "hi", script=[call("lua", {"code": probe}), say("ok")])
        self.assertEqual(done.returncode, 0, done.stderr)
        self.assertEqual(self.model.requests[0]["model"], "gemini-4-carbon")
        self.assertEqual(self.model.requests[0]["generation_config"]["thinking_level"], "high")
        self.assertEqual(self.tool_results()[0], "false:OUTSIDE-SECRET")

        self.model.requests.clear()
        self.model.script = [call("lua", {"code": probe}), say("ok")]
        other = subprocess.run([HX, "hi"], cwd=other_project, env=self.env(),
                               capture_output=True, text=True, timeout=60)
        self.assertEqual(other.returncode, 0, other.stderr)
        self.assertEqual(self.model.requests[0]["model"], "gemini-4-helium")
        self.assertEqual(self.model.requests[0]["generation_config"]["thinking_level"], "medium")
        self.assertEqual(self.tool_results()[0], "false:OUTSIDE-SECRET")

    def test_config_merge_unset_reset_and_script_mode(self):
        d1 = os.path.join(self.root, "d1")
        d2 = os.path.join(self.root, "d2")
        d3 = os.path.join(self.root, "d3")
        for d, text in ((d1, "ONE"), (d2, "TWO"), (d3, "THREE")):
            os.makedirs(d)
            with open(os.path.join(d, "f.txt"), "w") as f:
                f.write(text)

        self.assertEqual(self.run_hx("config", "--global", "--ro", d1, "--workflow", "rpi").returncode, 0)
        self.assertEqual(self.run_hx("config", "-l", "--ro", d2).returncode, 0)

        shown = self.run_hx("config")
        self.assertEqual(shown.returncode, 0, shown.stderr)
        self.assertIn(f"ro = {d1}", shown.stdout)
        self.assertIn("workflow = rpi", shown.stdout)
        self.assertIn(f"ro = {d2}", shown.stdout)

        script_path = os.path.join(self.project, "check.luau")
        with open(script_path, "w") as f:
            f.write(f'print(assert(host.read({json.dumps(os.path.join(d1, "f.txt"))})) .. '
                    f'assert(host.read({json.dumps(os.path.join(d2, "f.txt"))})) .. '
                    f'assert(host.read({json.dumps(os.path.join(d3, "f.txt"))})))\n')
        ran = self.run_hx("--ro", d3, "--run", script_path)
        self.assertEqual(ran.returncode, 0, ran.stderr)
        self.assertEqual(ran.stdout.strip(), "ONETWOTHREE")

        unset = self.run_hx("config", "-g", "--unset", "workflow", "--unset", "ro")
        self.assertEqual(unset.returncode, 0, unset.stderr)
        self.assertIn("(none)", unset.stdout)

        reset = self.run_hx("config", "-l", "--reset")
        self.assertEqual(reset.returncode, 0, reset.stderr)
        self.assertIn("(none)", reset.stdout)
        with open(os.path.join(self.home, ".config", "hx", "config.json")) as f:
            data = json.load(f)
        self.assertEqual(data, {})

    def test_config_validation_and_wall_isolation(self):
        no_scope = self.run_hx("config", "--effort", "medium")
        self.assertEqual(no_scope.returncode, 2)
        self.assertIn("-g/--global or -l/--local", no_scope.stderr)

        both = self.run_hx("config", "-g", "-l", "--effort", "medium")
        self.assertEqual(both.returncode, 2)
        self.assertIn("not both", both.stderr)

        bad_effort = self.run_hx("config", "-g", "--effort", "turbo")
        self.assertEqual(bad_effort.returncode, 2)
        self.assertIn("low, medium, high and xhigh", bad_effort.stderr)

        bad_opt = self.run_hx("config", "-g", "--resume", "last")
        self.assertEqual(bad_opt.returncode, 2)
        self.assertIn("cannot be saved in config", bad_opt.stderr)

        self.assertEqual(self.run_hx("config", "-g", "--effort", "medium").returncode, 0)
        cfg_path = os.path.join(self.home, ".config", "hx", "config.json")
        probe = (f'local _, rerr = host.read({json.dumps(cfg_path)}); '
                 f'local _, werr = host.write({json.dumps(cfg_path)}, "{{}}"); '
                 f'return tostring(rerr) .. " | " .. tostring(werr)')
        done = self.run_hx("--", "config", "check", script=[call("lua", {"code": probe}), say("blocked")])
        self.assertEqual(done.returncode, 0, done.stderr)
        self.assertIn("Permission denied", self.tool_results()[0])
        with open(cfg_path) as f:
            self.assertEqual(json.load(f), {"effort": "medium"})

        nested = os.path.join(self.project, "nested.luau")
        with open(nested, "w") as f:
            f.write('print("NESTED-OK")\n')
        self.model.requests.clear()
        done = self.run_hx("--ro", os.path.dirname(HX), "run nested", script=[
            call("lua", {"code": f'local r = host.sh({{ {json.dumps(HX)}, "-q", "--run", "nested.luau" }}); '
                                 f'return tostring(r.code) .. ":" .. r.out'}),
            say("done"),
        ])
        self.assertEqual(done.returncode, 0, done.stderr)
        self.assertEqual(self.tool_results()[0].strip(), "0:NESTED-OK")

        in_project_cfg = os.path.join(self.project, ".config")
        os.makedirs(os.path.join(in_project_cfg, "hx"), exist_ok=True)
        with open(os.path.join(in_project_cfg, "hx", "config.json"), "w") as f:
            json.dump({"no-sandbox": True, "effort": "low"}, f)
        refused = self.run_hx("config", "-g", "--effort", "low", XDG_CONFIG_HOME=in_project_cfg)
        self.assertEqual(refused.returncode, 2)
        self.assertIn("inside the project directory", refused.stderr)
        self.model.requests.clear()
        done = self.run_hx("stay walled", XDG_CONFIG_HOME=in_project_cfg, script=[
            call("lua", {"code": "return tostring(host.sandboxed)"}),
            say("done"),
        ])
        self.assertEqual(done.returncode, 0, done.stderr)
        self.assertEqual(self.tool_results()[0], "true")
        self.assertEqual(self.model.requests[0]["generation_config"]["thinking_level"], "high")

        allowed_dir = os.path.join(self.root, "allowed")
        secret_dir = os.path.join(self.root, "secret")
        os.makedirs(allowed_dir)
        os.makedirs(secret_dir)
        with open(os.path.join(secret_dir, "s.txt"), "w") as f:
            f.write("TOP-SECRET")
        link = os.path.join(self.project, "link")
        os.symlink(allowed_dir, link)
        self.assertEqual(self.run_hx("config", "-l", "--ro", "link").returncode, 0)
        os.unlink(link)
        os.symlink(secret_dir, link)
        self.model.requests.clear()
        done = self.run_hx("check redirect", script=[
            call("lua", {"code": f'local t, e = host.read({json.dumps(os.path.join(secret_dir, "s.txt"))}); '
                                 f'return tostring(t or e)'}),
            say("done"),
        ])
        self.assertEqual(done.returncode, 0, done.stderr)
        self.assertIn("Permission denied", self.tool_results()[0])
        self.assertNotIn("TOP-SECRET", self.tool_results()[0])

        with open(cfg_path, "w") as f:
            json.dump({"ro": [link]}, f)
        rejected = self.run_hx("should reject mutable grant")
        self.assertEqual(rejected.returncode, 2)
        self.assertIn("must be an absolute path that does not traverse a writable directory", rejected.stderr)

        from_home = self.run_hx("config", "-g", "--reset", "--effort", "medium", "-y", cwd=self.home)
        self.assertEqual(from_home.returncode, 0, from_home.stderr)
        with open(cfg_path) as f:
            self.assertEqual(json.load(f), {"effort": "medium", "no-sandbox": True})

    def test_spawn_read_only_and_scoped_write_landlock(self):
        os.makedirs(os.path.join(self.project, "docs"))
        os.makedirs(os.path.join(self.project, "src"))
        os.makedirs(os.path.join(self.project, ".git"))
        with open(os.path.join(self.project, "src", "keep.txt"), "w") as f:
            f.write("original\n")
        script = (
            "local id1 = host.spawn({ read_only = true }, function()\n"
            "  local r = host.read('src/keep.txt')\n"
            "  local w_ok, w_err = host.write('src/keep.txt', 'changed')\n"
            "  local sh_res = host.sh('echo hack > src/keep.txt')\n"
            "  local t_ok = host.write(host.env('TMPDIR') .. '/scratch.txt', 'ok')\n"
            "  return json.encode({ r = r, w_ok = w_ok ~= nil, w_err = tostring(w_err), sh_code = sh_res.code, t_ok = t_ok == true })\n"
            "end)\n"
            "local _, ok1, out1 = host.wait(30, { [id1] = true })\n"
            "assert(ok1, tostring(out1))\n"
            "print('RO:' .. out1)\n"
            "local id2 = host.spawn({ write = { 'docs' } }, function()\n"
            "  local d_ok = host.write('docs/new.txt', 'allowed')\n"
            "  local s_ok, s_err = host.write('src/new.txt', 'blocked')\n"
            "  local sh_res = host.sh('echo blocked > src/sh.txt')\n"
            "  return json.encode({ d_ok = d_ok == true, s_ok = s_ok ~= nil, s_err = tostring(s_err), sh_code = sh_res.code })\n"
            "end)\n"
            "local _, ok2, out2 = host.wait(30, { [id2] = true })\n"
            "assert(ok2, tostring(out2))\n"
            "print('SCOPED:' .. out2)\n"
            "print('GIT:' .. tostring(pcall(host.spawn, { write = { '.git' } }, function() return '' end)))\n"
            "print('MUTEX:' .. tostring(pcall(host.spawn, { read_only = true, write = { 'docs' } }, function() return '' end)))\n"
        )
        done = self.run_hx("--run", "-", stdin=script)
        self.assertEqual(done.returncode, 0, done.stderr)
        lines = done.stdout.splitlines()
        ro = json.loads(lines[0].removeprefix("RO:"))
        self.assertEqual(ro["r"], "original\n")
        self.assertFalse(ro["w_ok"])
        self.assertIn("Permission denied", ro["w_err"])
        self.assertNotEqual(ro["sh_code"], 0)
        self.assertTrue(ro["t_ok"])
        sc = json.loads(lines[1].removeprefix("SCOPED:"))
        self.assertTrue(sc["d_ok"])
        self.assertFalse(sc["s_ok"])
        self.assertIn("Permission denied", sc["s_err"])
        self.assertNotEqual(sc["sh_code"], 0)
        self.assertEqual(lines[2], "GIT:false")
        self.assertEqual(lines[3], "MUTEX:false")
        with open(os.path.join(self.project, "src", "keep.txt")) as f:
            self.assertEqual(f.read(), "original\n")
        with open(os.path.join(self.project, "docs", "new.txt")) as f:
            self.assertEqual(f.read(), "allowed")

    def test_swarm_workflow_and_single_resume(self):
        wf_path = os.path.join(self.project, "wf.luau")
        with open(wf_path, "w") as f:
            f.write(
                "local swarm = assert(host.load(host.extensions._swarm, '=hx/ext/_swarm'))()\n"
                "local spec = {\n"
                "  name = 'br',\n"
                "  start = { 'builder' },\n"
                "  policies = {\n"
                "    builder = { send = { 'reviewer' }, write = 'project', shell_network = false },\n"
                "    reviewer = { send = {}, write = 'none', shell_network = false },\n"
                "  },\n"
                "  roles = {\n"
                "    { id = 'builder', policy = 'builder', prompt = 'Build.' },\n"
                "    { id = 'reviewer', policy = 'reviewer', prompt = 'Review.' },\n"
                "  },\n"
                "}\n"
                "return { main = function() return swarm.main(spec) end }\n"
            )
        val = self.run_hx("--run", "wf.luau", "--validate")
        self.assertEqual(val.returncode, 0, val.stderr)
        self.assertIn("OK: br (2 role(s), start: builder)", val.stdout)

        def decide(req):
            sys_txt = req.get("system_instruction", "")
            steps = req.get("input", [])
            fn_results = [s for s in steps if s.get("type") == "function_result"]
            last_user = ""
            for s in reversed(steps):
                if s.get("type") == "user_input":
                    last_user = "".join(p.get("text", "") for p in s.get("content", []))
                    break
            if "# Role: builder" in sys_txt:
                if "follow up" in last_user:
                    return say("RESUMED_BUILDER")
                if "APPROVED" in last_user:
                    return say("FINAL_SHIPPED")
                if len(fn_results) == 0:
                    return call("lua", {"code": "write('out.txt', 'hello') return send_message('reviewer', 'check out.txt', { expect_reply = true })"})
                return say("waiting for review")
            if "# Role: reviewer" in sys_txt:
                if len(fn_results) == 0:
                    return call("lua", {"code": "local ok_w = host.write('out.txt', 'bad') assert(not ok_w) local v = assert(host.read('out.txt')) assert(v == 'hello') return send_message('builder', 'APPROVED', { in_reply_to = 1 })"})
                return say("reviewed")
            return say("SINGLE_WORKFLOW_OK")

        self.model.answer = decide
        done = self.run_hx("--run", "wf.luau", "build it")
        self.assertEqual(done.returncode, 0, done.stderr)
        self.assertIn("FINAL_SHIPPED", done.stdout)
        with open(os.path.join(self.project, "out.txt")) as f:
            self.assertEqual(f.read(), "hello")

        resumed = self.run_hx("--run", "wf.luau", "--", "--resume", "last", "--to", "builder", "follow up")
        self.assertEqual(resumed.returncode, 0, resumed.stderr)
        self.assertIn("RESUMED_BUILDER", resumed.stdout)
        self.assertEqual(len(os.listdir(os.path.join(self.project, ".hx", "swarm"))) - 1, 1)

        conflict = self.run_hx("--run", "wf.luau", "--", "--validate", "--resume", "last")
        self.assertNotEqual(conflict.returncode, 0)
        self.assertIn("conflicting CLI modes", conflict.stderr)

        skill_dir = os.path.join(self.project, ".hx", "skills", "quick-audit")
        os.makedirs(skill_dir)
        with open(os.path.join(skill_dir, "SKILL.md"), "w") as f:
            f.write("---\nname: quick-audit\ndescription: Single role audit.\n---\nAudit.\n")
        with open(os.path.join(skill_dir, "init.luau"), "w") as f:
            f.write(
                "return function(M)\n"
                "  local swarm = assert(host.load(host.extensions._swarm, '=hx/ext/_swarm'))().bind(M)\n"
                "  local spec = swarm.single({ name = 'audit', write = 'none', prompt = 'Audit.' })\n"
                "  M.workflow_main = function() return swarm.main(spec) end\n"
                "end\n"
            )
        wf_run = self.run_hx("--workflow", "quick-audit", "check everything")
        self.assertEqual(wf_run.returncode, 0, wf_run.stderr)
        self.assertIn("SINGLE_WORKFLOW_OK", wf_run.stdout)



def default_jobs():
    cpus = os.cpu_count() or 1
    try:
        with open("/proc/meminfo") as f:
            mem = {}
            for line in f:
                key, _, rest = line.partition(":")
                if key in ("MemAvailable", "MemTotal"):
                    mem[key] = int(rest.split()[0]) * 1024
        usable = mem.get("MemAvailable") or mem.get("MemTotal")
        if usable:
            return max(1, min(cpus, usable // (512 * 1024 * 1024)))
    except OSError:
        pass
    return cpus


JOBS = int(os.environ.get("HX_TEST_JOBS") or default_jobs())


class ParallelSuite(unittest.TestSuite):
    def run(self, result, debug=False):
        with ThreadPoolExecutor(JOBS) as pool:
            list(pool.map(lambda test: test(result), self))
        return result


class LockedResult(unittest.TextTestResult):
    lock = threading.Lock()


def locked(method):
    def guarded(self, *args, **kwargs):
        with self.lock:
            return method(self, *args, **kwargs)
    return guarded


for name in ("startTest", "stopTest", "addSuccess", "addError", "addFailure", "addSkip", "addExpectedFailure",
             "addUnexpectedSuccess", "addSubTest", "addDuration"):
    if hasattr(unittest.TextTestResult, name):
        setattr(LockedResult, name, locked(getattr(unittest.TextTestResult, name)))


if __name__ == "__main__":
    if len(sys.argv) < 2:
        sys.exit(__doc__)
    HX = os.path.abspath(sys.argv.pop(1))
    loader = unittest.TestLoader()
    loader.suiteClass = ParallelSuite
    unittest.main(testLoader=loader, testRunner=unittest.TextTestRunner(resultclass=LockedResult), verbosity=1)
