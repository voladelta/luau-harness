# Running hx from outside

Run `hx --help` for standard CLI options and environment variables (note `--help` omits `HX_API_URL`, `HX_VERTEX_BASE_URL`, and inverse config flags). This reference caches invocation gotchas, providers, the Landlock wall, logs, and saved defaults.

## Invocation gotchas

```
hx [options] [TASK...]                run the agent; with no task, read stdin or open a TTY prompt
hx [options] < task.txt               read the entire task from piped stdin
hx [options] --run FILE [ARGS...]     run a Luau script behind the wall (FILE - reads stdin; no key needed)
hx --workflow NAME [options] [TASK...]  lead with a workflow skill (rpi, review, climb, board)
hx chatsub login|status|logout|forget|models PROFILE
hx config [-g|-l] [options]           view or save global (-g) or per-project (-l) defaults
```

- **Working directory**: start hx inside the project directory; it refuses `/`, `$HOME`, and any ancestor of `$HOME`.
- **Stdin boundary**: stdin is read only when no task words appear on the command line (`git diff | hx review this` drops stdin). Combine instruction and data on stdin: `{ echo review this change; git diff; } | hx`.
- **Subcommand collision**: put `--` before a task whose first word is `config` or `chatsub` (`hx -- config ...`).
- **Non-interactive runs**: pass `--no-input` to suppress built-in prompting (explicit `host.input` calls in Luau still read stdin). Tasks take minutes, so use a long timeout or run in the background.
- **Streams & exit codes**: stdout holds only the answer; stderr holds progress and errors (`hx -q "..." > answer.txt`). Exit codes: `0` done, `1` run failed, `2` bad usage or refused directory, `130` Ctrl-C, `143` SIGTERM/SIGHUP.

## Providers, models, and effort

Each session uses one provider across lead, workers, and compaction.

| `HX_PROVIDER` | Credentials | Default model | Quirks |
|---|---|---|---|
| `gemini` (default) | `GEMINI_API_KEY` | `gemini-4-helium` | Aliases: `carbon`, `argon`, `neon`, `helium`. `xhigh` applies only to `gemini-4-neon` and `gemini-4-helium` (others get `high`). Override URL via `HX_API_URL` |
| `vertex` (auto if `HX_VERTEX_PROJECT` set) | `HX_VERTEX_PROJECT`, `HX_VERTEX_TOKEN` | `gemini-helium` | `HX_VERTEX_LOCATION` defaults to `global`; expands Gemini aliases; default `gemini-helium` falls back to `high` for `xhigh`. Override via `HX_VERTEX_BASE_URL` |
| `deepseek` | `DEEPSEEK_API_KEY` | `deepseek-flash` | Default effort `high`; use `--effort max` for maximum (`minimal`->`low`, `medium/high/xhigh`->`high`, `max/ultra`->`max`) |
| `fireworks` | `FIREWORKS_API_KEY` | Explicit `--model NAME` | Prepends `accounts/fireworks/routers/` to bare names (paths with `/` pass through); Responses API (`store: false`), omits `tools` when empty; `xhigh`->`high`. Override URL via `HX_FIREWORKS_URL` |
| `chatsub` | `HX_CHATSUB_PROFILE` | First catalog model | Run `hx chatsub login PROFILE` first; requires Landlock; `--priority fast\|normal` (default `normal`) |
| Custom endpoint name | `<NAME>_API_KEY` | Explicit `--model ID` | Add `.hx/ext/_provider_NAME.luau`, set `HX_PROVIDER=NAME`, and pass `--endpoint NAME=URL --model ID` (endpoint names: lowercase `[a-z0-9_-]`, starting with a letter, <= 40 chars; key env uppercases `-` to `_`, e.g. `my-api` -> `MY_API_API_KEY`; see `docs/providers.md`) |

## The Landlock wall and secrets

- **Writable**: the project directory, private `$TMPDIR`, `host.copies`, and `--rw PATH`.
- **Readable**: writable paths, system dirs, trusted absolute `PATH` dirs (excluding `/`, `$HOME`, and ancestors) plus symlink targets and adjacent `lib`/`lib64`/`libexec` for `bin`, user git config (excluding credential files), CA bundle env paths, and `--ro PATH`.
- **Toolchains**: grant external data directories explicitly (for example `--ro ~/.rustup --rw ~/.cargo/registry`).
- **Secret scrubbing**: at startup hx scrubs env vars ending in `KEY`, `TOKEN`, `SECRET`, `PASSWORD`, `PASSWD`, `CREDENTIALS`, `_PAT`, or `_PWD` from both Luau (`host.env`) and child commands. `--keep-env NAME` retains a matching non-endpoint variable; provider keys and `--endpoint` keys are always scrubbed.
- **Network & sockets**: network is open unless narrowed by loop/workflow policy. On x86-64 and aarch64 kernels before Landlock ABI 9, path unix sockets and `io_uring` are blocked by seccomp; pass `--unix-sockets` only when required (Docker, tmux).
- **Interactive grants**: when stdin is a TTY, Landlock is active, and `--no-input` is unset, a file-tool wall denial or `ask_access(path, "ro" | "rw")` after shell `Permission denied` prompts to grant access. Approving (`y`) grants the file (or nearest existing parent directory for a new write), saves the turn including the denial, and restarts hx with the grant—without replaying the call and with Luau globals reset.

## Logs, resume, and `hx config`

- Whenever `.hx/` exists, hx saves session logs to `.hx/log/TIME-ID.json` and worker/sub-agent logs as `TIME-ID-sub-N.json` (interactive grant approval creates `.hx/log/` automatically).
- `--resume LOG` continues from a `.hx/log/` filename or path; `--resume last` resumes the newest lead session.
- `hx config` stores defaults outside the wall in `$XDG_CONFIG_HOME/hx/config.json`. Precedence is `defaults < global (-g) < local (-l) < CLI`: list flags (`--ro`, `--rw`, `--keep-env`, `--endpoint`) merge across scopes; scalars and booleans override (use `--sandbox`, `--no-workflow`, `--no-quiet`, `--input`, `--no-built-in-loop`, `--no-unix-sockets` to negate saved flags).
