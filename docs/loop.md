# The loop

`lua/loop.luau` runs the conversation and uses `lua/ext/_agents.luau` for scheduling. It keeps the conversation as Gemini Interactions steps.
The [provider adapter](providers.md) translates each request and reply. The default backend sends these steps directly to the Interactions API. For [Vertex AI](usage.md#vertex-ai),
`lua/ext/_provider_vertex.luau` translates the steps to `streamGenerateContent` turns and converts the buffered
response back to steps, keeping thought signatures with their parts.
[DeepSeek](providers.md#deepseek) uses the Responses API and replays reasoning and function calls from the saved steps.
Regular turns use `--effort`
(default `high`). Checkpoints use `M.compact_effort` (default `low`). hx gives the model one tool, `lua`, which
runs the code it is sent in the project directory and returns what the code prints and returns. Globals persist from one
call to the next. The code acts through these functions:

| Function | Does |
|---|---|
| `run(command, opts?)` | returns stdout unchanged. Accepts a shell string or argument list and the options of `host.sh`, always separating stderr. Raises on failure with status and stderr (or stdout if stderr is empty), and on stdout over 16 MiB. |
| `bash(command, timeout?)` | returns combined output and a status line even on failure. Use `host.sh` to inspect the status programmatically. |
| `read(path, offset?, limit?)` | returns a range of lines of a file, numbered, and where to go on; `\r\n` line ends are shown as plain ones |
| `write(path, content)` | creates or overwrites a file. It refuses one that changed since the conversation last read or wrote it, and says to read it again (see [Agents](agents.md)) |
| `edit(path, old, new, all?)` | replaces an exact piece of text that occurs once; in a file with `\r\n` line ends, text written with `\n` ends is found too, and what goes in gets `\r\n` ends. A list `{{old = ..., new = ..., all = true?}, ...}` in place of `old` makes several changes in order and writes the file only when every one applies |
| `see(path)` | puts a file into the call's result, after the text, for the model to look at: a PNG, JPEG or WebP image, at most `M.image_bytes` (5 MiB, as base64), or a PDF, Word, PowerPoint, Excel or OpenDocument file, at most `M.document_bytes` (20 MiB, as base64), which Gemini reads itself, text, tables and pictures. One call shows `M.images_per_call` (8) files and `M.call_image_bytes` (20 MiB, as base64) at most; past `M.session_image_bytes` (60 MiB, as base64) across a conversation, the oldest earlier files are dropped from history so stateless requests stay within the API's size limit. `M.vision = false` turns it away for a model that takes none |
| `skill(name?)` | a skill's instructions, by name; with no name, or a name no skill has, the list of skills to pick from (see [Skills](skills.md)) |
| `ext(name)` | an extension's table of functions |
| `ask_access(path, mode?)` | interactive lead sessions only: asks the user to grant `"ro"` (default) or `"rw"` access to a path outside the wall and restarts hx with it (see [The wall](wall.md)) |
| `ctx` | when `M.context_mode == "edit"` (default), `ctx.list()`, `ctx.read(id)`, `ctx.replace(id, summary)`, `ctx.collapse(from_id, to_id, summary)` and `ctx.stats()` inspect and shrink completed turns and tool results |
| `agent(name, options?)` | returns a named worker. `worker:send(task)` returns a request with repeatable waits |
| `wait.any(requests, seconds?)`, `wait.all(requests, seconds?)` | wait for one result or an ordered list. A timeout returns `nil` |
| `agents(tasks)` | gives each task to an agent, all at work at the same time, and returns their reports (see [Agents](agents.md)) |

`host.*` and `json.*` are there too, for working on raw data. Both the system prompt and the tool's description
steer the model to write logic, parsing and transforms directly in Luau—not inline `python3 -c`, heredocs, `awk`
or `jq` through `bash()`, `run()` or `host.sh()`—running external programs for builds, tests, git and CLI tools,
and reaching for Python or another language only when Luau, its extensions and system tools lack what the task
needs (or to run the project's own scripts and tests). The system prompt asks the model, when the wall denies a
program the task needs, to name the path for `--ro`. It asks it to do the task as its instructions say and, when
the task is unclear or would take a step it did not ask for, to stop and end its reply with a question; never to
sleep or poll for something outside its control, such as a market or a deploy, but to report and ask whether to
wait.

Use `assert(host.read(path))` and `assert(host.write(path, text))` to turn a raw `nil, error` into an
exception. A successful raw write updates the revision remembered by `write`. An exception stops the call
and preserves earlier printed output.

Printed and returned tables share the same display. Custom `__tostring` takes precedence, followed by JSON.
Numeric count and group maps and tables that JSON cannot encode display explicit keys. This fallback shows
up to 2,000 entries and 16 levels, marks omissions with `...` and cycles with `<cycle>`. Only
the result is clipped, once: past `M.output_limit` it keeps the start and the end, and the whole of it goes to a
file in `$TMPDIR` whose path it names. A function returns everything, so code can work on an output of any size.

Code from the model and from extensions sees `host`, `json` and the standard libraries through read-only views:
an assignment such as `host.sh = nil` raises "host is read-only" instead of breaking every later call, and the
text such code passes to `host.log` and `host.input` is made printable, so it cannot send an escape sequence to
the terminal. `_G` there is the code's own globals, and a chunk loaded with `host.load` and no environment gets
globals of its own. `for key, value in view` iterates a view, and so does `pairs` in the model's code; `next` sees nothing in one. Digging does
not get past them: a view is frozen, so `rawset` and `setmetatable` raise on it; the standard libraries, `json`,
the metatable strings share, and `host.extensions`, `host.skills`, `host.initializers`, `host.args` and `host.endpoints` are read-only
tables for everyone; and such code has no `getfenv` or `setfenv`, which would hand it the loop's globals. The
loop, a project's `.hx/loop.luau` and `--run` scripts use the real host, whose own fields they can replace.

`hx --init` writes `.hx/loop.luau` from `lua/overlay.luau` (`local M = host.load(host.default_loop, "=loop")()` and
`return M`). A project then edits fields on `M`, for example:

```lua
local M = host.load(host.default_loop, "=loop")()
M.max_replies = 100
table.insert(M.functions, { name = "check", usage = "check() -> text: runs the tests", run = function() ... end })
return M
```

Every setting at the top of the loop is a field of `M`, and so are the parts a project may want to replace:
`M.functions`, `M.tools` (the tools the model is offered: `lua` alone, unless a project adds one the model should
call directly rather than from code), `M.skill_dirs`, `M.system_prompt`, `M.layout`, `M.request` (one request to
the model, segments and all), `M.turn` (replies and tool calls until the model is done), `M.compact`,
`M.compact_prompt`, `M.resume_prompt` and `M.resume_kept_prompt`.
The loop always calls them through `M`, so a replacement takes effect everywhere. `M.model`
starts as `host.model`, the model `--model` chose with its alias resolved. A conversation made with
`M.Conversation.new(model)` is asked on that model instead, through the same endpoint.
`M.request(system, steps, model, effort, cache_key)` accepts an optional effort override and
a conversation key for ChatGPT prompt caching. A replacement should forward all five arguments.

The built-in loop offers optional hooks for the lead and for subagent workers:

- `M.before_turn(task)` runs once per accepted task or interactive message, before the first model request. A
  returned string is appended to that message as context; `nil` or an empty string adds nothing, and any other
  value fails the turn.
- `M.before_finish(reply, text)` runs for the lead when a complete reply without tool calls would end the turn,
  before it is printed, a reply that asks the user a question included; `text` is what would be printed. Return
  `nil` to accept it, or a non-empty string to send back; any other value fails the turn. The string goes to the
  model inside `M.finish_feedback`, a format string with one `%s`, which says the reply was not shown and must be
  written again in full. The rejected reply stays in the conversation but is not printed.
- `M.agent_before_finish(reply, text)` runs for a subagent worker when a complete reply without tool calls would
  end its send. It follows the same return rules; feedback goes through `M.agent_finish_feedback`. A project can
  use it to require a `finish_worker` submission before the send ends.
- `M.shell_network` (`true` by default) controls whether the `run` and `bash` functions allow network sockets in child commands. Setting it to `false` passes `network = false` to `host.sh` without affecting `hx`'s own `host.post` requests.
- `M.repeat_call_limit` (`3` by default) stops stuck consecutive identical tool calls that fail repeatedly or return unchanged output. The breaching call is skipped with a warning; repeating it once more aborts the turn (`reason = "repeated_tool_call"` for workers). Stateful calls whose output changes and lead waits while workers are active do not trip it. Set to `0` to disable.
- `M.budget_wrap_up` (`0.85` by default) appends a one-shot wrap-up notice once replies, requests, output tokens, or worker elapsed time reach that fraction of the limit, and a final notice when 1 request or reply remains. Set to `0` or `1` to disable.
- `M.agent_budget()` returns the running worker send's live allowance snapshot (`requests_used`, `requests_limit`, `requests_left`, `output_used`, `output_limit`, `output_left`, `seconds_used`, `seconds_limit`, `seconds_left`), or `nil` outside a worker send.
- `M.set_hooks(name, hooks?)` registers, replaces, or clears (`nil`) a named hook bundle on `M` with optional `before_request(request)`, `after_request(reply, request)`, `check_tool(name, args) -> string?`, `before_tool(name, args) -> state`, and `after_tool(name, args, text, failed, images, state) -> string?`. Hooks run in registration order around `M.request` and `M.run_tool` without wrapping `M.request` or `tool.run`. When `check_tool` returns a nonempty string, `M.run_tool` blocks the call before `before_tool` and `tool.run`, returning `error: <reason>` with `is_error = true` and skipping later hooks (any non-nil non-string or empty string fails the turn).
- `M.child({ on_output?, identity? })` loads a fresh child loop inheriting `M`'s configuration fields and custom `M.functions`, with isolated scratch globals, optional output sink (`M.on_output`), and optional worker identity (`M.identity`, read by `M.agent_identity()`).
- `M.finish_retries` (2 by default) limits how many such retries a turn gets, within `M.max_replies`. A rejection
  with no retries left fails the turn and reports the last feedback instead of printing the draft. Neither hook
  runs on interruption, errors, the reply-limit fallback, or end of input.

Use `M.checks(M.before_finish, check_a, check_b)` to compose checks in order (the same helper works for `M.agent_before_finish`). It skips absent
checks and returns the first non-nil response. All checks share the turn's retry limit.
A [workflow](skills.md) can install hooks in its initializer.

For example, a project can require its checks to pass before accepting the model's final answer:

```lua
function M.before_finish(reply, text)
    local check = host.sh("make check", { timeout = 60 })
    if check.code ~= 0 then
        return "make check fails. Fix the failures, and then report."
    end
    return nil
end
```

Hook errors fail the turn. Commands in hooks run through `host.sh` under the same wall as other commands;
their output is not sent to the model unless the hook returns it.

The system prompt shows the project's layout, so the model's first call need not be a listing: the files git
lists, tracked or new and not ignored, as a tree of at most `M.layout_lines` (60) lines, directories first. With
`M.layout_lines = 20`, this repository is:

```
.agents/
  skills/
    hx/ (7 files)
.hx/
  skills/
    duckdb/ (13 files)
docs/ (12 files)
lua/ (40 files)
src/ (22 files)
tests/ (14 files)
.clang-format
.clang-tidy
.gitignore
.luaurc
AGENTS.md
CMakeLists.txt
CMakePresets.json
LICENSE
README.md
```

Directories are opened level by level, each one whose entries still fit, and one that stays closed is a line
with the number of files below it. When the top level alone does not fit, the tree is its first entries and how
many more there are. Where git lists no files (no repository, or one whose `.git` is above the project directory
and so outside the wall), the tree is the project directory's own entries, one level. It is made once per run,
like the list of skills, so it does not upset the prompt cache, and it says that it shows the start of the
session. It needs nothing but git: no tree command has to be installed. `M.layout_lines = 0` leaves it out,
`M.tree(paths, limit)` draws any list of paths the same way, and a project that wants another picture replaces
`M.layout`.

A project function may run a `lua` call inside the running one (`M.tools[1].run`), or a whole `M.turn` on another
`Conversation`, as a sub-agent. The nested call keeps the outer call's printed lines, and the model's globals are
shared by both. Such a sub-agent runs inside the session's process, while the session waits for it; the `agents`
function runs several at once, each in a process of its own (see [Agents](agents.md)).

`hx` brings the built-in `search` extension (`ext("search").grep` and `ext("search").files`, see
[Extensions](extensions.md)), and the system prompt tells the model to use it first rather than plain shell
searches. When `rg` is on the `PATH`, `search` uses it, and the system prompt also tells the model to use `rg`
through `bash` for what `search` does not cover, since it is faster than plain grep and skips what `.gitignore`
names; where `rg` is not on the `PATH`, the prompt does not name it.

Some habits of the model are handled in the loop rather than left to the prompt: a reply with nothing in it is
retried like a busy server; a function called by its name as if it were a tool gets an error that says it is a
function and how code sent to `lua` calls it; a task that runs out of replies gets one more, to report where it
stands; and a model that answers while its agents are still at work is told once that its answer would end them half
way. For notes to the model that need no code, write `.hx/prompt.md`. When that file, or a project extension, exists but
cannot be read, hx raises rather than going on without it.

## The request

With the Gemini adapter, `M.request` sends one stateless request (`store: false`): the whole conversation as `input` steps, the system prompt
as `system_instruction`, the tools as `function` tools, and `M.effort` (`host.effort`, default `high`), when set, as
`generation_config.thinking_level`. The settings follow Google's guidance for the Gemini 4 models:

- **Thinking level.** Defaults to `high` via `--effort`. `M.xhigh` lists the models that have `xhigh`, `gemini-4-neon` and `gemini-4-helium`; other Gemini and Vertex models (including Vertex's default `gemini-helium`) get `high` for it. [DeepSeek](providers.md#deepseek) uses `max` for its highest effort.
- **No output cap.** `max_output_tokens` caps thinking and answer together and a low cap cuts answers short, so
  none is sent and the API's own budget holds, 65,536 tokens a reply; `M.max_output_tokens` sets another. Carbon
  and Argon send a reply in segments of at most 32,768 tokens, and the loop asks for the rest, as below.
- **No sampling parameters**, and each attempt at a request may take `M.request_seconds` (900): a hard prompt thinks for minutes. One that fails in a passing way is tried up to five times, so a request that times out every time takes that many times as long.

A reply is the steps the API sent, appended to the conversation as they are: a `thought` with its signature, which
a stateless caller must send back unchanged; `model_output`, the answer; and each `function_call`, which the loop
answers with a `function_result` whose `result` is the text and any images or documents `see` added. A reply with
status `requires_continuation` and a `continuation_token` has more to come: the loop sends the same request again
with the token, as the API asks of a stateless caller, and joins the segments into one reply, their steps as sent,
with the usage summed; text that runs across a break prints as one, without a line break added there. A reply with status `incomplete`, or `requires_continuation`
without a token or after 32 segments, was cut off; its tool calls do not run, and it is answered with a request to
go on. `failed` or any status other than `completed` and `requires_action` raises with the API's message. A reply
with nothing but thoughts is asked for again.
Requests that fail with 408, 409, 429 or 5xx, or get no answer, are tried five times
with jittered backoff, respecting `Retry-After` when larger.

When a reply's prompt approaches `M.compact_at` tokens (150,000; for a reply in segments, the first segment's prompt,
since each later one counts the earlier output again), the loop tracks calibrated token growth (from observed
`initial_input_tokens` and an EMA of bytes per token, marked stale after any edit or compaction) plus the largest
recent turn jump. Under `M.context_mode = "edit"` (default), the loop appends a tail-only notice at `M.context_warn`
(0.6) and up to `M.compact_nudges` (3) urgent nudges at `M.context_urgent` (0.8) or when the next turn could cross
`M.compact_at`, letting the model prune completed turns with `ctx.replace` or `ctx.collapse` first. Edits stage during
a `lua` call, roll back if the call fails, enforce a shrink gate, and keep untouched `thought` and `function_call`
steps intact. Setting `M.context_mode = "notices"` keeps tail notices without exposing `ctx`; `"off"` disables notices.
The built-in `context` skill provides cache-aware editing rules.

If `initial_input_tokens` passes `M.compact_at`, or urgent nudges are exhausted without shrinking below the headroom
margin, the loop falls back to `M.compact` over the edited effective conversation. It keeps the newest turns as they
were, as many whole replies with their results as fit in `M.compact_keep` (0.3) of the conversation, counted in bytes
of JSON, and asks the model, on a fork that holds only the older part, for a checkpoint (`M.compact_prompt`) at
`M.compact_effort` (default `low`). The conversation restarts with that checkpoint followed by `M.resume_kept_prompt`,
or `M.resume_prompt` when nothing was kept. `M.resume_text` also lists globals set by the model's code. Those globals
survive compaction even when the checkpoint omits them. The kept turns follow. If no summary comes back, or it is no
shorter than what it would replace, the conversation is kept and compacted after a later reply. If a provider rejects a
request with a context-overflow error (`provider.is_context_overflow`), the loop attempts automatic recovery by
compacting or trimming oversized tail tool results (preserving spill paths) and retrying before failing the turn.

Caching is Gemini's own implicit kind, and the loop keeps a prefix that only grows: the system prompt is built
once per run, the tool description never changes, JSON keys are sorted, and the history is only appended to unless
edited through `ctx` or earlier files have to be dropped past `M.session_image_bytes`. Each `.hx/log/*.json` save
records a `prefix` reuse summary (`requests`, `reused_bytes`, `total_bytes`, `ratio`). The
line at the end of a run gives the replies, the tokens in, those read from the cache (`total_cached_tokens`), and
the tokens out, thoughts included. A run that used several models, a
sub-agent on another say, gets such a line for each, headed by the model's name: their prices differ, so one sum
would not say what the run cost.

When a `.hx` directory exists, each session's conversation is saved to `.hx/log/` as JSON, after every reply that
called tools and its results as well as at the end of a turn, so a run killed half-way leaves its log too. Whether
the directory exists is looked at with each save, so a session that makes `.hx` itself keeps its log. `hx --resume LOG TASK` starts a session from such a file's steps, and `--resume last` from the newest one that is not an agent's. It orders sessions by the start time in their filenames, using the file's modification time for older filenames without a precise start time. A call the old session never answered is answered as abandoned, the system prompt is the new session's, and the new session saves to a log of its own. A
sub-agent's conversation, one whose turn runs inside another turn, is saved the same way beside the session's,
under the session's name with `-sub-1`, `-sub-2` and so on; so is each agent's, in the order the agents were
first given a task. The logs hold file contents, so that directory
carries a `.gitignore` that keeps all of it out of git.

When you approve a new path at the conversation prompt, hx creates `.hx/log/` if needed and resumes the
exact conversation it just saved. This restart keeps the previous system prompt and completed tool results
and continues the same turn with only a notice of the approved grant added to the history. Saved tool output in
the session's temporary directory stays available. Luau globals and running jobs do not survive the restart.

## The conversation is a state machine

The Interactions API accepts one shape of history only: every `function_call` is answered by exactly one
`function_result`, and the model is asked only after the user's input or a result. The loop keeps the history
in a `Conversation` whose state is read off its steps, and each operation is legal in some states only:

| State | History | Allowed operations |
|---|---|---|
| `idle` | Empty or a finished reply | `say`, `restart`, `edit` |
| `ready` | User input or a complete batch of results | `say`, `restart`, `reply`, `edit` |
| `owing` | At least one unanswered call | `answer` |

`abandon` answers every outstanding call with an error and otherwise does nothing. A fork, a restored
session and a restart with retained steps all derive their state from the resulting history. Once the
first result arrives, only results may follow until every call in that batch has an answer.

An illegal operation raises and changes nothing, so an interrupt, a cut-off reply or a compaction cannot leave
a history the API would reject.
