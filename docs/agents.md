# Agents

One model working down a list is slow where the list could be split. `agents` splits it: the session's model, the
**lead**, gives each task to an agent, the agents work at the same time, and the lead gets their reports.

```lua
return agents({
	{ name = "parser", task = "In src/parse.c, make parse_line accept CRLF line ends. ... Check with make test-parse." },
	{ name = "docs", task = "In README.md, document the --strict flag. ..." },
})
```

```
[agent parser: done in 142 s]
Changed src/parse.c: parse_line strips a trailing \r. make test-parse: 14 passed.

[agent docs: done in 38 s]
README.md has a "Strict mode" section.
```

An agent is a model with a conversation of its own. Each run of one is a child process: a fork of hx as it is when
the task is sent (`host.spawn`), so it stands behind the same wall, in the same directory, with the same
functions, extensions and skills, and needs no key passed to it. It runs one turn and sends back its
conversation, which the lead's process keeps. The lead's own conversation holds tasks and reports and none of
the agents' steps, which is what keeps a long job inside its context.

- **The model.** Agents run on `M.agent_model`, which is the lead's own model unless a project names another, or
  a workflow does: under `--workflow rpi` on Gemini and Vertex they default to `gemini-4-helium`. Every model is asked through the session's
  endpoint with its key. Their tokens are counted with the session's, on the line of their model.
- **The prompt.** An agent gets the session's system prompt and `M.agent_prompt` after it: that it is one of
  several, to change only what its task gives it, to leave git's index and branches alone, to check its own work
  narrowly, and to end with a report. It knows nothing of the lead's conversation, so the task has to carry what
  it needs; the `agents` line in the tool's description tells the lead so.
- **Sending work back.** A task for a name that already has an agent is the lead's next message in that agent's
  conversation, with everything the agent did still there. A new name is a new agent.
- **Waiting.** The call returns when every agent has reported, or after `M.agent_wait` (270) seconds with the
  reports so far and a line for each agent still at work; `agents()` with no tasks waits again. The wait is short
  on purpose: the lead's next request then falls inside the time the prompt cache is kept, and well
  inside `M.call_seconds`. A report is given once. An agent at work takes no second task until it has reported.
- **How many.** `M.agent_limit` (8) agents work at once; more wait their turn. One run of an agent may take
  `M.agent_seconds` (1800), and is then stopped and reported as stopped, with its conversation intact.
- **What is shared.** Files, and nothing else. What an agent sets in the VM, globals and loaded extensions, is its
  own and gone with its run; what its commands left running is killed when the run ends. Agents write the one
  project directory, and the lead is told to give each task its own files. `write` holds the line where it can:
  it refuses to overwrite a file that changed since the conversation last read or wrote it, and, once agents
  share the directory, a file it never read that was written after its task began. The refusal says to read the
  file first, so it costs a step and loses nothing. `edit` reads the file as it is and replaces one text in it,
  so it carries another's change along rather than undoing it. Commands and `host.write` are not checked: two
  agents that run a formatter over the same file still overwrite each other. For live peer coordination
  across shared workers (findings, claims and pinned values), use `--workflow board` ([Board](board.md)).
- **Working apart.** `{ name = "x", task = "...", copy = true }` gives the task a fresh copy of the project,
  `NAME-N` in the session's `host.copies` (`~/.cache/hx/copies/PROJECT-XXXXXX`, or `$TMPDIR/hx-copies-XXXXXX`
  when there is no cache directory to write), made as it starts: the files as they stand, build outputs and all,
  without the project's `.git`, any nested one, or `.hx/log`. In their place the copy holds an empty git
  repository, so that tools that read `.gitignore`, `rg` and `git ls-files` among them, see the project's rules;
  the patch is made apart from it. The copy is on disk, not in `/tmp`, and made with `cp --reflink=auto`, so on
  btrfs or XFS it takes no time and no space until a file changes. The agent runs there behind a narrower wall,
  `host.spawn` with a `cwd`, with a `$TMPDIR` of its own: the project is out of its reach, to read or write, so a
  tool set up before the copy that still points at the project, a build directory, a virtualenv's scripts or an
  editable install, fails with Permission denied rather than quietly running the lead's code;
  `M.agent_copy_prompt` tells it so. Its report ends with its change as a patch, `NAME-N.patch` beside the copy,
  against the copy as it was made; the lead takes it with `git apply` or leaves it, so agents can try ideas that
  compete or write the same files. What git ignores and `.hx` stay out of the patch, unless git tracks the file
  anyway, and the report names each file the agent changed that the patch leaves out. The copy is then removed,
  and each task starts from a fresh copy of the project as it then stands, so work sent back finds the agent's last
  change only if the lead applied it, and `write` refuses to overwrite a file the new copy holds changed until the
  agent reads it again. An agent works in a copy, or in
  the project, as its first task set, for good: a task that asks for the other way is refused, since its
  conversation is about the place it worked. The first copy of a session hashes the project; later ones reuse
  what it learned and hash only what changed. The copies go when `hx` ends, killed or not, and a later session
  clears any that a machine that went down left.
- **The report.** Under its `[agent NAME: done in N s]` line a report names the files the agent wrote with
  `write` and `edit`, up to `M.agent_wrote_listed` (20), and, when the project has `.hx/` and the agent is
  not staged, the file its whole conversation is saved in. The lead reads that file when a report leaves
  out what it needs, rather than sending the agent back to say it again.
- **Delegation and output.** Only the lead has `agent`, `wait` and `agents`. Each worker writes progress
  to stderr with its name, as in `[parser] bash make test-parse`. The lead writes the answer to stdout.
- **Stopping.** `agents({ { name = "parser", stop = true } })` stops one agent's run (`host.stop`): what it
  started is killed, its report says it was stopped, and it has the conversation it had before that task. One
  that was still waiting for a place is taken off the list. Ctrl-C reaches the agents as it reaches hx, and each ends its run; an agent stopped that way keeps
  the conversation it had before the task. When hx exits, every agent still at work is killed with what it
  started. A lead that answers while agents are at work would end them that way, so that reply is withheld and it is
  told once; its next answer stands.

## Request handles

For independent follow-ups, send work and choose what to wait for. In a project loop the same
functions are `M.agent` and `M.wait`. Keep handles in globals to use them in a later tool call.

```lua
parser = agent("parser")
a = parser:send("Update parse_line in src/parse.c and check it with make test-parse.")
b = agent("notes"):send("Document the new line endings in README.md.")
return wait.any({ a, b })
```

```lua
return wait.all({ a, b })
```

- `agent(name, options?)` names a conversation. Set `copy`, `fork`, `fresh`, `workspace`, `artifacts`,
  `allowance`, `model` (a full model ID) or `effort` on first use. `fork = true` seeds a new worker with a
  copy-on-write snapshot of completed turns from the lead's conversation (before the open tool call) plus
  `M.agent_fork_prompt`, and cannot be combined with `fresh` or `workspace`; KV-cache reuse with the lead only
  occurs when model, system prompt prefix and tool schema match. The same options work in a task
  passed to `agents`. Reusing a name with conflicting or changed options fails. A worker takes one
  request at a time.
- `worker:send(task)` starts work or queues it in order of submission. Its handle has `name` and a
  session-local `id`. Sending fills available slots in FIFO order, up to `M.agent_limit`. Running children
  continue while the lead asks the model. Queued work starts on a send or a positive wait that still
  needs a result. A ready result can return immediately even when a slot is free.
- `r:wait(seconds?)` waits for one result. `wait.any(requests, seconds?, settle_secs?)` returns a ready result,
  preferring input order among results already collected (optional `settle_secs`, defaulting to `M.agent_settle_secs`, coalesces near-simultaneous completions). `wait.all(requests, seconds?)` returns a list
  in input order, including repeated handles. A timeout returns `nil` and leaves work intact.
- Zero polls only the requested children. Polling alone never starts queued work. A positive timeout
  (default `M.agent_wait`) covers the whole wait. The scheduler checks the deadline between operations.
  Preparing a copy or finishing a report, including collecting a patch during a poll, can take longer.
- A result has `id`, `name`, `kind` (`completed`, `failed` or `cancelled`) and a printable `report`.
  `text` holds the worker's answer, `error` a failure reason, `patch` a patch path, `artifacts` the
  staged worker's required files, `reason` a limit or timeout cause, and `usage` the immutable
  per-send counts. A completed turn still needs verification by the lead.
- `r:cancel()` returns true if it removed a queued request or signalled a running child. Wait for the
  result before reusing the worker. A child that finished before the signal took effect keeps its result.
- `r:status()` returns a frozen snapshot with `state` (`queued`, `running`, `stopping`, `completed`, `failed`,
  or `cancelled`), `id`, and `name`. Completed handles include `result`. Running or stopping handles include
  `elapsed_secs` and, once the worker writes its heartbeat under `$TMPDIR`, two-clock liveness fields:
  `idle_secs`, `phase`, `tool`, `detail`, `replies`, and `tools`.
- When `elapsed_secs >= M.agent_liveness_after_secs` (`5` by default), `agents()` appends
  `, last activity N s ago (LATEST)` to `[agent NAME: still at work, M s so far]`.
- During waits, `M.agent_heartbeat_secs` (`90` by default; `0` disables) emits backing-off stderr progress
  lines (`90s`, then `+180s`, then `+300s`) for running handles with elapsed and idle times.
- `agents(tasks)` validates the whole list before sending. It reports each submitted request and any
  other outstanding work once, in submission order. After a timeout, `agents()` delivers owed reports
  even if another wait collected them and the worker has since taken a new task.
- Handles keep results available for repeated waits. After delivery, dropping the handle lets the
  result be garbage collected. Named conversations live for the session.
- When using raw `host.spawn` alongside agents, pass a keyed ID map such as `{ [child_id] = true }` (not a list) to `host.wait`. Taking an
  agent's child result there leaves the scheduler unable to read it and the request fails.
- Handles survive conversation compaction in the same process. A new session, including `--resume`,
  starts with no workers. A permission restart names interrupted requests in the conversation.
  Inspect partial writes before resending work.

## The rpi workflow

`hx --workflow rpi TASK` selects research, plan and implementation. With Gemini and Vertex it defaults to Carbon for the lead and Helium for workers. With DeepSeek both use the session model. Custom providers can supply their own [workflow defaults](providers.md#adapter-contract). A project can override the worker model with `M.agent_model`.

1. **Research.** The lead reads the code the task touches, and runs the project's build and tests once to know
   where it starts. It changes nothing.
2. **Plan.** It splits the change into tasks that each own their files, fixes the seams between them itself
   (names, arguments, formats), orders what depends on what, and gives each task a check narrow enough to run
   while the others are half way.
3. **Implement.** It sends a round of tasks with one `agents` call. Each task names the goal, the files, the
   seams, what the lead learned that the agent would otherwise look up again, and the check.
4. **Verify.** It reads the whole diff against the plan and runs the whole build and tests itself. What fails
   goes back to the agent that wrote it, under its name, with the failing output; then it verifies again.

The [skill](../lua/skills/rpi/SKILL.md) gives the lead this procedure. The runtime tracks requests
and results. It has no fixed phases. See [Skills](skills.md) to write another workflow or override one.

## Fresh workers and staged inputs

Set options when naming a worker. Each send gets its own allowance. Reuse the worker for independent
tasks with the same inputs and limits.

```lua
local worker = agent("check", {
    workspace = { files = { "src", "fixtures/small.csv" } },
    artifacts = { "out/report.json" },
    allowance = { requests = 8, output_tokens = 4000, seconds = 120 },
})
local request = worker:send("Check the fixture against src and write out/report.json.")
local result = assert(request:wait(150), "still running")
assert(result.kind == "completed", result.report)
return result.artifacts["out/report.json"], result.usage
```

- `fresh=true` starts a conversation on every send and clears inherited tool globals and extension
  caches. Used alone it shares the project. Combine it with `copy=true` to get a full copy and a patch.
- `workspace={files={...}}` implies fresh execution. It requires the sandbox and excludes `copy`.
  Use paths relative to the project, without trailing slashes, dot components or symlinks. Directories
  include all descendants, including hidden and ignored files. The total input limit is 64 MiB.
  An empty list starts in an empty directory. The worker builds its prompt inside that directory using
  the staged layout, local skills and project notes. Built-ins and the trusted loop still apply.
- The staged child drops extra `--ro` and `--rw` grants. Normal system access, PATH, environment and
  network policies still apply. See [the wall](wall.md). Keep private data out of the task, project
  hooks, environment and readable system locations.
- For staged workers, list required UTF-8 outputs in `artifacts` (8 MiB combined). The child reads them
  before it exits. Missing files, links and nonregular files fail the request. On success the result
  contains the text keyed by relative path. The lead removes the workspace on collection and receives
  no patch. Staged workers do not write a conversation log into the project. Use request handles to
  retrieve files. The `agents` convenience call returns text.

### Finish a worker on a tool submission

When the tool itself validates and records the deliverable, set `finish_worker = true` on that
tool in the project loop. A worker that calls just this tool in a complete reply finishes on
success. The returned text becomes `result.text`. The conversation retains the actual tool
call and result. No extra model request is needed to write a report.

```lua
M.tools = {{
    name = "submit",
    description = "Submit one candidate ID.",
    parameters = { type = "object", properties = { id = { type = "string" } }, required = { "id" } },
    finish_worker = true,
    run = function(args)
        if not candidates[args.id] then
            return "Unknown candidate", true
        end
        return args.id
    end,
}}
```

A rejected or truncated call, or a reply with multiple calls, follows the normal loop and may
need another request. A worker can also answer without calling the tool. Check the receipt or
required artifacts before crediting a submission. Artifact collection and usage limits still
apply. The lead always follows the ordinary turn rules.

### Limits and accounting

`requests` counts attempts by the built-in model loop including retries, continuations and compaction.
Custom tools inside a worker send can inspect remaining budget with `M.agent_budget()`.
`seconds` limits child work from prompt preparation through artifact capture, capped by `M.agent_seconds`.
Queueing, staging in the parent and cleanup are separate. A wait timeout leaves the request running.

`output_tokens` includes reported reasoning tokens. Each provider request asks for at most the remaining
allowance. Providers may count or enforce this differently. A reported overrun fails the request and
retains the actual count. If a call has unknown output usage, a worker with an output limit stops
before retrying. Direct session posts from tool code are disabled under request or output limits.
These limits cover the built-in request path. Custom request functions and external services need
their own accounting.

Every result has immutable `usage` with `requests`, `input`, `cached`, `output` and `complete`.
The counts are per send. Reserve allowances before parallel dispatch. Reclaim unused output only
when `complete` is true, meaning the child returned and every attempted model call reported output.
A lost child result or an unreported attempt leaves consumption uncertain. Cancellation before
dispatch has complete zero usage. A failed result can carry `reason` of `requests`, `output_tokens`,
`unknown usage`, `timeout`, or `repeated_tool_call`. Before hard request, token, time, or reply caps hit,
`M.budget_wrap_up` (`0.85` by default) appends a wrap-up notice so workers can save or post findings,
followed by a final notice with 1 request left. Check `kind` before accepting results, and propagate
required failures from scripts with `assert` or `error`.
