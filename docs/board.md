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
| `board.claim(key, note?, {force?, ttl_secs?})` | `{ok, key, owner, note?, replaced?, ttl_secs?}`; conflicts return `{ok = false, owner, note?}` unless `force = true` or expired |
| `board.release(key, {force?})` | `{ok, key, reason?}`; owner, lead or `force = true` writes a tombstone without shell `rm` |
| `board.claims()` | `{[key] = {owner, note?, ts_sec, age_secs, ttl_secs?}}` for active (unexpired) claims |
| `board.pin(key, value, note?)` | `{key, author, bytes}` after atomically writing a JSON value |
| `board.pins(key?)` | one `{key, value, author, note?, ts_sec}` entry (or `nil`), or a table of all pins when `key` is omitted |
| `board.status()` | `{dir, me, messages, unseen, my_posts, posts_per_agent_max, messages_max, authors, claims, pinned_keys}` |
| `board.dir` | absolute path to the bound session directory |

Keys and topics must be 1–64 bytes containing only `[A-Za-z0-9._-]` with no `.`, `..` or `..`
substring. `reply_to` and `since` accept up to 128 bytes with the same character rules.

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
| `claim_ttl_secs` | unset | `86400` | Optional default TTL in seconds before an unrenewed claim expires |
| `nudge_after_calls` | `6` | `1000` | Tool calls before reminding a silent worker to post (`0` disables) |
| `nudge_every_calls` | `6` | `1000` | Repeat interval for silent-worker reminders until first post |
| `auto_inject` | `true` | — | Append unseen peer messages after `lua` tool results |

When unseen peer messages exceed `inject_bytes_max`, auto-injection keeps the newest messages
that fit and states how many older entries were omitted with a hint to call `board.read()`. If
the newest single message exceeds the cap, it is clipped so it still arrives. Silent-worker
reminders apply only to workers (`M.agent_identity() ~= nil`) and stop permanently after the
worker's first post.

## Storage, identity and performance

- Default sessions live under `.hx/board/s-<sec>-<nsec>-<seq>/{msgs,claims,pins}`. Directories
  are created lazily on the first write, along with `.hx/board/.gitignore` containing `*`.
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
