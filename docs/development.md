# Development

Where each part of hx lives:

| File | Holds |
|---|---|
| `src/main.cpp` | process startup, private `$TMPDIR`, wiring the sandbox and VM together |
| `src/cli.cpp` | CLI options, `--init`, model/endpoint resolution and scrubbing secrets from the environment |
| `src/config.cpp` | `hx config` global and per-project default storage and precedence outside the wall |
| `src/chatsub.cpp` | `hx chatsub` OAuth login, profile management, token refresh and ChatGPT plan session helper |
| `src/provider.cpp` | provider selection, model aliases, session URL and authentication scheme |
| `lua/ext/_provider_*.luau` | [provider adapters](providers.md) for model requests and replies |
| `src/vm.cpp` | Luau VM lifecycle, `/proc/meminfo` memory budgeting, library freezing and chunk execution |
| `src/sandbox.cpp` | path trust, Landlock rule construction (`WallPolicy`), and `Sandbox` (a `Host` cannot be built without it) |
| `src/host.cpp` | the `host` table and the VM: stops and time limits at safepoints, `host.try`, `host.timed`, `host.load`, `host.post`, `host.spawn`, `host.wait` and the small primitives |
| `src/host_sh.cpp` | `host.sh` (forking the command behind its wall, limits and both ends of its output), signals, waiting and killing started processes |
| `src/host_files.cpp` | `host.read`, `host.write`, `host.list`, `host.walk` and `host.stat` |
| `src/host_internal.h`, `src/sys.h` | what the `host*.cpp` files share, and the small system helpers every file uses |
| `src/json.cpp` | JSON between Lua values and text, on yyjson's reader and writer |
| `lua/loop.luau` | the agent loop, tool dispatch and session state |
| `lua/ext/_files.luau` | symlink resolution for write tracking and revision-based caching for CSV and data loaders |
| `lua/ext/_format.luau` | display of printed and returned values and clipping of single-line descriptions |
| `lua/ext/_check.luau` | argument checks shared by built-in extensions |
| `lua/ext/_options.luau` | rejection of unknown names in options tables |
| `lua/ext/_agents.luau` | FIFO queue, child collection, cancellation and request handles |
| `lua/ext/_board.luau` | peer message board with lock-free reads, `flock` CAS atomic claims/pins/tasks and bounded auto-injection |
| `lua/ext/_climb.luau` | clean-reset hill-climbing relay/swarm loop, host-isolated eval and Two-Gate plateau referee |
| `lua/ext/_swarm.luau` | host-driven predefined single- and multi-role `PostOffice` workflows with Landlock write narrowing |
| `lua/ext/_context.luau`, `_workspace.luau`, `_http.luau`, `_responses.luau`, `_deepseek.luau` | internal helpers for `ctx` context editing, staged workspaces, HTTP retries and Responses/DeepSeek formatting |
| `lua/ext/*.luau` | the built-in extensions, one per file; each file in `lua/ext/` is built in under its name |
| `.agents/skills/hx/` | the `hx` router skill (`SKILL.md` compiled into the binary, plus `references/*.md` beside it) |
| `lua/skills/*/SKILL.md` | built-in skills (`rpi`, `review`, `context`, `climb`, `board`), with optional `init.luau` in the same directory |

Development build, with AddressSanitizer, UBSan and warnings as errors:

```
cmake --preset dev && cmake --build --preset dev && ctest --preset dev
clang-format --dry-run --Werror src/*.cpp src/*.h
clang-tidy -p build-dev --quiet src/*.cpp
```

`tests/dst/run.luau` runs Deterministic Simulation Tests inside `hx --run` against the embedded `loop.luau` and
extensions using a single-threaded tick scheduler, seeded PRNG, simulated HTTP/shell fault injection, and an in-memory
VFS with crash durability checks (`turn_context`, `agents`, `board`, `climb`, `swarm`, `providers`, `workspace`, `fail_loud`, plus a static determinism check).

`tests/agent_test.py` drives the whole binary against a stand-in model server, a fresh project and home directory
for each test, covering the loop, providers, workflows and Landlock wall.

The Luau files in `lua/` are `--!strict`; a public extension carries that on its second line, because its first is the
description the system prompt shows. `.luaurc` names the globals the host provides. When `luau-analyze` is
on PATH at configure time, CTest checks the loop, extensions, skill initializers and `tests/dst/*.luau`.
Any diagnostic fails the test. Use the default solver from Luau 0.751, matching this build.
To require the check explicitly, run

```
cmake --preset release -DLUAU_ANALYZE="$(command -v luau-analyze)"
ctest --preset release -R '^analyze$' --no-tests=error
```

`tests/live_test.py` runs the agent against the real endpoint: making and editing files, reading a line range,
noticing a failed command, following a long output to its file, compacting a Vietnamese conversation into English
checkpoints that keep a fact, giving up a status polled between sleeps, reporting when out of replies,
following a skill (one listed in the prompt, one listed by name only, one found by searching, and one in the home
directory that only `--ro` makes reachable), and leading agents: two at work side by side, with a task sent back
to the one that did the work, and `--workflow rpi` planning a change that its agents write. It
costs tokens, so ctest
leaves it out: `python3 tests/live_test.py build/hx` with `GEMINI_API_KEY` set.
