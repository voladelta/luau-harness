---
name: climb
description: Clean-reset relay and parallel swarm hill-climbing workflow for any repo with an objective numeric evaluator. Use when optimizing a measurable metric iteratively.
---
# climb: clean-reset relay and swarm optimization

You lead an automated hill-climbing run over a repository with an objective numeric metric.
Do not hand-edit or tune the target code yourself in long continuous loops; use the `climb` harness so every worker leg starts from clean verified code with zero leftover scratch files, prose notes, or tuning scripts.

## 1. Identify the contract

Inspect the repository and the user's request before changing anything. Establish:

- `goal`: a concise one-sentence objective.
- `keep`: the minimal relative file path(s) that form a standalone submission. Everything else in a worker's copy is wiped on reset.
- `eval`: the repository's real, unmodified ground-truth test or benchmark command that exits 0 on valid candidates and prints a finite numeric score (`SCORE: <num>`, `CLIMB_SCORE=<num>`, `{"score": <num>}`, or a trailing number). Never invent a proxy metric, subsampled seed set, or weakened validator; if the existing command prints a number inside noisy output, wrap it in a minimal read-only command that preserves its exit code and emits `SCORE: <num>`. Prefer running untrusted submission code in a subprocess rather than importing it into the judge's Python process.
- `direction`, `unit`, and optional `min_score`/`max_score`: `"minimize"` or `"maximize"`, the metric label (for example `"cycles"`, `"ms"`, `"sharpe"`), and physical/mathematical score bounds (for example `min_score = 0` for cycle counts) so impossible or reward-hacked scores are rejected before promotion.
- `hint_first_leg`: `false` when starting from an unoptimized starter template so leg 1 explores freely, or `true` when starting from an already-optimized checkpoint.
- `workers`, `swarm_mode`, and budget: use `workers = 1` for a serial clean-reset relay or `workers > 1` (default `swarm_mode = "greedy"`) for an asynchronous global-best swarm with diversified `tight`/`medium`/`bold` numeric stretch targets. Set explicit caps (`max_legs`, `max_requests`, `max_output_tokens`, `max_seconds`, or `budget_usd` with `rates`).

If the repo has no verifiable evaluator or the user's request leaves the metric or target files genuinely ambiguous, state the gap before running.

## 2. Initialize once

Call `climb.init(...)` to snapshot the clean repository into `.hx/climb/base/`, run the evaluator on the baseline in a throwaway copy, and seed `.hx/climb/best/`:

```lua
return climb.init({
	goal = "Minimize VLIW clock cycles in schedule.py",
	keep = { "schedule.py" },
	eval = "python3 eval.py",
	direction = "minimize",
	unit = "cycles",
	hint_first_leg = false,
})
```

If `.hx/climb/plan.json` already exists and the user asked to continue a prior run, check `climb.status()` instead of re-initializing.

## 3. Run the relay or swarm

Start the harness with `climb.run(...)`:

```lua
return climb.run({
	workers = 4,
	swarm_mode = "greedy",
	max_legs = 12,
	leg_max_requests = 80,
	leg_max_seconds = 1800,
	referee = true,
	plateau_threshold = 80,
	apply = true,
})
```

While `climb.run` executes, the harness enforces:

- clean-artifact amnesia (each leg receives only `base/` + current `best/` `keep` files, with zero `.git`, `.hx`, ledgers, or prior sweep scripts);
- host-isolated evaluation via `climb_eval()` against clean `base/` with mid-leg global promotion in greedy mode;
- stateless numeric-only stretch targets (zero algorithmic prose);
- a qualitative Two-Gate plateau referee that resets locked-in legs and adds mechanical context headroom after stalled waves.

## 4. Verify and report

After `climb.run` returns:

1. Re-verify the winning submission cleanly with `climb.eval("best")` (and `climb.eval("workspace")` when `apply = true`).
2. Inspect `git status` and `git diff` to confirm only the intended `keep` files changed, no scratch files or weakened tests remain, and the winning diff contains genuine improvements rather than evaluator gaming or reward hacks.
3. If the task includes a separate out-of-sample or holdout check outside `eval`, run it now and report both the climb metric and the holdout result.
4. Report concisely: baseline vs final verified score, legs completed, total usage, key architectural changes in the winning diff, and any caveats.
