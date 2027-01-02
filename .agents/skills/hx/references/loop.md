# Customizing the loop (`.hx/loop.luau`)

`hx --init` writes `.hx/loop.luau` as a minimal overlay over `host.default_loop` so untouched behavior stays current with hx upgrades. `hx --init --full` copies the entire built-in loop for full ownership.

Inspect the built-in loop before overriding internals:

- Inside a session: `host.write(host.env("TMPDIR") .. "/loop.luau", host.default_loop)`, then `read` or `rg` it.
- Outside a session: `echo 'print(host.default_loop)' | hx --run -`

## Settings and replaceable parts on `M`

| Group | Fields |
|---|---|
| Model & turns | `M.effort` (`"high"`), `M.default_model`, `M.max_replies` (200), `M.max_output_tokens` (unset: provider default; 65,536 on Gemini; omitted on `chatsub`), `M.request_seconds` (900, per API request), `M.call_seconds` (600, per `lua` tool call), `M.output_limit` (30000 bytes), `M.vision` (`true`), `M.layout_lines` (60), `M.skill_dirs`, `M.workflow` |
| Context & compaction | `M.context_mode` (`"edit"` \| `"notices"` \| `"off"`), `M.compact_at` (150000 tokens), `M.compact_effort` (`"low"`), `M.compact_keep` (0.3), `M.compact_nudges` (3), `M.context_warn` (0.6), `M.context_urgent` (0.8) |
| Safety & budgets | `M.shell_network` (`true`; `false` blocks non-`AF_UNIX` sockets in `run`, `bash`, and model/extension `host.sh`, leaving `host.post` working), `M.repeat_call_limit` (3), `M.budget_wrap_up` (0.85) |
| Agents | `M.agent_model`, `M.agent_limit` (8), `M.agent_wait` (270), `M.agent_settle_secs` (`nil`), `M.agent_seconds` (1800), `M.agent_prompt`, `M.agent_copy_prompt`, `M.agent_fork_prompt` |
| Replaceable parts | `M.system_prompt`, `M.layout`, `M.request` (forward all 5 args: `system, steps, model, effort, cache_key`), `M.run_tool`, `M.turn`, `M.compact`, `M.compact_prompt`, `M.functions`, `M.tools`, `M.on_output`, `M.identity`, `M.workflow_main` |

## Turn and finish hooks

- `M.before_turn(task)` runs once per accepted task before the first request; return a context string to append, or `nil`/empty string for none. Any other return type fails the turn.
- `M.before_finish(reply, text)` (lead) and `M.agent_before_finish(reply, text)` (workers) run on a complete reply without tool calls before output prints. Return `nil` to accept, or a non-empty feedback string sent back inside `M.finish_feedback` / `M.agent_finish_feedback` for another attempt (up to `M.finish_retries`, default 2). Any other return value fails the turn.
- Compose checks in order with `M.before_finish = M.checks(M.before_finish, check_a, check_b)`.
- `M.set_hooks(name, { before_request?, after_request?, check_tool?, before_tool?, after_tool? } | nil)` registers or removes named lifecycle hooks around `M.request` and `M.run_tool` without monkeypatching (`check_tool` returns a nonempty string to block execution before `before_tool` and `tool.run`); `M.child({ on_output?, identity? })` creates an isolated child loop inheriting config and custom functions.

## Project functions and in-process sub-agents

Append to `M.functions` to expose a function inside `lua` (set `lead = true` to hide it from workers). This example adds a sequential, in-process sub-agent with a fresh conversation:

```lua
local M = host.load(host.default_loop, "=loop")()

local system
table.insert(M.functions, {
	name = "delegate",
	usage = "delegate(task) -> text: gives the task to a sub-agent with a fresh conversation; returns its last words.",
	run = function(task)
		system = system or M.system_prompt()
		local talk = M.Conversation.new()
		talk:say(task)
		M.turn(system, talk)
		local words = {}
		for _, step in talk.steps do
			if step.type == "user_input" or step.type == "function_result" then
				table.clear(words)
			elseif step.type == "model_output" then
				local parts = {}
				for _, part in step.content or {} do
					if part.type == "text" and part.text and part.text ~= "" then
						table.insert(parts, part.text)
					end
				end
				if #parts > 0 then
					table.insert(words, table.concat(parts))
				end
			end
		end
		return table.concat(words, "\n")
	end,
})

return M
```

- `usage` appears in the `lua` tool description (not the system prompt); `run` returns a value to the calling Luau code and raises on failure.
- An in-process sub-agent runs sequentially inside the session process, shares the model's globals and wall, writes its answer to stdout, adds to the session reply count, and saves a `-sub-N.json` log when `.hx/` exists. For parallel isolated workers, use `agents` or `agent` ([agents.md](agents.md)).
- Pass a full provider model ID (aliases are not expanded here) to `M.Conversation.new("gemini-4-helium")` to use another model on the same provider.
- Preserve prompt caching: build prompt text once and keep changing values (timestamps, counters) out of `M.system_prompt` and `usage` lines.

## Verify every change

A `.hx/loop.luau` that fails to load or omits `M.main` halts hx at startup (recover with `hx --built-in-loop TASK`). Run this load check after every edit to `.hx/loop.luau`:

```
echo 'local M = assert(host.load(assert(host.read(".hx/loop.luau")), "=.hx/loop.luau"))()
assert(type(M.main) == "function") print("loop ok")' | hx -q --run -
```
