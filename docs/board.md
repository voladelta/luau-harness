# Board

`hx --workflow board TASK` binds a domain-agnostic peer message board (`board`) for parallel
shared workers. Workers exchange short findings, claim non-overlapping scope and pin structured
shared values while working side by side, without polling loops or shell calls.

## Why a board

Isolated parallel workers return one summary at the end, so a discovery or dead end found early
cannot redirect peers that are still running. Reading a shared file by polling wastes tool calls
and risks clobbering concurrent updates.

`board` writes one immutable JSON file per message using `host.write`'s atomic temp-file and
rename path. On every `lua` tool call return, each participant checks the message directory with
a single `host.stat` call; quiet turns incur zero directory listings and zero file reads, while
new peer posts append automatically as a bounded `[board: ...]` digest.

## Lead and worker API

Selecting `--workflow board` loads the workflow instructions, appends a concise board section to
`M.agent_prompt` and registers `board` in `M.functions` for both the lead and workers (leaving any
custom project binding in place).

Scripts and project loops can also bind it directly:

```lua
local loop = assert(host.load(host.default_loop, "=loop"))()
local board = assert(host.load(host.extensions._board, "=hx/ext/_board"))().bind(loop, {
    messages_max = 500,
    nudge_after_calls = 6,
})
```

### Functions

| Call | Returns |
|---|---|
| `board.post(text, {topic?, reply_to?, to?})` | `{id, author, to?, topic?, reply_to?, bytes}` after writing one atomic message file; `to` targets one peer for auto-injection |
| `board.read({since?, topic?, author?, to?, limit?, unread_only?, mark_seen?})` | matching messages in chronological order; omits `to` to inspect all broadcasts and targeted notes |
| `board.subscribe({topic, ...}?)` | active topic list (or `nil` for all); filters broadcast auto-injection while targeted `to` notes always arrive |
| `board.claim(key, note?, {force?, ttl_secs?})` | `{ok, key, owner, note?, replaced?, ttl_secs?}` using `host.write` conditional CAS (`flock` on parent directory) |
| `board.release(key, {force?})` | `{ok, key, reason?}`; owner, lead or `force = true` writes a tombstone via CAS without shell `rm` |
| `board.claims()` | `{[key] = {owner, note?, ts_sec, age_secs, ttl_secs?}}` for active (unexpired) claims |
| `board.pin(key, value, note?, {expected_rev?, verified?})` | `{key, author, bytes, provenance, verified, revision?}`; workers cannot overwrite `trusted_keys`, `verified`, or `host` pins |
| `board.pins(key?)` | one `{key, value, author, note?, ts_sec, provenance, verified, revision?}` entry (or `nil`), or a map of all pins |
| `board.task_add(id, title, {blocked_by?, topic?, note?, ttl_secs?})` | `{ok, id, status}` (`create_only` atomic task creation) |
| `board.task_claim(id, note?, {force?, ttl_secs?})` | `{ok, id, status, owner?, replaced?, ttl_secs?}` or failure (`not_found`, `already_done`, `blocked`, `claimed`) |
| `board.task_done(id, result?, {force?})` | `{ok, id, status}` or `{ok = false, reason}` |
| `board.task_ready()` | unblocked `pending` (or expired-claim) tasks sorted by ID |
| `board.tasks(status?)` | all tasks or filtered by `"pending"`, `"claimed"`, `"done"`, with `blocked_by_open` and `age_secs` |
| `board.status()` | `{dir, me, messages, unseen, my_posts, posts_per_agent_max, messages_max, authors, claims, pinned_keys, tasks}` |
| `board.dir` | absolute path to the bound session directory |

Host scripts that call `board.bind(M, opts?)` also receive two host-only helpers (not exposed
inside the model's `board` table):

- `pin_host(key, value, note?, {expected_rev?, verified?})`: writes `provenance = "host"` pins
  (`verified = true` by default).
- `usage()`: sums persisted per-actor request and token totals under `usage/` into
  `{requests, lead_requests, input, cached, output, thought}`.

Keys and topics must be 1–64 bytes containing only `[A-Za-z0-9._-]` with no `.`, `..` or `..`
substring. `reply_to` and `since` accept up to 128 bytes with the same character rules.

Every options table raises on a name it does not take.

## Options and limits

Pass an optional table to `board.bind(M, options?)`:

| Option | Default | Max | Meaning |
|---|---|---|---|
| `dir` | `.hx/board` | — | Base board directory (resolved from `host.cwd` at bind time) |
| `fresh` | `true` (`false` when `dir` is set) | — | Create a fresh `s-<sec>-<nsec>-<seq>` session directory |
| `messages_max` | `500` | `5000` | Maximum total messages in the session directory |
| `message_bytes_max` | `4096` | `32768` | Maximum byte length of a single message |
| `posts_per_agent_max` | `40` | `1000` | Maximum posts per agent run |
| `inject_bytes_max` | `4096` | `32768` | Maximum byte size of an auto-injected `[board: ...]` digest |
| `pin_bytes_max` | `8192` | `65536` | Maximum encoded byte size of a single pinned value |
| `tasks_max` | `100` | `500` | Maximum tasks in the session queue |
| `claim_ttl_secs` | unset | `86400` | Optional default TTL in seconds before an unrenewed claim expires |
| `trusted_keys` | `{}` | — | Pin keys restricted to `lead` and `pin_host` |
| `persist_cursor` | `false` | — | Save seen filenames under `cursors/` for resume across processes |
| `nudge_after_calls` | `6` | `1000` | Tool calls before reminding a silent worker to post (`0` disables) |
| `nudge_every_calls` | `6` | `1000` | Repeat interval for silent-worker reminders until first post |
| `auto_inject` | `true` | — | Append unseen peer messages after `lua` tool results |
| `track_usage` | `true` | — | Wrap `M.request` to persist per-actor token/request totals under `usage/` for `handle.usage()` |

When unseen peer messages exceed `inject_bytes_max`, auto-injection keeps the newest messages
that fit and states how many older entries were omitted with a hint to call `board.read()`. If
the newest single message exceeds the cap, it is clipped so it still arrives. Silent-worker
reminders apply only to workers (`M.agent_identity() ~= nil`) and stop permanently after the
worker's first post.

## Storage, identity and performance

- Default sessions live under `.hx/board/s-<sec>-<nsec>-<seq>/{msgs,claims,pins,tasks,cursors,usage}`. Directories
  are created lazily on the first write, along with `.hx/board/.gitignore` containing `*`.
- Conditional writes (`host.write(path, data, {create_only?, expected_revision?})`) lock the parent
  directory fd with `flock` across forked processes, re-stat inside the lock, and replace atomically
  via temp-file + `rename` so readers remain lock-free.
- Under `--workflow board`, `M.agent_settle_secs` defaults to `1.5`, so `wait.any` briefly coalesces
  near-simultaneous worker completions into one lead turn.
- Message filenames are `%012d-%09d-<author>-<run>-<seq>.json`, avoiding cross-process collisions
  and relying on `M.agent_identity()` for exact author and run tracking.
- Each participant tracks seen filenames in a set rather than a single high-watermark ID, so
  messages finishing rename slightly out of order are still delivered without duplicates or
  self-echo. Auto-injection delivers only broadcasts (`to == nil`) and messages addressed to that
  agent (`to == author`). `board.post` marks only its own file seen.
- Auto-injected message bodies indent continuation lines and escape literal `[board` sequences so
  peer-authored text cannot spoof `[board: ...]` or `[board nudge]` headers.
- Quiet turns perform one `host.stat(msgs_dir)` check. Because two writes can share the same
  coarse filesystem timestamp, the revision cache activates only after `scan_time - st.mtime > 2.0`
  seconds. Corrupt JSON files and hidden temporary files (`.NAME.hx-XXXXXX`) are ignored.
- All board operations use pure `host.*` file primitives and never invoke `host.sh`.

## Isolated workers

Workers created with `copy = true` or `workspace` run behind a narrower Landlock wall that blocks
access to the project directory. On a project-local board, auto-injection is a quiet no-op for
isolated workers and explicit `board.*` calls fail with an error explaining the restriction.

To share a board across isolated workers, bind it outside the project directory in `.hx/loop.luau`
and grant write access explicitly:

```lua
local board = assert(host.load(host.extensions._board, "=hx/ext/_board"))()
board.bind(M, { dir = "/path/to/shared-board" })
```

```
hx --rw /path/to/shared-board --workflow board "..."
```
