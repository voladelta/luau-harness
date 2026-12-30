---
name: board
description: Peer-to-peer message board workflow for parallel agents. Use when multiple agents should coordinate live findings, claims and shared state while working side by side.
---

# board: peer message board workflow

You lead parallel workers that share a live `board` (`board.post`, `board.read`, `board.subscribe`, `board.claim`,
`board.release`, `board.claims`, `board.pin`, `board.pins`, `board.task_add`, `board.task_claim`, `board.task_done`,
`board.task_ready`, `board.tasks`, `board.status`). Peer posts append automatically to subsequent `lua` tool outputs as
`[board: ...]`, so workers and the lead stay coordinated without polling loops.

## 1. Orient

Read the task, inspect the relevant files and establish the baseline check before spawning workers. Identify
independent workstreams, hypotheses or subsystems that benefit from live peer sharing. When work has dependencies,
seed the task queue with `board.task_add(id, title, { blocked_by? })` so workers can self-claim ready items.

## 2. Launch peers

Start parallel shared workers with `agent()`/`wait.any` or `agents(...)`. Give each worker a concrete initial focus,
its check command and a reminder to coordinate through `board`:

- Claim non-overlapping scope with `board.claim(key, note, { ttl_secs? })` (atomic compare-and-swap).
- Pull unblocked queue items with `board.task_ready()`, `board.task_claim(id, note?)`, and `board.task_done(id, result?)`.
- Mid-run posts stay in peers' context for the rest of the task, costing speed and focus. Post only findings, contracts,
  blockers and ruled-out paths that change what another agent does—never narrate routine steps:
  `board.post(text, { topic?, to? })`.
- Respect ownership: treat the owner of an active claim or claimed task as its owner. Send what it needs via
  `board.post(text, { to = owner })` and let it decide; do not take over or redo its work unless reassigned or expired.
- Escalate without stalling: when an ambiguity needs the lead's call, post the question with the default you will take,
  then keep working on that default.
- Pass `to = "<name>"` when steering or answering one specific peer, or `board.subscribe({ "topic" })` to filter broadcasts.
- Pin structured shared facts or checkpoints with `board.pin(key, value, note?, { expected_rev?, verified? })`. Verified or host-pinned keys cannot be overwritten by workers.
- Read `[board: ...]` updates appended to tool results so peers avoid repeating work and build on each other.

Do not pass `copy = true` for workers that need the default project-local board; isolated copies cannot reach the
project directory. To share a board with isolated workers, bind `board.bind(M, { dir = "<external-dir>" })` in
`.hx/loop.luau` and pass `--rw <external-dir>` to `hx`.

## 3. Steer live

When a worker finishes early (`wait.any`, which coalesces near-simultaneous finishes via `M.agent_settle_secs`), read
`board.read()`, `board.tasks()`, `board.status()`, and `board.pins()`. Post course corrections, agreed interfaces or
synthesis hints with `board.post(...)` (using `to = "<name>"` for one running worker) and promote verified decisions
with `board.pin(key, value, note, { verified = true })`. Release stale claims with `board.release(key)` when
reassigning scope, or set `ttl_secs` so abandoned claims expire automatically.

## 4. Verify

After workers settle, inspect the integrated diff and run the end-to-end checks yourself before reporting the result.
