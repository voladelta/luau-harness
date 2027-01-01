# Scripts (`hx --run`) and host primitives

`hx [options] --run FILE [ARGS...]` runs a Luau script with `host`, `json`, and standard Luau libraries behind the Landlock wall, with no model loop and no API key required.

## Script contract

- Pass `-` as `FILE` to read stdin. Every word after `FILE` lands in `host.args` (including `-` flags).
- `print` writes to stdout; unhandled errors exit `1`.
- Load sibling files with `host.load(host.read(path), "=" .. path)()` (there is no `require`).
- Returning `{ main = fn }` runs `main()` and uses its numeric return as the exit status.
- Inside an agent session, nested `hx --run FILE` works whenever `hx` is readable inside the wall (such as on `PATH` or under `/usr`).
- Verify a script by running `hx --run FILE [ARGS...]` and checking its exit code and output.

## Primitives

| Primitive | Contract |
|---|---|
| `host.post(endpoint, body, {timeout=600, model?, boundary?})` | `status, text[, retry_after]` or `nil, error`: POST string `body` (JSON, or multipart with `boundary`) to `session`, `exa`, `contents`, keyed DeepSeek tool endpoints, or `--endpoint NAME=URL`. For `gemini`, `--run` allows unauthenticated `session` posts when `GEMINI_API_KEY` is unset; other keyed endpoints return `nil, error` when their key is missing |
| `host.sh(command, {timeout=120, input?, cwd?, env?, read?, write?, inert?, hangup?, split?, network?})` | `{out, err, code, signal, timed_out, seconds, omitted, err_omitted}`: `command` is a bash string or `{prog, arg...}` array (no quoting). `out` clips past 16 MiB (`omitted` lost bytes); `split = true` separates stdout (`out`) and stderr (`err`, `err_omitted`). `env` sets strings/numbers (`false` unsets). `read`/`write`/`inert` narrow Landlock; `network = false` blocks non-`AF_UNIX` sockets; `hangup = true` raises `"hung up"` when stdin's writer hangs up |
| `host.read(path)` / `host.read(path, {beneath=true, max_bytes?})` | contents or `nil, error`. When an options table is passed, `beneath` is a required boolean and `max_bytes` (0..64 MiB) requires `beneath = true`; `openat2(RESOLVE_BENEATH)` under `cwd` rejects absolute paths, symlinks, and escapes outside `cwd` |
| `host.write(path, data, {create_only?, expected_revision?}?)` | `true` or `nil, error`: creates parent directories; replaces ordinary unlinked regular files atomically via rename (hardlinked/device/FIFO fall back to in-place). `create_only` / `expected_revision` serialize the check and replace across processes via `flock` on the parent directory |
| `host.list(dir)`, `host.walk(dir, {glob?, depth?}?)`, `host.stat(path)` | sorted entries (`/` on dirs); sorted relative paths (skipping `.git`, no symlink traversal); `{type, size, mtime, mode, target, revision}` without following symlinks. All return `nil, error` on failure |
| `host.load(source, name, env?)` | compiled function, or `nil, error` |
| `host.try(fn, ...)`, `host.timed(seconds, fn, ...)` | `true, ...` or `false, error` (`"timeout"` on deadline) |
| `host.spawn([opts,] fn, ...)` | child id: forks hx and runs `fn(...)` in a VM copy; only files and returned string reach the parent. Mutually exclusive `cwd = DIR` (outside project; hides project under Landlock), `read_only = true`, or `write = { PATH, ... }` (existing project subpaths only, rejecting `.git`); optional `inherit_grants` (default `true`). `read_only`, `write`, and `inherit_grants = false` require the sandbox (`inherit_grants = false` also requires a narrowing mode) |
| `host.wait(seconds?, ids?)`, `host.stop(id)` | `wait` returns `id, ok, text` or `nil, running`; pass a keyed ID map `{ [id] = true }` (not a list) when mixing raw children with agents. `stop` sends SIGTERM and returns boolean whether the child was still live (`wait` yields `false, "terminated"` unless `fn` caught it) |
| `host.cpus(list?)`, `host.clip(text, limit)`, `host.printable(text)` | available CPUs or permanent pin; head/tail clip at line/UTF-8 bounds; strips control chars (except tab/newline) and bidi marks |
| `host.log(text)`, `host.input(prompt)`, `host.sleep(secs)`, `host.env(name)`, `host.wall_time()` | stderr line; stdin line (`nil` on EOF); sleep; env lookup; epoch `seconds, nanoseconds` |
| Scalar fields on `host` | `cwd`, `provider`, `model`, `effort`, `sandboxed`, `quiet`, `tty`, `interactive`, `model_explicit`, `default_loop`, plus nullable `chat_priority`, `chat_profile`, `copies`, `workflow`, `resume` |
| Read-only tables on `host` | `args` (array), `endpoints`, `extensions`, `skills`, `initializers` |
| `json.encode(val, {indent?}?)`, `json.decode(text, keep_nulls?)`, `json.array(t)`, `json.null` | sorted keys (`indent` 0..16); `json.array(t)` forces array encoding; `json.decode` drops null object fields unless `keep_nulls = true` (which yields `json.null`) |

## Invariants

- **Stops propagate**: Ctrl-C (`"interrupted"`) and SIGTERM/SIGHUP (`"terminated"`) re-raise across `pcall` until the outermost `host.try` or `host.timed` returns.
- **Deadlines reach blocking I/O**: inside `host.timed`, `post`, `sh`, `sleep`, and FIFO/device `read`/`write` cancel when the limit passes.
- **Strict options**: every primitive raises on an unrecognized option name.
- **Views**: model code and extensions access `host` and `json` through frozen read-only views; `.hx/loop.luau` and `--run` scripts access the real `host`.
