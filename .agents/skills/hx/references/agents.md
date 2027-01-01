# Agents and workflows

Only the lead has `agents`, `agent`, and `wait`. Workers run in forked child processes, write progress to stderr (`[name] ...`), and keep intermediate steps out of the lead's context. Shared workers inherit the lead's wall; `copy` and `workspace` workers run behind a narrower wall that hides the project.

## Choosing a coordination mode

| Goal | Mode | Notes |
|---|---|---|
| Parallel edits to disjoint files | `agents(tasks)` or `agent(name):send(task)` | Shared working tree |
| Competing ideas or overlapping files | `copy = true` | Reflinked copy in `host.copies` returning a `.patch` |
| Worker inherits lead's completed turns | `fork = true` | Snapshot of lead history; incompatible with `fresh` and `workspace` |
| Strict input subset, required outputs, and caps | `workspace = { files = {...} }`, `artifacts = {...}`, `allowance = {...}` | Staged sandbox; requires Landlock |
| Research, plan, parallel implement, verify | `--workflow rpi` | On Gemini/Vertex defaults to Carbon lead + Helium workers (unless CLI/config `--model` overrides). `skill("rpi")` loads text only |
| Live peer messages, atomic claims, pins, tasks | `--workflow board` | Lock-free reads, `flock` CAS claims/tasks, host `pin_host`/`usage`, auto-injected `[board: ...]` digests (`docs/board.md`) |
| Numeric optimization with clean resets | `--workflow climb` | Host-isolated eval, `on_overlay` & prompt suffixes, Two-Gate plateau referee (`docs/climb.md`) |
| Host-routed multi-role pipeline (zero lead tokens) | `_swarm` (`hx --run` or `M.workflow_main`) | Deterministic `PostOffice`, Landlock write narrowing, per-policy `functions`, role `before_finish`, `board_options`, resumable `.hx/swarm/` (`docs/swarm.md`) |

## Fire-and-wait: `agents(tasks)`

```lua
return agents({
	{ name = "parser", task = [==[In src/parse.c, make parse_line accept CRLF line ends. Leave callers untouched. Check with make test-parse.]==] },
	{ name = "docs", task = [==[In README.md, document the --strict flag. Verify headings and examples.]==] },
})
```

- **Naming & context**: worker names match `[A-Za-z0-9_-]` (1–40 chars) and hold one outstanding request at a time. A new ordinary worker gets the session system prompt, `M.agent_prompt`, and its task text (only `fork = true` inherits lead turns), so name exact files, seams, boundaries, and the narrow check to run.
- **File ownership**: assign disjoint files to concurrent shared workers. `write` refuses to overwrite a file changed since the worker last read or wrote it; shell commands and `host.write` are unchecked.
- **Follow-ups & stopping**: reusing a `name` continues that worker's conversation for targeted fixes. `agents({ { name = "parser", stop = true } })` cancels a queued or running worker.
- **Reports & waiting**: reports list up to 20 `write`/`edit` paths and the worker's `.hx/log/` path (when `.hx/` exists and the worker is non-staged). `agents()` returns after `M.agent_wait` seconds (270) with completed reports and active status lines (copy/patch work can exceed that timeout); call `agents()` with no arguments to continue waiting. Each report is delivered once.
- **Isolated copies (`copy = true`)**: each send gets a fresh copy of the project with the real project unreachable. The report includes a patch path for `git apply` and names changed files left out of the patch. Apply the patch before sending follow-up work; a worker's copy vs shared mode locks on first use.

## Request handles: `agent()` and `wait`

Use handles for staggered sends, early completions, or explicit cancellations. Store handles in globals across `lua` calls. In `.hx/loop.luau`, use `M.agent` and `M.wait`.

```lua
parser = agent("parser", { copy = true })
a = parser:send("Make parse_line accept CRLF in src/parse.c; check with make test-parse.")
b = agent("docs"):send("Document --strict in README.md.")
return wait.any({ a, b }, 120)
```

Then collect remaining work in a later call with `return wait.all({ a, b })`.

- Set options (`copy`, `fork`, `fresh`, `workspace`, `artifacts`, `allowance`, `model` as a full model ID, `effort`) on first use; conflicting options on reuse fail.
- `r:wait(seconds?)`, `wait.any(list, seconds?, settle_secs?)` (`M.agent_settle_secs` defaults nil/0; `board` uses `1.5`), and `wait.all(list, seconds?)` return `nil` on timeout while leaving work running. Waits are repeatable; `0` polls only the requested handles without starting queued work.
- Results have `id`, `name`, `kind` (`"completed"`, `"failed"`, or `"cancelled"`), `report`, and optional `text`, `error`, `patch`, `artifacts`, `reason`, and `usage`. Always verify diffs and tests even when `kind == "completed"`.
- `r:cancel()` cancels queued or running work; wait for the result before reusing that worker.
- `r:status()` returns a frozen snapshot (`state` in `"queued"|"running"|"stopping"|"completed"|"failed"|"cancelled"`, `id`, `name`, `result` when finished, and liveness fields `elapsed_secs`, `idle_secs`, `phase`, `tool`, `detail`, `replies`, `tools` once the worker writes its heartbeat).
- When mixing raw `host.spawn` children with agents, pass a keyed ID set—never a list—to `host.wait`: `host.wait(5, { [child_id] = true })`.

## Fresh workers, staged workspaces, and allowances

```lua
local worker = agent("check", {
	workspace = { files = { "src", "fixtures/small.csv" } },
	artifacts = { "out/report.json" },
	allowance = { requests = 8, output_tokens = 4000, seconds = 120 },
})
local req = worker:send("Verify fixtures/small.csv against src and write out/report.json.")
local res = assert(req:wait(150), "still running")
assert(res.kind == "completed", res.report)
return res.artifacts["out/report.json"], res.usage
```

- `fresh = true` resets conversation and tool globals on every send.
- `workspace = { files = {...} }` implies `fresh`, requires Landlock, drops extra `--ro`/`--rw` grants, and excludes `copy`. List project-relative paths without trailing slashes, `.`/`..`, or symlinks; directories include hidden and ignored files; inputs cap at 64 MiB total.
- `artifacts` is optional and requires `workspace`. It lists required UTF-8 output files (8 MiB combined); missing or non-regular files fail the request. Staged workers write no project log and return no patch; use request handles to read `res.artifacts[path]` (`agents()` returns text only).
- `allowance` works with or without `workspace`, capping `requests` (including retries, continuations, and compaction), `output_tokens` (including reasoning; on `chatsub`, `max_output_tokens` is omitted from requests so output usage is enforced after generation), and `seconds` (capped by `M.agent_seconds`) per send. Check `res.kind` before accepting output, and reclaim unused token reservations only when `res.usage.complete` is `true`. Inside worker tools, `M.agent_budget()` returns remaining allowance.
- Setting `finish_worker = true` on a custom tool in `M.tools` finishes a worker send immediately on a single successful tool call, returning its text as `res.text`.

For agent loop settings (`M.agent_*`) and workflow initializers (`init.luau`, `M.workflow`, `M.workflow_main`), see [loop.md](loop.md) and [extending.md](extending.md).
