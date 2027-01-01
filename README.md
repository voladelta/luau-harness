# hx

A small coding-agent host for one project at a time: a Luau VM, one tool that runs Luau, and one kernel-enforced
wall.

The C++ host runs a Luau loop and scheduler. Your project can change the loop, and the model can extend
the harness by writing Luau modules into the project.

```
cd my-project
export GEMINI_API_KEY=...
hx "add a --json flag to the export command and test it"
hx --model carbon "same, on Gemini 4 Carbon"
hx --workflow rpi "move the config loader to TOML"   # Carbon researches and plans, Helium agents implement
hx --workflow review "review the current diff"
hx --workflow climb "minimize clock cycles in schedule.py"
hx --workflow board "investigate and fix the flaky test suite with parallel agents"
hx --resume last "now add the tests"        # go on from the last conversation saved in .hx/log
```

For an eligible [ChatGPT plan](docs/providers.md#chatgpt-plan), run `hx chatsub login personal` and then
`HX_PROVIDER=chatsub HX_CHATSUB_PROFILE=personal hx "review the diff"`.

For [DeepSeek Flash](docs/providers.md#deepseek), export `DEEPSEEK_API_KEY` and run
`HX_PROVIDER=deepseek hx "review the diff"`. The default effort is high.

To use [Vertex AI](docs/usage.md#vertex-ai) with an authenticated Google Cloud CLI account, run
`HX_VERTEX_PROJECT=my-project HX_VERTEX_TOKEN="$(gcloud auth print-access-token)" hx "review the diff"`.

## The idea

- **The host is a kernel, not a framework.** It gives Luau a POST to the endpoints it holds the keys for, a
  shell, file access and JSON. That is all. There is no plugin system or package format; `hx config` saves
  only CLI defaults outside the wall.
- **The loop belongs to the project.** `hx --init` writes `.hx/loop.luau`, a short file that loads the loop built
  into hx and changes what this project needs: the model, the prompt, the functions, the retry and compaction
  rules. What it leaves alone keeps up with hx. `hx --init --full` copies the whole built-in loop instead, and
  the project owns all of it.
- **One tool, and it is code.** The model acts by sending Luau to its one tool, `lua`. `bash`, `read`, `write`
  and `edit` are functions that code calls, next to the project's own functions and extensions, so a step that
  takes ten calls elsewhere can be one loop here.
- **One wall, built by the kernel.** Before anything runs, the process confines itself with Landlock. The VM,
  the file functions and every command the model starts inherit the same rules, so no function needs a path
  check and no command needs to be judged by its text.
- **A workflow is a skill.** Select it with `--workflow NAME`. Its instructions guide the lead for the session.
  An optional `init.luau` beside the skill can set defaults, add functions and compose checks before a reply.
- **A lead and its agents.** The model can give tasks to agents, each a model with a conversation of its own in a
  fork of hx behind the same wall, and they work at the same time. With `--workflow rpi` on Gemini and Vertex, Carbon leads by the rpi workflow:
  it researches and plans, agents on Helium implement, and it verifies their work and sends back what
  fails.
- **Extensions have no more power than the model.** An extension is Luau running in the same confined process.
  It can do nothing the model's own Luau code could not, so nothing needs to be approved, staged or trusted.

## Build

Needs Linux 5.13 or later (Landlock), a C++23 compiler and standard library (tested with GCC 15 and libstdc++ 15),
CMake 3.28, Ninja, libcurl and OpenSSL 3 development headers, and `bash` at run time.

```
cmake --preset release
cmake --build --preset release
ctest --preset release            # needs python3, the openssl CLI and a kernel with Landlock
cmake --install build             # optional
```

The first configure downloads two pinned dependencies: [Luau](https://github.com/luau-lang/luau) (the VM and
compiler) and [yyjson](https://github.com/ibireme/yyjson).

## Use

```
hx [options] [TASK...]              run the agent; without a task, read it from stdin or start a prompt
hx [options] --run FILE [ARGS...]   run a Luau script with the host primitives (FILE - reads stdin)
hx --init [--full]                  write .hx/loop.luau, which starts from the built-in loop (--full: a copy)
hx --workflow NAME [options] [TASK...]  lead a session with a skill such as rpi or review
hx chatsub login|status|logout|forget|models PROFILE  manage a ChatGPT plan profile
hx config [-g|-l] [options]         view or save default options globally (-g/--global) or per project (-l/--local)
hx --help | --version
```

A task is any words at all: `hx run the tests` asks the model. The model's words go to stdout and progress lines to
stderr, so `hx "..." > answer.txt` captures the answer. Every option, variable and exit status is in
[docs/usage.md](docs/usage.md).

## Documentation

| Topic | What it covers |
|---|---|
| [Usage](docs/usage.md) | options, environment variables, exit status, the prompt |
| [The wall](docs/wall.md) | what Landlock lets in, how secrets are kept from the model, and what the wall does not do |
| [Model providers](docs/providers.md) | select Gemini, Vertex AI, DeepSeek or a ChatGPT plan, or add a Luau adapter for a bearer-token endpoint |
| [The loop](docs/loop.md) | the agent's one tool and its functions, `.hx/loop.luau`, Gemini settings, compaction, caching, logs |
| [Agents](docs/agents.md) | `agents()`, which runs tasks side by side, request handles, and workflows |
| [Swarm](docs/swarm.md) | `_swarm`: predefined single- and multi-role workflows with Landlock write narrowing and resumable runs |
| [Climb](docs/climb.md) | `--workflow climb`: clean-reset relay and parallel swarm hill-climbing harness |
| [Board](docs/board.md) | `--workflow board`: domain-agnostic peer message board with atomic claims and pinned values |
| [Extensions](docs/extensions.md) | `.hx/ext/`, and the built-in `bytes`, `text`, `path`, `csv`, `data`, `search`, `http`, `web`, `exa` and DeepSeek (`ds_*`) tools |
| [Skills](docs/skills.md) | where hx finds skills, how the model loads them, and the built-in `hx`, `rpi`, `review`, `context`, `climb` and `board` |
| [Host primitives](docs/host.md) | every `host.*` and `json.*` call Luau has |
| [Development](docs/development.md) | the source files, the dev build, linters and tests |

## Limits

- Each session uses one [model provider](docs/providers.md). The lead and its agents can choose different
  models on the same provider. The default is Gemini Interactions with `gemini-4-helium`.
- Agents share one project directory unless a task asks for a copy or staged workspace. Nothing keeps two agents in the project from
  writing the same file or from building in the same directory at once but the lead's plan; one given
  `copy = true` works alone and hands back a patch.
- No incremental output display: a reply appears when complete (Vertex and ChatGPT stream internally and buffer until done).
- Tool calls in one reply run one after another.
- The whole conversation is encoded again for every request. At 5 MB that takes 16 ms.
- Linux only.
- Numbers are doubles, so integers above 2^53 in JSON lose precision.

## License

MIT. See [LICENSE](LICENSE).
