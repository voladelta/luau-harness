-- FIFO scheduling and reusable request handles
--!strict

type Handle = { read id: number, read name: string, read wait: (Handle, number?) -> any, read cancel: (Handle) -> boolean }
type Job = { handle: Handle, agent: any, task: string, child: number?, started: number?, stopping: boolean }

return function(M: any, start: (any, string) -> number, finish: (any, boolean, string, number, boolean) -> any,
	lead: () -> ())
	local queue: { [number]: Job } = {}
	local head, tail = 1, 0
	local running: { [number]: Job } = {}
	local active: { [string]: Job } = {}
	local results: { [Handle]: any } = setmetatable({}, { __mode = "k" }) :: any
	local count = 0

	local function settle(job: Job, result: any)
		local handle = job.handle
		active[handle.name] = nil
		result.id, result.name = handle.id, handle.name
		results[handle] = table.freeze(result)
	end

	local function failed(job: Job, reason: any)
		local text = tostring(reason)
		settle(job, { kind = "failed", error = text, report = ("[agent %s: %s]"):format(job.handle.name, text) })
	end

	local function fill()
		while head <= tail and count < math.max(1, M.agent_limit) do
			local job = queue[head]
			queue[head] = nil
			head += 1
			if job then
				local ok, id = pcall(start, job.agent, job.task)
				if ok then
					job.child, job.started = id, os.clock()
					running[id] = job
					count += 1
				else
					failed(job, "not started: " .. tostring(id))
				end
			end
		end
	end

	local function collect(seconds: number): boolean
		local id, ok, text = host.wait(seconds, running)
		if not id then
			if ok ~= 0 then
				return false
			end
			id, ok, text = next(running), false, "another host.wait collected the child result"
		end
		local job = running[id]
		running[id] = nil
		count -= 1
		local read, result = pcall(finish, job.agent, ok, text, job.started :: number, job.stopping)
		if read then
			settle(job, result)
		else
			failed(job, result)
		end
		return true
	end

	local function wait(handles: { Handle }, seconds: number?, any_one: boolean): any
		lead()
		assert(type(handles) == "table" and (not any_one or #handles > 0), "expected a list of requests")
		local size = 0
		local n = #handles
		for i, handle in handles do
			size += 1
			assert(type(i) == "number" and i % 1 == 0 and i >= 1 and i <= n, "expected a list of requests")
			if not results[handle] then
				local job = active[handle.name]
				assert(job and job.handle == handle, "unknown request")
			end
		end
		assert(size == n, "expected a dense list of requests")
		local delay = if seconds == nil then M.agent_wait else seconds
		assert(type(delay) == "number" and delay >= 0 and delay < math.huge, "invalid wait timeout")
		local deadline = os.clock() + delay
		local first = 1
		while true do
			fill()
			if any_one then
				for _, handle in handles do
					if results[handle] then
						return results[handle]
					end
				end
			else
				while first <= n and results[handles[first]] do
					first += 1
				end
				if first > n then
					local all = table.create(n)
					for i, handle in handles do
						all[i] = results[handle]
					end
					return all
				end
			end
			if count == 0 or not collect(math.max(0, deadline - os.clock())) then
				return nil
			end
		end
	end

	local function one(handle: Handle, seconds: number?): any
		return wait({ handle }, seconds, true)
	end

	local function cancel(handle: Handle): boolean
		lead()
		local job = active[handle.name]
		if not job or job.handle ~= handle or job.stopping then
			return false
		end
		if job.child then
			job.stopping = host.stop(job.child)
			return job.stopping
		end
		queue[handle.id] = nil
		settle(job, { kind = "cancelled", report = ("[agent %s: stopped as you asked, before it began]"):format(handle.name) })
		return true
	end

	local function send(agent: any, task: string): Handle
		lead()
		assert(not active[agent.name], agent.name .. " is still at work on its last task")
		assert(type(task) == "string" and task:find("%S"), "expected a nonempty task")
		tail += 1
		local handle: Handle = { id = tail, name = agent.name, wait = one, cancel = cancel }
		table.freeze(handle)
		local job: Job = { handle = handle, agent = agent, task = task, stopping = false }
		active[agent.name], queue[tail] = job, job
		fill()
		return handle
	end

	return {
		send = send,
		active = active,
		results = results,
		wait = table.freeze({
			any = function(handles: { Handle }, seconds: number?) return wait(handles, seconds, true) end,
			all = function(handles: { Handle }, seconds: number?) return wait(handles, seconds, false) end,
		}),
	}
end
