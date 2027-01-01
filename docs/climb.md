# Climb

`hx --workflow climb TASK` runs an automated hill-climbing harness over any repository with an
objective numeric evaluator. It enforces clean-artifact amnesia across resets, host-isolated
evaluation against an immutable repository snapshot, stateless numeric stretch targets and a
qualitative Two-Gate plateau referee.

## Why a harness

Long single-agent sessions tend to discover structural ideas early and then lock into local
parameter or seed sweeps around a frozen architecture. Carrying prose summaries, experiment
ledgers, git history or leftover tuning scripts across resets preserves that lock-in.

`climb` resets each worker leg back to a clean copy of the repository containing only the
verified best submission files (`keep`), while keeping host state, the evaluator command and
referee logs outside the worker's Landlock wall.

## Lead API

Selecting `--workflow climb` loads the workflow instructions and adds the `climb` table to the
lead's `lua` environment. Scripts can also bind it directly with `hx --run`:

```lua
local loop = assert(host.load(host.default_loop, "=loop"))()
local climb = assert(host.load(host.extensions._climb, "=hx/ext/_climb"))().bind(loop, {
	on_overlay = function(dest_root, keep, purpose) end,
})
```

`climb.bind(loop, opts?)` accepts an optional `{ on_overlay = fn }` hook called after `keep` files
are copied to `dest_root` with `purpose` in `"stage" | "checkpoint" | "seed" | "apply"` (useful for
domain-specific normalization or comment stripping on `"seed"` / `"checkpoint"` without patching
`_climb`).

### `climb.init(options)`

Snapshots the clean working tree into `.hx/climb/base/` (stripping `.git`, `.hx`, `.claude`,
`.agents`, `.nanoclimb`, `.nanocode`, `nohup.out` and `state_dir`), runs `eval` on `base/` in a
throwaway checkout to establish `baseline_score`, seeds `.hx/climb/best/` and writes `plan.json`
and `state.json`.

| Field | Required | Default | Description |
|---|---|---|---|
| `keep` | yes | — | Relative submission file path or list of paths preserved across resets |
| `eval` | yes | — | Read-only evaluator command exiting 0 and printing a finite score |
| `direction` | yes | — | `"minimize"` (`"min"`) or `"maximize"` (`"max"`) |
| `goal` | no | derived | Concise one-sentence optimization objective |
| `unit` | no | `""` | Metric unit label for prompts and logs |
| `hint_first_leg` | no | `false` | Issue a stretch target on leg 1 (set `true` for pre-optimized seeds) |
| `targets` | no | `{}` | Optional strictly monotonic milestone overrides |
| `min_score` / `max_score` | no | `±1e100` | Optional valid score bounds; out-of-range evaluations are rejected and stretch targets are clamped |
| `eval_timeout_secs` | no | `180` | Per-evaluation timeout in seconds |
| `eval_network` | no | `M.shell_network` | Allow or block network sockets inside evaluator commands |
| `eval_env` | no | unset | Extra environment variables for evaluator commands (reserved `CLIMB_VERIFY`, `GIT_CEILING_DIRECTORIES`, `TMPDIR`, `TMP`, `TEMP` cannot be overridden) |
| `worker_prompt_suffix` | no | unset | Optional domain guidance appended to every worker leg prompt |
| `referee_prompt_suffix` | no | unset | Optional domain lock-in guidance appended to every plateau referee prompt |
| `state_dir` | no | `".hx/climb"` | Host state directory, always excluded from worker copies |

Accepted evaluator score formats (last matching line in stdout): `SCORE: <num>`,
`CLIMB_SCORE=<num>`, `NANOCLIMB_SCORE=<num>`, JSON `{"score": <num>}` or a trailing bare
number.

### `climb.run(options?)`

`climb.init` and `climb.run` raise on an option they do not take.

Runs single-agent relays (`workers = 1`) or asynchronous parallel swarms (`workers > 1`).

| Field | Default | Description |
|---|---|---|
| `workers` | `1` | Parallel worker slots (`1..16`) |
| `swarm_mode` | `"greedy"` | `"greedy"` (shared global best + mid-leg promotion) or `"isolated"` (independent lineages) |
| `models` | session / `M.agent_model` | Model ID or list of model IDs rotated round-robin across legs |
| `effort` | `M.effort` | Thinking effort for worker legs |
| `referee_model` | leg model | Model ID for stateless referee and stretch-target calls |
| `referee_effort` | `"medium"` | Thinking effort for stateless referee and stretch-target calls |
| `max_legs` | `5 * workers` (when no total cap) | Cap on total legs launched |
| `max_requests` / `leg_max_requests` | unset / `160` | Total and per-leg model request caps |
| `max_output_tokens` / `leg_max_output_tokens` | unset | Total and per-leg output (including reasoning) token caps |
| `max_seconds` / `leg_max_seconds` | unset / `3600` | Total and per-leg wall-clock caps |
| `budget_usd` / `leg_budget_usd` / `rates` | unset | Optional dollar caps using per-1M token `{input, cached?, output}` rates |
| `referee` | `true` | Enable the live Two-Gate qualitative plateau referee and early-exit guard |
| `plateau_threshold` | `80` | Minimum `plateau_score` (`0..100`) required with `"RESET"` |
| `referee_wall_secs` | `720` | Max quiet wall-clock seconds between referee checks (`0` disables) |
| `min_calls_before_referee` | `8` | Minimum worker tool steps before referee checks can fire |
| `context_window` | model default | Context window size used for +5% check cadence, +10% stall headroom, and raising worker `M.compact_at` |
| `seed_dirs` | `{}` | Optional external checkpoint directories verified against `base/` before launch |
| `eval_network` | plan / `M.shell_network` | Override evaluator network access for this run |
| `eval_env` | plan / unset | Extra environment variables merged over plan `eval_env` for evaluator commands |
| `worker_prompt_suffix` | plan / unset | Override or clear (`""`) the plan's worker prompt suffix for this run |
| `referee_prompt_suffix` | plan / unset | Override or clear (`""`) the plan's referee prompt suffix for this run |
| `max_concurrent_evals` | unlimited | Cap concurrently running host evaluations using a FIFO queue |
| `apply` | `true` | Copy winning `best/` `keep` files back into the repository working tree |

Editing total caps in `<state_dir>/plan.json` takes effect at the next leg acquisition and pool
check without restarting the run.

### `climb.eval(target?, state_dir?)` and `climb.status(state_dir?)`

`climb.eval` re-verifies `"best"` (default), `"workspace"`, or a candidate file or directory
against clean `base/`. `climb.status` returns the current incumbent, baseline, stall count,
cumulative usage, per-island bests and completed leg count.

## Worker isolation and mechanics

- **Clean worker copy**: each leg runs inside `<host.copies>/climb-leg-XXXX/work`, confined by
  Landlock to that directory and a disposable `$TMPDIR`. Lead-only functions (`agents`, `agent`,
  `wait`, `climb`) are removed.
- **Host-isolated evaluation**: workers call `climb_eval(path?)` in Luau. The host evaluates
  only `keep` files overlaid onto immutable `base/` in a throwaway tree, checkpoints any leg
  best outside the worker's wall, and promotes global breakthroughs mid-leg in `"greedy"` mode.
- **Diversified stretch targets**: leg 1 starts unhinted unless `hint_first_leg` is true. Later
  legs receive a stateless numeric-only target with zero algorithmic prose. Parallel greedy
  workers rotate across `medium` (~4–6%), `bold` (~8–12%) and `tight` (~1.5–3%) tiers, stepping
  down toward `tight` after consecutive stalled waves; serial and isolated runs stay on
  `medium` and step down to `tight`.
- **Two-Gate referee and stall headroom**: triggered every +5% of `context_window` (re-anchored
  across compaction) or `referee_wall_secs` of quiet wall-clock time, plus on premature worker
  turn exits. Resets fire only when both gates hold (`decision == "RESET"` and
  `plateau_score >= plateau_threshold`). Consecutive stalled waves add +10% mechanical context
  headroom (0% to 40%) before referee checks begin while keeping the score threshold fixed.
