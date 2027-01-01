# Swarm workflows

`lua/ext/_swarm.luau` runs predefined single-agent or multi-agent workflows driven by a
deterministic Luau `PostOffice` loop instead of a lead LLM. Roles stay dormant at zero token cost
until messaged, write boundaries are enforced by Landlock via `host.spawn`, and every run is
persisted under `.hx/swarm/<run-id>/` so finished runs can be resumed with follow-up messages or
extra budget.

## Single-role workflow

Use `swarm.single(opts)` to construct a 1-role `SwarmSpec` (omitting `send_message` from tools and
prompts while keeping Landlock write restrictions, `shell_network`, allowances, logging and resume):

```lua
--!strict
local swarm = assert(host.load(host.extensions._swarm, "=hx/ext/_swarm"))()

local spec = swarm.single({
	name = "pr-review",
	write = "none",
	shell_network = false,
	effort = "high",
	allowance = { requests = 25, output_tokens = 60000, seconds = 600 },
	prompt = "Review uncommitted changes for concrete regressions and missing tests.",
})

return {
	main = function()
		return swarm.main(spec)
	end,
}
```

## Multi-role workflow

Define roles, named `policies`, `start` roles and optional `pool` caps:

```lua
--!strict
local swarm = assert(host.load(host.extensions._swarm, "=hx/ext/_swarm"))()

local spec = {
	name = "build-review",
	start = { "builder" },
	pool = { requests = 80, output_tokens = 200000, seconds = 1800 },
	policies = {
		builder = { send = { "reviewer" }, write = "project", shell_network = false },
		reviewer = { send = {}, write = "none", shell_network = false },
	},
	roles = {
		{
			id = "builder",
			policy = "builder",
			effort = "high",
			allowance = { requests = 50, output_tokens = 120000, turns = 10 },
			prompt = "Implement the change with tests. Ask reviewer with expect_reply = true, fix findings, and do not commit.",
		},
		{
			id = "reviewer",
			policy = "reviewer",
			effort = "high",
			allowance = { requests = 30, output_tokens = 80000, turns = 10 },
			prompt = "Review the working tree diff and run tests. Reply with in_reply_to = N naming defects or approval.",
		},
	},
}

return {
	main = function()
		return swarm.main(spec)
	end,
}
```

## Running and resuming

```sh
hx --run .hx/workflows/build_review.luau -- --validate
hx --run .hx/workflows/build_review.luau -- "Add parse_ranges with tests"
hx --run .hx/workflows/build_review.luau -- --status last
hx --run .hx/workflows/build_review.luau -- --resume last --to builder --add-requests 20 "Also reject empty ranges"
```

A project skill's `init.luau` can also bind `M.workflow_main = function() return swarm.bind(M).main(spec) end`
(or `swarm.main(spec, { M = M })`) to invoke the workflow directly with `hx --workflow NAME TASK` while keeping the project's `M` settings.

## Policies and messaging

- `write = "none"` runs the role behind `host.spawn({ read_only = true })` and removes `write` and `edit`.
- `write = { "docs", "tests" }` runs the role behind `host.spawn({ write = { ... } })` (rejecting `.git` and symlinks).
- `write = "project"` edits the working tree directly; `write = "copy"` works in a fresh copy and saves patches under `patches/`.
- `shell_network = false` applies seccomp network blocking to shell commands while keeping model API calls working.
- `functions = { "read", "run", "my_tool" }` on a policy restricts the role to an explicit allowlist of non-lead `M.functions` (still dropping `write`/`edit` when `write = "none"`, and still binding `send_message` / `board` when enabled).
- `before_finish = function(reply, text) -> string?` on a role (or `swarm.single`) runs as `M.before_finish` inside that role's turns to enforce output checks before a turn completes. It is stripped from persisted `spec.json`; `swarm.main(spec)` reattaches it automatically on `--resume`, and programmatic `swarm.resume` accepts `before_finish = { [role_id] = fn }`.
- `board = true` on a policy binds a shared peer message board (`_board`) for that role alongside messaging; `validate` enforces `write = "project"` so the role can write `<run_dir>/board`. Pass top-level `board_options = { trusted_keys = { ... }, claim_ttl_secs = ..., ... }` to forward `_board.bind` options (excluding `dir` and `fresh`, which `_swarm` manages).
- Optional top-level spec keys include `concurrency_max`, `settle_secs`, `state_dir`, `output_from`, `board_options`, `allow_shared_writes` and `allow_unsandboxed`.
- `send_message(to, text, { expect_reply?, in_reply_to?, wake? })` queues envelopes delivered when the turn ends.
- Receiving message `#N` grants a one-shot reply right (`may_reply`) even when `send = {}`; request replies persist across turns until answered so multi-hop chains (`A -> B -> C -> B -> A`) settle cleanly.
- Open `expect_reply = true` requests automatically receive a host receipt if the recipient ends its turn without replying (and is not itself waiting on a peer), exhausts its budget or fails.
- Runs terminate with `quiescent` (exit `0`), `interrupted` (exit `130`), or `deadlocked`, `pool_budget_reached`, `timed_out`, `failed` (exit `1`); bad CLI usage or a missing task exits `2`.
