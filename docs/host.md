# Host primitives

Everything Luau can do to the machine:

| Primitive | Returns |
|---|---|
| `host.post(endpoint, body, {timeout=600, model?, boundary?})` | `status, text`, or `nil, error`: a POST to one of the endpoints hx was started with, with that endpoint's key, which Luau never sees; `text` may be up to 256 MiB. A third value is the seconds a `Retry-After` header asked for, when the reply had one. The endpoints are `session`, the selected [provider](providers.md) endpoint (Vertex accepts an optional `model` in the options table); `exa` and `contents`, Exa's search and contents (`HX_EXA_URL` and `HX_EXA_CONTENTS_URL`, with `EXA_API_KEY`); the [DeepSeek tools](extensions.md#deepseek-tools) when keyed, and each `NAME` the user gave with `--endpoint NAME=URL`, with the key in `NAME_API_KEY` as a Bearer token. No other name is taken, and no URL: an endpoint is the user's to add, not the model's. `body` is a string sent as JSON by default. With `options.boundary` (1–70 ASCII letters, digits, underscores or hyphens), supply a complete multipart/form-data body using that boundary. An endpoint whose key hx was started without returns `nil, error` |
| `host.sh(command, {timeout=120, input=, cwd=, env=, read=, write=, inert=, hangup=, split=, network=})` | `{out, err, code, signal, timed_out, seconds, omitted, err_omitted}`; `seconds` runs from the fork to the exit. `command` is a bash command, or a list of a program and its arguments, which are quoted for bash so that each reaches the program as it is; a number in the list is taken as its text. `input` is text written to the command's stdin, which is otherwise `/dev/null`; a command that stops reading it early is not an error. `cwd` is the directory the command runs in, and one that is missing or not a directory raises. `env` is a table of variables to set for the command, by name: a value is text or a number, and `false` takes the variable away; the rest of hx's environment stays. `out` is stdout and stderr together, all of it up to 16 MiB, and a larger output belongs in a file that `host.read` reads; past that the middle is cut, as `host.clip` cuts, a line in its place says how many bytes are gone, and `omitted` is that number. With `split = true`, `out` is stdout alone and `err` is stderr, each cut on its own (`err_omitted` counts what `err` lost): the form for a command whose stdout is data to parse and whose stderr may warn. The two then come through separate pipes, so nothing says which line was written first; without `split` there is no `err`. Given `read` or `write`, lists of paths, the command runs behind a narrower wall: the system directories and those paths, inside the wall already in force, and whatever it starts is killed when it ends. `inert`, a list of paths too, narrows it further: no file under one of them runs as a program, nor under a `read` or `write` path or a system directory that holds one, though all of them are read and written as before. With `network = false`, the child denies non-`AF_UNIX` `socket` and `socketpair` calls (`EACCES`) and `io_uring_setup` (`ENOSYS`). With `hangup = true`, the command ends, or does not start, once stdin's writer has hung up, and `host.sh` raises `"hung up"` |
| `host.spawn(fn, ...)` | an id, counting from 1: forks hx. The child is the process as it is, VM and wall and all, and runs `fn(...)` while the parent goes on. What it changes in the VM is its own: only files, and the string `fn` returns, reach the parent. The child is under no time limit of the parent's (its own `host.timed` works), reads no stdin and cannot spawn. A stop ends it, and so does the parent's exit; what its commands left running is killed when `fn` ends. At most 64 children run or wait to be waited for. `host.spawn({ cwd = DIR, inherit_grants = BOOL }, fn, ...)` runs the child in `DIR`, a directory outside the project, where `host.cwd` is `DIR`, behind a narrower wall that keeps the whole project out of its reach: it writes `DIR`, a `$TMPDIR` of its own inside the parent's, and the `--rw` paths, and reads the system directories and the `--ro` paths, less any of them inside the project, around the project where one holds it, and any entry beside it that is a link to the project or to a directory that holds it. `host.spawn({ read_only = true, inherit_grants? }, fn, ...)` keeps the child in the project with `project` read-only and a writable `$TMPDIR` of its own; `host.spawn({ write = { PATH, ... }, inherit_grants? }, fn, ...)` mounts `project` read-only and grants write access only to the listed existing project subpaths (rejecting `.git`). `cwd`, `read_only` and `write` are mutually exclusive; `inherit_grants` defaults to `true` (`false` drops extra `--ro`/`--rw` grants and requires a narrowing mode); `read_only`, `write` and `inherit_grants = false` require the sandbox |
| `host.read(path, {beneath=true, max_bytes=limit})` | reads a regular file under the current working directory with Linux `openat2`. Refuses absolute paths, symlinks in any component and traversal outside that directory. `max_bytes` is an optional integer from 0 to 64 MiB |
| `host.read(path)` | the contents, or `nil, error`. A FIFO or a device is read without blocking: waiting for a writer, or for more, ends with the `host.timed` limit in force (`nil, "PATH: timed out"`) or a stop |
| `host.wait(seconds?, ids?)` | `id, ok, text` for the first child that has ended, in the order they were spawned: `ok` is whether `fn` returned, `text` what it returned (a string, or nothing for `""`) or the error it raised. A result over 256 MiB returns `false` with a size error. A child that was killed is `false` and says so. When none has ended it waits, for at most `seconds` and until 2 seconds before the `host.timed` limit in force, and then, or when there is no child, returns `nil, running`: how many are still at work. With a table `ids`, only children with a non-nil entry at `ids[id]` count or return. Use this when mixing raw children with agents |
| `host.stop(id)` | asks the child `id` to stop, with SIGTERM, and returns whether it was still there to ask. Its next host call raises `"terminated"`, what it started is killed, and `host.wait` returns it as `false, "terminated"` unless `fn` caught the error and returned |
| `host.cpus(list?)` | with no list, the CPUs this process may run on, as numbers. With a list of some of them, it pins the process, its threads and everything it starts to those for good: a later call raises, and a program it runs that asks for other CPUs (`sched_setaffinity`, as `taskset` and thread pinning do) is told yes and stays where it is |
| `host.write(path, data, {create_only?, expected_revision?}?)` | `true`, or `nil, error`; creates parent directories. A regular file is replaced by renaming a new one over it, so a failed write leaves the old content (a killed one can leave the new file beside it); the mode stays and a link stays a link, but owner, extended attributes and ACLs are not carried over. A device, a FIFO, a file with other hard links, a dangling link, or a file in a directory that refuses a new file is written in place; waiting for a FIFO's reader, or for room, ends as `host.read`'s waits do. Passing `create_only = true` or `expected_revision = rev` serializes the check and atomic replace across processes with `flock` on the parent directory |
| `host.list(dir)` | sorted names, directories ending in `/`, or `nil, error` |
| `host.walk(dir, {glob=, depth=})` | every entry under `dir`, as sorted paths relative to it, directories ending in `/`, or `nil, error`. A `.git` directory is left out, links are not followed, and `.gitignore` is not read (`rg --files` honours it). `depth` 1 is `dir`'s own entries. A `glob` with a `/` is matched against the whole path, where `*` and `?` stay inside a directory and `**` is any number of them, more than none at the end; one without a `/` is matched against the name, at any depth. A directory below `dir` that cannot be read is an error that names it, and so is more than 100,000 entries |
| `host.stat(path)` | `{type, size, mtime, mode, target, revision}`, or `nil, error`: `type` is `"file"`, `"dir"`, `"link"`, `"fifo"`, `"socket"` or `"device"`, of the path itself, as a link is not followed; `mtime` is in seconds since the epoch; `mode` is the permission bits as octal text, `"644"`; `target` is where a link points; `revision` is an opaque string identifying the file and its current size, modification and change timestamps |
| `host.clip(text, limit)` | `text` when it is at most `limit` bytes; otherwise `head, tail`, at most `limit // 2` bytes from each end. Each is cut at a line when that keeps more than half of it, and otherwise never inside a UTF-8 character; `host.sh` cuts a long output the same way |
| `host.load(source, name, env)` | a function, or `nil, error` |
| `host.try(fn, ...)` | `true, ...`, or `false, error`: a `pcall` that is also where a stop ends |
| `host.timed(seconds, fn, ...)` | as `host.try`; the error is `"timeout"` when the limit passed |
| `host.input(prompt)` | a line from stdin, or `nil` at the end |
| `host.log(text)`, `host.sleep(seconds)`, `host.env(name)` | |
| `host.wall_time()` | whole seconds since the Unix epoch, then the nanoseconds within that second |
| `host.printable(text)` | `text` without what could steer a terminal: control characters other than tab and newline, and the Unicode marks that reorder text |
| `host.args`, `host.cwd`, `host.interactive`, `host.sandboxed`, `host.default_loop` | |
| `host.quiet` | `true` with `--quiet`: leave out progress lines |
| `host.provider` | [provider name](providers.md) selected at startup |
| `host.chat_priority` | Requested ChatGPT priority (`normal` or `fast`), or `nil` for other providers |
| `host.chat_profile` | ChatGPT profile label and public registration ID used to check resume compatibility, or `nil` |
| `host.model` | model after alias expansion, before workflow defaults |
| `host.model_explicit` | whether CLI or config selected the model |
| `host.initializers` | built-in workflow initializer sources by skill name |
| `host.effort` | the session's thinking level, after `--effort` (`high` by default) |
| `host.tty` | `true` when stdout is a terminal |
| `host.endpoints` | by endpoint name, `true` when `host.post` can reach it: hx has its key, or it needs none |
| `host.copies` | a directory of this session's own for copies of the project, on disk, which the wall lets it write and which goes when `hx` ends |
| `host.workflow` | the selected workflow name, or `nil` |
| `host.resume` | the conversation `--resume` named, otherwise `nil` |
| `host.extensions` | the built-in extensions' sources, by name |
| `host.skills` | the built-in skills' `SKILL.md` texts, by name |
| `json.encode(value, {indent=})`, `json.decode(text, keep_nulls?)`, `json.array(t)`, `json.null` | Pass true to preserve null object fields as `json.null` during replay. |

Two rules hold across all of them:

- **A stop cannot be swallowed.** Ctrl-C raises `"interrupted"` from whichever call it cut short, and again at
  every later step of Luau code and every blocking call, until the outermost `host.try` or `host.timed` returns
  `false, "interrupted"`. That is the only place a stop ends, so a plain `pcall` cannot make it go away: outside
  any `host.try` it ends the run. SIGTERM and SIGHUP raise `"terminated"` the same way.
- **A time limit reaches blocking calls.** Inside `host.timed`, `post`, `sh` and `sleep` give up when the limit
  passes, and so do `read` and `write` waiting on a FIFO or a device; limits nest. `wait` returns two
  seconds before the deadline.

An options table is checked by name: a primitive raises on an option it does not take, so a misspelled one is not
ignored.

`json.encode` writes object keys in sorted order, so equal values always produce the same bytes. With `indent`,
from 0 to 16 spaces, it writes one member per line, as Python's `json.dumps(value, indent=N, sort_keys=True)` does.
The encoder's output buffer and key-sorting storage count toward the [VM memory ceiling](wall.md)
alongside the input and returned string. If they do not fit, `json.encode` raises a memory error.
