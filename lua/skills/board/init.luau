--!strict

local WORKER_BOARD_PROMPT = "\n\n# Shared message board\n\n"
	.. "A live peer board is bound in `board` beside the other shared agents.\n"
	.. "- Claim your scope with `board.claim(key, note, { ttl_secs? })` (release with `board.release(key)`). Claims use atomic CAS.\n"
	.. "- When tasks exist, pull unblocked work via `board.task_ready()`, `board.task_claim(id, note?)`, and `board.task_done(id, result?)`.\n"
	.. "- Mid-run posts stay in peers' context for the rest of the task, costing speed and focus. Post only findings, contracts, blockers or dead ends that change what another agent does—never narrate routine steps: `board.post(text, { topic?, to? })`.\n"
	.. "- Respect ownership: treat the owner of an active claim or claimed task as its owner. Send what it needs via `board.post(text, { to = owner })` and let it decide; do not take over or redo its work unless reassigned or expired.\n"
	.. "- Escalate without stalling: when an ambiguity needs the lead's call, post the question with the default you will take, then keep working on that default.\n"
	.. "- Pass `to = '<name>'` when a note is only for one peer, or `board.subscribe({ 'topic' })` to filter broadcasts.\n"
	.. "- Pin shared values with `board.pin(key, value, note?, { expected_rev? })`. Respect `verified` / `host` pins; propose updates via `board.post` when restricted.\n"
	.. "- Peer updates append automatically as `[board: ...]` after tool outputs; call `board.read()` when you need older entries."

local function has_board_function(M: any): boolean
	if type(M.functions) ~= "table" then
		return false
	end
	for _, fn in M.functions do
		if type(fn) == "table" and fn.name == "board" then
			return true
		end
	end
	return false
end

return function(M: any)
	if not has_board_function(M) then
		local load_board: () -> any = assert(host.load(host.extensions._board, "=hx/ext/_board"))
		local board_mod = load_board()
		board_mod.bind(M)
	end
	if M.agent_settle_secs == nil then
		M.agent_settle_secs = 1.5
	end
	local current: string = if type(M.agent_prompt) == "string" then M.agent_prompt else ""
	if not current:find("# Shared message board", 1, true) then
		M.agent_prompt = current .. WORKER_BOARD_PROMPT
	end
end
