--!strict
-- This project's hx loop. It starts from the loop built into hx and changes only what this project needs, so
-- the rest keeps up with hx. host.default_loop holds the built-in loop's source: read it to see what a part
-- does before replacing it. If this file raises while loading, or returns no table with a `main` function, hx
-- says why and stops; `hx --built-in-loop` runs without this file.

local M = host.load(host.default_loop, "=loop")()

-- The settings at the top of the built-in loop. M.model is host.model, the model `hx --model NAME` or HX_MODEL
-- chose.
-- M.max_replies = 100

-- The agents function gives tasks to agents that work side by side. They run on the session's model
-- unless a model is named here. M.workflow names a skill that every session in this project is led by, as
-- `hx --rpi` is led by rpi.
-- M.agent_model = "gemini-4-hydrogen"
-- M.workflow = "rpi"

-- M.before_turn = function(task) return host.read(".hx/context.txt") end
-- M.before_finish = function(reply) return if host.sh("make check").code ~= 0 then "Fix the failing checks." else nil end

-- A function of this project's own, which the model's code can call. `usage` is what the model reads about it;
-- run returns what the code gets back, and raising reports an error to the model.
-- table.insert(M.functions, {
-- 	name = "check",
-- 	usage = "check() -> text: runs the project's tests and returns their output, then [exit N].",
-- 	run = function()
-- 		local result = host.sh("make check", { timeout = 600 })
-- 		return result.out .. "[exit " .. tostring(result.code) .. "]"
-- 	end,
-- })

-- A part replaced, here by wrapping it. The others that can be replaced are M.layout (the file tree in the
-- prompt), M.request, M.turn and M.compact.
-- local built_in_prompt = M.system_prompt
-- function M.system_prompt()
-- 	return built_in_prompt() .. "\n\nRun `make check` before you report."
-- end

return M
