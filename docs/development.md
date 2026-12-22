# Development

Where each part of hx lives:

| File | Holds |
|---|---|
| `src/main.cpp` | process startup, private `$TMPDIR`, wiring the sandbox and VM together |
| `src/cli.cpp` | CLI options, `--init`, model/endpoint resolution and scrubbing secrets from the environment |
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
| `lua/ext/_agents.luau` | FIFO queue, child collection, cancellation and request handles |
| `lua/ext/*.luau` | the built-in extensions, one per file; each file in `lua/ext/` is built in under its name |
| `.agents/skills/hx/SKILL.md` | the built-in skill `hx`, which is also this repository's own skill for hx |
| `lua/skills/*/SKILL.md` | built-in skills including `rpi` and `review`, with optional `init.luau` in the same directory |

Development build, with AddressSanitizer, UBSan and warnings as errors:

```
cmake --preset dev && cmake --build --preset dev && ctest --preset dev
clang-format --dry-run --Werror src/*.cpp src/*.h
clang-tidy -p build-dev --quiet src/*.cpp
```

The Luau tests are `tests/*_test.luau`, and share their checks in `tests/check.luau`. One runs by hand from a
scratch directory, with absolute paths, as `hx -q --ro /path/to/tests --run /path/to/tests/tools_test.luau`: the
`--ro` lets the test read `check.luau` through the wall. The directory a test starts in is its project: `ctest`
gives each an empty one of its own under `test-projects/` in the build directory, so they can run side by side
(`ctest -j`), and a test that writes a `.hx` directory and removes it refuses to start where there is one already.

`tests/agent_test.py` drives the whole binary against a stand-in model server, a fresh project and home directory
for each test. Besides the loop and the wall, it runs the examples of the `hx` skill as they are
written there, the extension, the loop check and the sub-agent, so a change that breaks what the skill tells a
model to type fails a test.

The Luau files in `lua/` are `--!strict`; an extension carries that on its second line, because its first is the
description the system prompt shows. `.luaurc` names the globals the host provides. When `luau-analyze` is
on PATH at configure time, CTest checks the loop, extensions, skill initializers and Luau tests.
Any diagnostic fails the test. Use the default solver from Luau 0.747, matching this build.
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
