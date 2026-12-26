---
name: context
description: Manage long conversations with ctx to save tokens and keep prompt prefix cache hits high.
---
# Context management

Call `ctx.list()` to inspect completed turns and tool results by permanent id and byte size, and
`ctx.stats()` to see estimated tokens, budget headroom and prefix reuse. Edits stage during a `lua`
call and commit when the call succeeds; any edit must be strictly shorter than what it replaces.

## Cache-aware editing

Prompt caches match from the start of the conversation forward, so earlier edits invalidate more cached
tokens than later ones:

- Prune bulky tool outputs near the tail immediately with `ctx.replace(result_id, summary)`. Keeping
  the paired call and reasoning untouched avoids re-prefilling earlier turns; combine `ctx.replace(...)`
  with your next action in the same `lua` call rather than spending a separate turn on pruning alone.
- Leave older settled turns alone while well below the budget. When approaching the limit, batch older
  settled spans in one `ctx.collapse(from_turn_id, to_turn_id, summary)` rather than making repeated
  small edits near turn 1.
- Never over-compress facts you still need; re-reading files or re-running commands costs more than the
  bytes saved.

## What every summary must preserve

- Exact file paths, symbol names, error messages, command lines and verified numbers.
- Dead ends and rejected approaches with why they failed, marked do not retry.
- What is verified versus what remains unverified, and the user's exact constraints or corrections.
- Any Luau globals or spill file paths in `$TMPDIR` that hold full data offloaded from context.
