--!strict

type Usage = { requests: number, input: number, cached: number, output: number, complete: boolean }
type Outcome =
	{ read kind: "completed", read usage: Usage, read report: string, read text: string, read patch: string?,
		read artifacts: { [string]: string }? }
	| { read kind: "failed", read usage: Usage, read report: string, read error: string, read text: string?,
		read patch: string?, read reason: string? }
	| { read kind: "cancelled", read usage: Usage, read report: string, read patch: string? }
type Result = Outcome & { read id: number, read name: string }
type Handle = {
	read id: number,
	read name: string,
	read wait: (Handle, number?) -> Result?,
	read cancel: (Handle) -> boolean,
}
type JobState = "queued" | "running" | "stopping"
type Job = { state: JobState, handle: Handle, task: string, child: number?, started: number? }
type Settings = { read agent_limit: number, read agent_wait: number, read agent_settle_secs: number? }
type Finish = (string, boolean, string, number, boolean) -> Outcome

return function(M: Settings, start: (string, string) -> number, finish: Finish, lead: () -> ())
	local queue: { [number]: Job } = {}
	local head, tail = 1, 0
	local running: { [number]: Job } = {}
	local active: { [string]: Job } = {}
	local results: { [Handle]: Result } = {}
	setmetatable(results, { __mode = "k" })
	local count = 0

	local function empty(job: Job): Usage
		return { requests = 0, input = 0, cached = 0, output = 0, complete = job.state == "queued" }
	end

	local function settle(job: Job, outcome: Outcome)
		local handle = job.handle
		active[handle.name] = nil
		local result = outcome :: Outcome & { id: number, name: string }
		table.freeze(result.usage)
		if result.kind == "completed" and result.artifacts then
			table.freeze(result.artifacts)
		end
		result.id, result.name = handle.id, handle.name
		results[handle] = table.freeze(result)
	end

	local function failed(job: Job, reason: string)
		settle(job, { kind = "failed", usage = empty(job), error = reason,
			report = ("[agent %s: %s]"):format(job.handle.name, reason) })
	end

	local function dispatch(): boolean
		while head <= tail and count < math.max(1, M.agent_limit) do
			local job = queue[head]
			queue[head] = nil
			head += 1
			if job then
				local ok, id = pcall(start, job.handle.name, job.task)
				if ok then
					job.state, job.child, job.started = "running", id, os.clock()
					running[id] = job
					count += 1
				else
					failed(job, "not started: " .. tostring(id))
				end
				return true
			end
		end
		return false
	end

	local function collect(seconds: number, children: { [number]: Job }): boolean
		local id, ok, text = host.wait(seconds, children)
		if not id then
			if ok ~= 0 then
				return false
			end
			local lowest: number? = nil
			for child_id in children do
				if lowest == nil or child_id < lowest then
					lowest = child_id
				end
			end
			id, ok, text = lowest :: number, false, "another host.wait collected the child result"
		end
		local job = running[id]
		running[id] = nil
		count -= 1
		local read, result = pcall(finish, job.handle.name, ok, text, job.started :: number, job.state == "stopping")
		if read then
			settle(job, result)
		else
			failed(job, tostring(result))
		end
		return true
	end

	local function settle_ready(deadline: number, settle_secs: number)
		if settle_secs <= 0 or count == 0 then
			return
		end
		local settle_until = math.min(deadline, os.clock() + settle_secs)
		while count > 0 do
			local left = settle_until - os.clock()
			if left <= 0 or not collect(left, running) then
				return
			end
		end
	end

	local function wait(handles: { Handle }, seconds: number?, any_one: boolean, settle_override: number?): Result?
		lead()
		local delay = if seconds == nil then M.agent_wait else seconds
		local settle_secs = if settle_override == nil then (M.agent_settle_secs or 0) else settle_override
		assert(type(delay) == "number" and delay >= 0 and delay < math.huge, "invalid wait timeout")
		assert(type(settle_secs) == "number" and settle_secs >= 0 and settle_secs < math.huge, "invalid settle timeout")
		assert(type(handles) == "table" and (not any_one or #handles > 0), "expected a list of requests")
		local n, size = #handles, 0
		for i, handle in handles do
			size += 1
			assert(type(i) == "number" and i % 1 == 0 and i >= 1 and i <= n, "expected a list of requests")
			local job = active[handle.name]
			assert(results[handle] or job and job.handle == handle, "unknown request")
		end
		assert(size == n, "expected a dense list of requests")
		local deadline = os.clock() + delay
		local first = 1
		local waited = false
		while true do
			for i = first, n do
				local handle = handles[i]
				if not results[handle] and delay == 0 then
					local job = active[handle.name]
					if job and job.child then
						collect(0, { [job.child] = job })
					end
				end
				if results[handle] then
					if any_one then
						if waited and delay > 0 then
							settle_ready(deadline, settle_secs)
						end
						return results[handle]
					end
					if i == first then
						first = i + 1
					end
				elseif not any_one and delay > 0 then
					break
				end
			end
			local left = deadline - os.clock()
			if left <= 0 or first > n then
				return nil
			end
			local progressed = dispatch()
			if not progressed then
				if count == 0 then
					return nil
				end
				waited = true
				if not collect(left, running) then
					return nil
				end
			end
		end
	end

	local function one(handle: Handle, seconds: number?): Result?
		return wait({ handle }, seconds, true, 0)
	end

	local function all(handles: { Handle }, seconds: number?): { Result }?
		wait(handles, seconds, false, 0)
		local out: { Result } = {}
		for i, handle in handles do
			if not results[handle] then
				return nil
			end
			out[i] = results[handle]
		end
		return out
	end

	local function cancel(handle: Handle): boolean
		lead()
		local job = active[handle.name]
		if not job or job.handle ~= handle or job.state == "stopping" then
			return false
		end
		if job.state == "running" then
			if host.stop(job.child :: number) then
				job.state = "stopping"
				return true
			end
			return false
		end
		queue[handle.id] = nil
		settle(job, { kind = "cancelled", usage = empty(job),
			report = ("[agent %s: stopped as you asked, before it began]"):format(handle.name) })
		return true
	end

	local function send(name: string, task: string): Handle
		lead()
		assert(not active[name], name .. " is still at work on its last task")
		assert(type(task) == "string" and task:find("%S"), "expected a nonempty task")
		tail += 1
		local handle = table.freeze({ id = tail, name = name, wait = one, cancel = cancel })
		local job: Job = { state = "queued", handle = handle, task = task }
		active[name], queue[tail] = job, job
		while dispatch() do end
		return handle
	end

	return {
		send = send,
		pending = function(): { Handle }
			local handles: { Handle } = {}
			for _, job in active do
				table.insert(handles, job.handle)
			end
			table.sort(handles, function(a: Handle, b: Handle): boolean
				return a.id < b.id
			end)
			return handles
		end,
		current = function(name: string): Handle?
			local job = active[name]
			return if job then job.handle else nil
		end,
		status = function(handle: Handle): (Result?, number?)
			local job = active[handle.name]
			return results[handle], if job and job.handle == handle then job.started else nil
		end,
		wait = table.freeze({
			any = function(handles: { Handle }, seconds: number?, settle_secs: number?)
				return wait(handles, seconds, true, settle_secs)
			end,
			all = all,
		}),
	}
end
