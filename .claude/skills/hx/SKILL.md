---
name: hx
description: Use, extend or change hx, the Luau coding-agent host. Use when asked to hand hx a task, script it with `hx --run`, judge a change with `hx --judge`, add an extension, skill, project function or sub-agent under `.hx/`, or work on hx's own source.
---
# hx

hx is a coding-agent host for one project at a time: a Luau VM, one tool (`lua`) that runs Luau, and one
Landlock wall around all of it. The agent loop is a Luau file, so the harness grows by files written into the
project.

You are in one of two places:

- **Outside**: in a shell, as a person or another agent such as Claude Code. You start `hx` as a command.
- **Inside**: you are the model hx runs. You have the `lua` tool, and your code calls `bash`, `read`, `write`,
  `edit`, `see`, `skill` and `ext`. `see(path)` puts an image, or a PDF, Word, PowerPoint, Excel or OpenDocument file, into the
  call's result for you to look at.

The files under `.hx/` mean the same whoever writes them, so extending hx is the same work from either place.

## What to make

Take the first row that does the job.

| The need | Make | Takes effect |
|---|---|---|
| A chore in code that will come up again | an extension, `.hx/ext/NAME.luau` | at the next `ext("NAME")` |
| A procedure to follow, as text | a skill, `.hx/skills/NAME/SKILL.md` | at the next `skill("NAME")` |
| Notes every session should read | `.hx/prompt.md` | next session |
| A function the model always has, a changed setting or prompt, a sub-agent | `.hx/loop.luau` | next session |
| A script with hx's primitives and wall, and no model | `hx --run FILE` | at once |
| A new primitive, another wall, a built-in extension | hx's own source | after a build |

The system prompt is built once, when a session starts: an extension or skill written now can be called now, and
is listed from the next session on. Commit `.hx/`; `.hx/log/` keeps itself out of git.

## Running hx, from outside

```
hx [options] TASK...                  the agent; every word from the first that is not an option is the task
hx [options] < task.txt               with no task words, the task is all of stdin
hx [options] --run FILE [ARGS...]     a Luau script with the host primitives; FILE - reads the script from stdin
hx --init [--full]                    write .hx/loop.luau (see "The loop")
hx --judge KIT [options] TASK...      the agent, with a judge (see "The judge")
hx --rpi [options] TASK...            the agent as the lead of agents (see "Agents")
```

- Start it in the project directory. It refuses `/`, the home directory and any directory that holds it.
- It needs `GEMINI_API_KEY` in the environment. `--model carbon|argon|neon|hydrogen|NAME` picks the model,
  `gemini-4-hydrogen` by default, and `--effort low|medium|high|xhigh` sets the thinking level (`high` by default;
  `xhigh` falls back to `high` on models without it). `--run` needs no key.
- The answer goes to stdout, progress and errors to stderr: `hx -q "..." > answer.txt`. Exit status: 0 done, 1 the
  run failed, 2 bad usage or hx cannot start here, 130 interrupted, 143 terminated.
- When no person is at the terminal, pass `--no-input` and the task as words or on stdin. Stdin is read only when
  there are no task words: `git diff | hx review this` sends the words alone, and
  `{ echo review this change; git diff; } | hx` sends both. A task takes minutes, so give the command a long
  timeout or run it in the background.
- The wall: hx writes only the project directory and its own `$TMPDIR`, and reads those plus the system
  directories and the programs on `PATH` (each directory on it, and where its links point). What a toolchain
  needs beyond its programs, such as `~/.rustup`, needs `--ro PATH` or `--rw PATH`. Variables that look like
  secrets are taken out of the environment of commands; `--keep-env NAME` keeps one. The network is open.
  `--no-sandbox` takes the wall away: do not pass it unless the user asked.
- When stdin is a terminal (unless `--no-input` or `--judge` is set), hx can ask for a path after a file tool is
  denied by the wall, or when the model calls `ask_access(path, "ro" | "rw")` after a command hits
  `Permission denied`. A yes grants that path to a fresh worker and resumes the exact saved turn, including the
  denial; a no carries on as before. It does not replay calls or prompt in non-terminal, `--no-input`, or judged
  runs.
- `--resume LOG` goes on from a conversation saved in `.hx/log/` (a project with `.hx/` saves each one), and
  `--resume last` from the newest. `--endpoint NAME=URL` adds an endpoint an extension reaches with
  `host.post(NAME, body)`; its key comes from `NAME_API_KEY` and never reaches Luau.
- Nothing asks before a file changes, and git is the undo: commit first, then read `git diff`. For a task that
  reads text nobody vouches for, run hx in a clone and pull from it, since hooks and `.git/config` do not show
  in a diff.
- To see what a session did, read its log: where a `.hx` directory exists, each session's conversation is saved
  as JSON in `.hx/log/TIME-ID.json`, and each agent's or sub-agent's beside it as `TIME-ID-sub-N.json`. Approving
  a path creates `.hx/log/` if needed; otherwise a project with no `.hx` directory keeps no log.
- `hx --help` has every option and variable.

## From inside a session

- An extension or a skill you write is there at once: call it in the session that wrote it. A change to
  `.hx/loop.luau` or `.hx/prompt.md` waits for the next session.
- Commands you start do not have the API key, so a nested `hx TASK` cannot reach the model. To hand work to
  other conversations, call `agents` (below). A nested `hx --run FILE` works when the `hx` binary is inside the
  wall, as one installed under `/usr` is.
- `host.default_loop` is the built-in loop's source, the reference for everything `M` has:
  `host.write(host.env("TMPDIR") .. "/loop.luau", host.default_loop)`, then `read` or `rg` it. From outside,
  `echo 'print(host.default_loop)' | hx --run -` prints it.

## Agents

`agents(tasks)` is a function every session has. It gives each task to an agent, a model with a conversation of its
own in a fork of hx, behind the same wall and with the same functions. All of them work at the same time, and
the call returns their reports, each one's last words:

```lua
return agents({
	{ name = "parser", task = [==[In src/parse.c, make parse_line accept CRLF line ends. ... Check with make test-parse.]==] },
	{ name = "docs", task = [==[In README.md, document the --strict flag. ...]==] },
})
```

- An agent knows only what its task says: name the files, what to change and leave alone, and the check to run.
- Agents share the project's files and nothing else, so tasks at work together must not write the same files.
  `write` refuses to overwrite a file that changed since the conversation last read or wrote it, and says to
  read it first; commands are not checked.
- A report names the files the agent wrote and the log its conversation is in.
  `agents({ { name = "parser", stop = true } })` stops an agent at work.
- `copy = true` in a task: the agent works alone in a fresh copy of the project (on disk in `host.copies`,
  reflinked where the filesystem can), with the project itself out of its reach, and its report gives its
  change as a patch to take with `git apply` or leave, and names what it changed that the patch leaves out: for
  ideas that compete or touch the same files. Each task gets a fresh copy of the project as it then stands, so
  apply a patch before sending work on it back; an agent keeps the way of working its first task set.
- A task for a name that already has an agent goes on in that agent's conversation: send work back to be fixed
  under the name that did it. A new name starts a new agent.
- The call returns after `M.agent_wait` seconds at most (270), with the reports so far and a line for each
  agent still at work; `agents()` with no tasks waits again. A report is given once.
- Agents run on the session's model, and on Hydrogen under `--rpi`. They have no `agents` of their own, and their words go to stderr, not into the answer.
- `hx --rpi TASK`, from outside, leads the whole task that way by the built-in skill `rpi` (research, plan,
  implement): the lead, Carbon unless `--model` names another, researches and plans, agents implement, and it
  verifies and sends back what fails. Inside any session, `skill("rpi")` is the same procedure.
- In `.hx/loop.luau`: `M.agent_model`, `M.agent_limit` (8 at once), `M.agent_wait`, `M.agent_seconds` (1800 a
  run), `M.agent_prompt` and `M.agent_copy_prompt`. `M.workflow = "NAME"` starts every session under that skill, as `--rpi` does under
  `rpi`, and a project's own `.hx/skills/rpi/SKILL.md` takes the built-in one's place.

## Extensions

`.hx/ext/NAME.luau`, where NAME is letters, digits, `_` and `-`. The first line is a comment that says what it
does and how to call it: that line is all a later session's prompt shows. The module returns a table of
functions.

```lua
-- counts TODO comments per file: count(dir) -> text
return {
	count = function(dir)
		return host.sh(("grep -rc TODO %s | grep -v ':0$'"):format(dir)).out
	end,
}
```

- Call it as `ext("NAME").count("src")`. A changed file is loaded again at its next use.
- It sees what the model's code sees: `bash`, `read`, `write`, `edit`, `see`, `skill`, `ext`, `host.*`, `json.*`. Its
  globals are its own, and what it prints goes into the tool result.
- Report failure with `error(message, 0)`. Return text, or a table: a table shows as JSON, unless its metatable
  has `__tostring`.
- A name that starts with `_` is a helper for other extensions and is not listed. `bytes`, `text`, `path`, `csv`,
  `data`, `search`, `http`, `web`, `exa` and `_http` are built in; a project's file of the same name takes the
  place of one.
- Keep it as small as the chore. Try it before you report: from inside, call it; from outside,

```
echo 'local loop = host.load(host.default_loop, "=loop")() print(loop.ext("NAME").count("src"))' | hx -q --run -
```

## Skills

`NAME/SKILL.md` in `.hx/skills/`, `.agents/skills/` or `.claude/skills/`, searched in that order, then in
`~/.agents/skills/` and `~/.claude/skills/` when `--ro` opens them, then among the skills built into hx (this
one). The first skill of a name wins. Claude Code reads `.claude/skills/` too, so a skill both agents should
follow goes there, once.

```
---
name: release-notes
description: Write release notes from the git log. Use when asked for release notes or a changelog entry.
---
Group commits by area, newest first. Run scripts/authors.sh for the credits line.
```

- The description is what a model picks the skill by: say what it does and when to use it, within 250
  characters, the most hx lists.
- Scripts and references go beside `SKILL.md`; `skill(NAME)` names them by their paths from the project.
- hx reads `name`, `description` and `disable-model-invocation: true` (not listed, still loads by name), and
  ignores other fields. `skill()` with no name lists the skills with their descriptions, as a name no skill has does.

## The loop

`hx --init` writes `.hx/loop.luau`, which loads the built-in loop as `M`, changes what the project needs and
returns it. What it leaves alone keeps up with hx; `--full` copies the whole loop instead, which the project then
owns. Change these through `M`:

- Settings: `M.effort` (`"high"` by default), `M.max_replies` (200), `M.compact_at` (150000 prompt tokens),
  `M.compact_keep` (0.3 of the conversation kept as it was), `M.max_output_tokens` (unset: the API's 65,536),
  `M.output_limit` (30000 bytes of a result), `M.call_seconds` (600), `M.layout_lines` (60), `M.skill_dirs`.
- Parts to replace or wrap: `M.system_prompt`, `M.layout`, `M.request`, `M.turn`, `M.compact`,
  `M.compact_prompt`, `M.functions`, `M.tools`.
- Lead-turn hooks: `M.before_turn(task)` can return context for the first request. `M.before_finish(reply, text)`
  returns `nil` to accept a final reply, `text` being what would print, or a non-empty string that goes back
  inside `M.finish_feedback` for another attempt before anything prints. `M.finish_retries` (2) caps those
  retries; any other return value fails the turn.

A function the model's code can call, here one that hands a task to a sub-agent with a conversation of its own:

```lua
local M = host.load(host.default_loop, "=loop")()

local system -- built at the first use, once, so that every sub-agent reads the same cached prompt
table.insert(M.functions, {
	name = "delegate",
	usage = "delegate(task) -> text: gives the task to a sub-agent with a fresh conversation; returns its last words.",
	run = function(task)
		system = system or M.system_prompt()
		local talk = M.Conversation.new()
		talk:say(task)
		M.turn(system, talk) -- replies and tool calls until the sub-agent is done; raises if it fails
		local words = {}
		for _, step in talk.steps do
			if step.type == "user_input" or step.type == "function_result" then
				table.clear(words)
			elseif step.type == "model_output" then
				local parts = {}
				for _, part in step.content or {} do
					if part.type == "text" and part.text and part.text ~= "" then
						table.insert(parts, part.text)
					end
				end
				if #parts > 0 then
					table.insert(words, table.concat(parts))
				end
			end
		end
		return table.concat(words, "\n")
	end,
})

return M
```

- `usage` is the one line the model reads about a function, in the `lua` tool's description, not in the system
  prompt; `run` returns what the model should see and raises to report failure.
- This sub-agent runs inside the session's process while the session waits, one at a time. For several at once,
  each in a process of its own, `agents` is already there (see "Agents").
- A sub-agent shares the model's globals and the wall. Its words also go to stdout, its replies are counted in
  the line at the end of the run, and its conversation has a log of its own (see "Running hx").
- A sub-agent runs on another model when its conversation names one: `M.Conversation.new("gemini-4-hydrogen")`.
  Every model is asked through the one endpoint with the one key.
- Keep what goes to the model the same from request to request, or the prompt cache is lost: build prompt text
  once, and put nothing that changes (a clock, a counter) into the system prompt or a `usage` line.
- A loop that does not load, or returns no table with a `main` function, stops hx with the reason on stderr;
  `hx --built-in-loop TASK` runs without it. So check after every change:

```
echo 'local M = assert(host.load(assert(host.read(".hx/loop.luau")), "=.hx/loop.luau"))()
assert(type(M.main) == "function") print("loop ok")' | hx -q --run -
```

## Scripts: `hx --run`

A script gets `host`, `json` and the standard Luau libraries, behind the same wall as the agent, with no model
loop and needing no key. Its arguments are `host.args`, and `print` writes to stdout. There is no `require`: load
another file with `host.load(host.read(path), "=" .. path)()`. An error exits 1. A script that returns a table
with a `main` function is a module: `main()` runs, and the number it returns is the exit status.

| Primitive | Returns |
|---|---|
| `host.post(endpoint, body, {timeout=600})` | `status, text[, retry_after]`, or `nil, error`: POST JSON (string `body`) to `session`, `exa`, `contents` or a `--endpoint NAME=URL`. Returns `nil, error` for `exa`, `contents` or `--endpoint` without its key; `--run` needs no `GEMINI_API_KEY`, so `session` sends no key unless one was in the environment |
| `host.sh(command, {timeout=120, input=, cwd=, env=, read=, write=, inert=, hangup=, split=})` | `{out, err, code, signal, timed_out, seconds, omitted, err_omitted}`: `out` whole up to 16 MiB, clipped past that (`omitted` counts lost bytes); with `split = true` it is stdout alone and `err` is stderr (`err_omitted` counts what `err` lost). `command` is a bash string, or `{program, arg, ...}` with no quoting needed; `input` goes to stdin; `cwd` is where it runs; `env` sets variables, `false` takes one away; `read`, `write` and `inert` list paths for a narrower wall; `hangup = true` ends it when stdin's writer hangs up |
| `host.read(path)`, `host.write(path, data)`, `host.list(dir)` | the value, or `nil, error`: they do not raise. `write` makes missing directories |
| `host.walk(dir, {glob=, depth=})`, `host.stat(path)` | every path under `dir`, sorted, `.git` left out, `"**/*.luau"`; `{type, size, mtime, mode, target, revision}` of a path, a link not followed (`revision` tracks file identity, size and timestamps). Or `nil, error` |
| `host.load(source, name, env?)` | a function, or `nil, error` |
| `host.try(fn, ...)`, `host.timed(seconds, fn, ...)` | `true, ...` or `false, error` |
| `host.spawn(fn, ...)` | an id: forks hx, and the child runs `fn(...)` in a copy of the VM while the parent goes on. Only files and the string `fn` returns reach the parent. `host.spawn({ cwd = DIR }, fn, ...)` runs it in `DIR`, outside the project, which is then out of its reach, with a `$TMPDIR` of its own |
| `host.judge(line?)`, `host.judge_owed()` | `{lines}, pending`: sends a line to the judge, if given, and returns what it answers before the `host.timed` limit, `pending` counting what it still owes; the number of verdicts owed |
| `host.cpus(list?)` | the CPUs this process may use; with a list, pins it and all it starts to those for good (a later request for others changes nothing) |
| `host.wait(seconds?)` | `id, ok, text` for the first child that has ended (`text` is what `fn` returned or raised), or `nil, running` when none ends in time |
| `host.stop(id)` | asks child `id` to stop (SIGTERM); `host.wait` then returns it as `false, "terminated"` |
| `host.clip(text, limit)` | `text`, or `head, tail` when it is longer |
| `host.log(text)`, `host.input(prompt)` | a line to stderr; a line from stdin, or `nil` at its end |
| `host.sleep(seconds)`, `host.env(name)` | |
| `host.wall_time()`, `host.printable(text)` | epoch `seconds, nanoseconds`; `text` without terminal control characters (other than tab and newline) or reordering marks |
| `host.args`, `host.cwd`, `host.model`, `host.effort`, `host.sandboxed`, `host.quiet`, `host.tty`, `host.interactive`, `host.judged`, `host.judge_pinned`, `host.copies`, `host.workflow`, `host.resume`, `host.default_loop` | values, not calls (`tty` for stdout, `interactive` for a prompt, `judged` for `--judge`, `judge_pinned` when its kit gave it CPUs of its own, `copies` for the session's copies of the project, `workflow` for `"rpi"` or `nil`, `resume` for `--resume` or `nil`) |
| `host.endpoints`, `host.extensions`, `host.skills` | read-only tables: reachable endpoints (`true` when keyed or keyless), built-in extension sources and built-in `SKILL.md` texts |
| `json.encode(value, {indent=})`, `json.decode(text)`, `json.array(t)`, `json.null` | keys are written sorted; `indent` puts a member on each line |

Ctrl-C raises `"interrupted"` again at every step until the outermost `host.try` or `host.timed` returns, so a
plain `pcall` cannot swallow a stop. Inside `host.timed`, `post`, `sh` and `sleep` give up when the limit
passes, and so do `read` and `write` waiting on a FIFO or a device.

## The judge

With `--judge KIT` the model only proposes: a judge it cannot read measures each `submit(note)` against the best
version so far and keeps a change only when it wins twice. Use it for tasks with a number to push, where an agent
could otherwise make the number only look better.

- A kit is a directory outside the wall: `run` (required, executable, exits 0 when it worked, timed by hx),
  optional `build`, optional `check DIR` (runs in the kit's directory, exits 0 when the output in
  `DIR/.judge/stdout` is right; a number on its last line is the score, higher is better), optional `kit.json`
  (`{"runs": 5, "margin": 0.02, "timeout": 600, "blind": false}`, plus `allow` and `deny` path patterns that
  limit what a submission may change, `.gitignore`-style, `*.log` at any depth and `**` alone between slashes,
  shown to the model and applied to every file, ignored ones too, and `cpus`, which gives the judge that many CPUs
  of its own, from one kind of core where it can, so that agents given `copy = true` can work while it measures).
- Keep the answers in `check`: the candidate's code can read `run`. Better, need none: `run` and `check` see
  `HX_JUDGE_SEED`, new for each pair and the same for both of its runs, and a candidate is checked as
  `check DIR REF`, with the champion's run of that pair in `REF`. A `run` that makes its inputs from the seed and
  a `check` that compares `DIR` with `REF` meet inputs no submission was written for. The start and the
  champion's runs get `check DIR` alone: pass those too, and score both kinds of call or neither. Before
  trusting a kit, try it on the unchanged project and on a change known to be bad.
- `check` runs no file the model can write, in the project, the run's copy or a `--rw` path, and reads no `--rw`
  path: a toolchain it needs goes in a `--ro` path of its own, one that holds neither.
- Verdicts, patches and `ledger.jsonl` go to `~/.local/state/hx/judge/PROJECT-TIME-XXXXXX`; `champion.patch`
  there applies with `git apply`.

## Changing hx itself

In hx's repository, `README.md` and `docs/` are the reference: they describe every behaviour, and a change
that alters one changes its paragraph too.

| To change | Edit |
|---|---|
| The agent: prompt, functions, turns, compaction, skills | `lua/loop.luau` |
| What `hx --init` writes | `lua/overlay.luau` |
| A built-in extension (each file is one, by its name) | `lua/ext/NAME.luau` |
| This skill, which is built into hx | `.claude/skills/hx/SKILL.md` |
| A built-in skill for hx's model alone, such as `rpi` (each directory is one, by its name) | `lua/skills/NAME/SKILL.md` |
| A primitive | `src/host*.cpp`, and the lists in `src/host.h`, `lua/loop.luau` and `docs/host.md` |
| Options, secrets, what the wall lets in | `src/cli.cpp`, `src/sandbox.cpp` |
| The judge | `lua/judge.luau`, `src/main.cpp` |

```
cmake --preset release && cmake --build --preset release && ctest --preset release
cmake --preset dev && cmake --build --preset dev && ctest --preset dev      # ASan, UBSan, warnings are errors
clang-format --dry-run --Werror src/*.cpp src/*.h
clang-tidy -p build-dev --quiet src/*.cpp
luau-analyze lua/*.luau lua/ext/*.luau tests/*.luau                          # prints nothing when all is well
```

- A build needs a C++20 compiler, CMake 3.28, Ninja and libcurl's headers (`libcurl4-openssl-dev` on Debian and
  Ubuntu). The first configure downloads Luau, yyjson and {fmt}.
- The Luau sources and this skill are compiled into the binary, so build again after editing one.
- Luau files are `--!strict`. Tests are `tests/NAME_test.luau`, which share `tests/check.luau` and run through
  `hx --run`, and `tests/agent_test.py`, which drives the whole agent against a scripted model. A new behaviour
  gets a check in one of them.
- One runs by hand from a scratch directory: `hx -q --ro /path/to/tests --run /path/to/tests/skills_test.luau`.
- No explanatory comments; `AGENTS.md` lists the few comments that stay. Commit messages say what is true now, in
  plain sentences: `loop: an edit in a \r\n file keeps its line ends`.
