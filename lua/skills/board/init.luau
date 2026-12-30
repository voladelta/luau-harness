--!strict

local WORKER_BOARD_PROMPT = "\n\n# Shared message board\n\n"
	.. "A live peer board is bound in `board` beside the other shared agents.\n"
	.. "- Claim your scope before editing or running heavy work: `board.claim(key, note, { ttl_secs? })` (release with `board.release(key)`).\n"
	.. "- Post only findings, contracts, blockers or dead ends that change what another agent does—never narrate routine steps or edits: `board.post(text, { topic?, to? })`.\n"
	.. "- Pass `to = '<name>'` when a note is only for one peer so unrelated agents stay focused.\n"
	.. "- Pin shared contracts or checkpoints: `board.pin(key, value, note?)`.\n"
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
	local current: string = if type(M.agent_prompt) == "string" then M.agent_prompt else ""
	if not current:find("# Shared message board", 1, true) then
		M.agent_prompt = current .. WORKER_BOARD_PROMPT
	end
end
