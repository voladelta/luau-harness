--!strict

type Part = { type: string, text: string?, data: string?, mime_type: string? }
type Step = {
	type: string,
	content: { Part }?,
	id: string?,
	name: string?,
	arguments: any,
	arguments_error: string?,
	call_id: string?,
	result: { Part }?,
	is_error: boolean?,
}

export type ResultInfo = {
	id: number,
	step_index: number,
	name: string,
	bytes: number,
	is_error: boolean,
	preview: string,
}

export type TurnInfo = {
	id: number,
	kind: "user" | "model",
	start: number,
	stop: number,
	bytes: number,
	preview: string,
	results: { ResultInfo },
}

export type PrefixSummary = {
	requests: number,
	reused_bytes: number,
	total_bytes: number,
	ratio: number,
}

export type BudgetSnapshot = {
	observed_tokens: number?,
	observed_stale: boolean,
	estimated_tokens: number?,
	compact_at: number,
	bytes_per_token: number,
	max_turn_growth: number,
	turns: number,
	history_bytes: number,
	prefix_requests: number,
	prefix_reused_bytes: number,
	prefix_total_bytes: number,
	prefix_ratio: number,
}

export type BudgetDecision = {
	action: "none" | "warn" | "urgent" | "compact",
	notice: string?,
	estimated: number?,
	margin: number,
}

type IdState = {
	next_id: number,
	step_ids: { [Step]: number },
}

type Observation =
	{ kind: "unseen" }
	| { kind: "fresh", tokens: number, payload_bytes: number }
	| { kind: "stale", tokens: number }

type Band =
	{ kind: "normal" }
	| { kind: "warned" }
	| { kind: "urgent", nudges: number }

type BudgetState = {
	observation: Observation,
	band: Band,
	bytes_per_token: number,
	max_turn_growth: number,
}

type PrefixState = {
	prev_encoded: { string }?,
	requests: number,
	reused_bytes: number,
	total_bytes: number,
}

type StageStatus = "clean" | "dirty"
type StagedPlan = {
	active_start: number,
	draft: { Step },
	status: StageStatus,
}
type StageSnapshot = {
	draft: { Step },
	status: StageStatus,
}

local M = {}

local str_find, str_sub = string.find, string.sub
local tbl_create, tbl_concat = table.create, table.concat
local math_min, json_encode = math.min, json.encode

local function said_to_model(step: Step): boolean
	return step.type == "user_input" or step.type == "function_result"
end

local function step_bytes(step: Step): number
	return #json_encode(step)
end

local function parts_text(parts: { Part }?): string
	if not parts then
		return ""
	end
	local count = #parts
	if count == 0 then
		return ""
	end
	if count == 1 then
		local part = parts[1]
		if part.type == "text" and type(part.text) == "string" then
			return part.text
		elseif part.type == "image" or part.type == "document" then
			return ("[%s %s]"):format(part.type, part.mime_type or "")
		end
		return ""
	end
	local chunks: { string } = {}
	local n = 0
	for i = 1, count do
		local part = parts[i]
		if part.type == "text" and type(part.text) == "string" and part.text ~= "" then
			n += 1
			chunks[n] = part.text
		elseif part.type == "image" or part.type == "document" then
			n += 1
			chunks[n] = ("[%s %s]"):format(part.type, part.mime_type or "")
		end
	end
	if n == 0 then
		return ""
	end
	if n == 1 then
		return chunks[1]
	end
	return tbl_concat(chunks, "\n")
end

local function preview_text(text: string, limit: number): string
	local parts: { string } = {}
	local count = 0
	local total = 0
	local pos = 1
	while true do
		local s, e = str_find(text, "%S+", pos)
		if not s or not e then
			break
		end
		if count > 0 then
			if total >= limit then
				return str_sub(tbl_concat(parts), 1, limit) .. "..."
			end
			count += 1
			parts[count] = " "
			total += 1
		end
		local token_len = e - s + 1
		if total + token_len > limit then
			count += 1
			parts[count] = str_sub(text, s, s + (limit - total) - 1)
			return tbl_concat(parts) .. "..."
		end
		count += 1
		parts[count] = str_sub(text, s, e)
		total += token_len
		pos = e + 1
	end
	return tbl_concat(parts)
end

local function assign_id(ids: IdState, step: Step): number
	local existing = ids.step_ids[step]
	if existing then
		return existing
	end
	ids.next_id += 1
	ids.step_ids[step] = ids.next_id
	return ids.next_id
end

local function preserve_id(ids: IdState, original: Step, updated: Step)
	local existing = ids.step_ids[original]
	if existing then
		ids.step_ids[updated] = existing
	end
end

function M.new_ids(): IdState
	return {
		next_id = 0,
		step_ids = setmetatable({}, { __mode = "k" }) :: any,
	}
end

function M.parse_id(value: unknown): number?
	if type(value) == "number" then
		return if value % 1 == 0 and value >= 1 then value else nil
	elseif type(value) == "string" then
		local digits = value:match("^%s*#?(%d+)%s*$")
		if digits then
			local n = tonumber(digits)
			return if n and n % 1 == 0 and n >= 1 then n else nil
		end
	end
	return nil
end

function M.active_turn_start(steps: { Step }): number
	local i = #steps
	while i >= 1 and not said_to_model(steps[i]) do
		i -= 1
	end
	return i + 1
end

local function format_bytes(n: number): string
	if n >= 1024 * 1024 then
		return ("%.1fMB"):format(n / (1024 * 1024))
	elseif n >= 1024 then
		return ("%.1fKB"):format(n / 1024)
	end
	return ("%dB"):format(n)
end

local function format_tokens(n: number): string
	if n >= 1000 then
		return ("%.1fk"):format(n / 1000)
	end
	return tostring(math.floor(n + 0.5))
end

local turn_list_meta = {
	__tostring = function(self: { TurnInfo }): string
		if #self == 0 then
			return "[no completed turns]"
		end
		local lines: { string } = {}
		for _, turn in self do
			local head = ("#%d %s (%s)"):format(turn.id, turn.kind, format_bytes(turn.bytes))
			if turn.preview ~= "" then
				head ..= (": %q"):format(turn.preview)
			end
			table.insert(lines, head)
			for _, res in turn.results do
				local tag = if res.is_error then " error" else ""
				local line = ("  #%d result %s%s (%s)"):format(res.id, res.name, tag, format_bytes(res.bytes))
				if res.preview ~= "" then
					line ..= (": %q"):format(res.preview)
				end
				table.insert(lines, line)
			end
		end
		return table.concat(lines, "\n")
	end,
}

local stats_meta = {
	__tostring = function(self: BudgetSnapshot): string
		local est = if self.estimated_tokens then "~" .. format_tokens(self.estimated_tokens) else "?"
		local obs = if self.observed_tokens
			then format_tokens(self.observed_tokens) .. (if self.observed_stale then " stale" else "")
			else "none"
		return ("context: %s / %s tokens (observed %s, %.2f B/tok, max jump +%s), %d turns, %s, prefix reuse %.1f%% (%d req)")
			:format(
				est,
				format_tokens(self.compact_at),
				obs,
				self.bytes_per_token,
				format_tokens(self.max_turn_growth),
				self.turns,
				format_bytes(self.history_bytes),
				self.prefix_ratio * 100,
				self.prefix_requests
			)
	end,
}

function M.index_turns(steps: { Step }, ids: IdState, upto: number?): { TurnInfo }
	local stop_at = math.min(upto or #steps, #steps)
	local turns: { TurnInfo } = {}
	local i = 1
	while i <= stop_at do
		local step = steps[i]
		if step.type == "user_input" then
			local entry: TurnInfo = {
				id = assign_id(ids, step),
				kind = "user",
				start = i,
				stop = i,
				bytes = step_bytes(step),
				preview = preview_text(parts_text(step.content), 90),
				results = {},
			}
			table.insert(turns, entry)
			i += 1
		else
			local start, id, bytes, preview = i, assign_id(ids, step), 0, ""
			local results: { ResultInfo } = {}
			while i <= stop_at and not said_to_model(steps[i]) do
				local cur = steps[i]
				bytes += step_bytes(cur)
				if preview == "" and cur.type == "model_output" then
					preview = preview_text(parts_text(cur.content), 90)
				elseif preview == "" and cur.type == "function_call" then
					local code = if type(cur.arguments) == "table" and type(cur.arguments.code) == "string"
						then cur.arguments.code
						else ""
					preview = preview_text((cur.name or "call") .. ": " .. code, 90)
				end
				i += 1
			end
			while i <= stop_at and steps[i].type == "function_result" do
				local res = steps[i]
				local rbytes = step_bytes(res)
				bytes += rbytes
				table.insert(results, {
					id = assign_id(ids, res),
					step_index = i,
					name = res.name or "tool",
					bytes = rbytes,
					is_error = res.is_error == true,
					preview = preview_text(parts_text(res.result), 90),
				})
				i += 1
			end
			local entry: TurnInfo = {
				id = id,
				kind = "model",
				start = start,
				stop = i - 1,
				bytes = bytes,
				preview = preview,
				results = results,
			}
			table.insert(turns, entry)
		end
	end
	return setmetatable(turns, turn_list_meta) :: any
end

local function turn_id_hint(turns: { TurnInfo }): string
	if #turns == 0 then
		return "no completed turns yet"
	end
	local ids: { string } = {}
	for _, turn in turns do
		table.insert(ids, "#" .. tostring(turn.id))
	end
	return "current turn ids: " .. table.concat(ids, ", ")
end

local function result_id_hint(turns: { TurnInfo }): string
	local ids: { string } = {}
	for _, turn in turns do
		for _, res in turn.results do
			table.insert(ids, "#" .. tostring(res.id))
		end
	end
	return if #ids == 0 then "no completed tool results yet" else "current result ids: " .. table.concat(ids, ", ")
end

function M.read_entry(steps: { Step }, ids: IdState, raw_id: any, upto: number?): (string?, string?)
	local target_id = M.parse_id(raw_id)
	if not target_id then
		return nil, "id must be a positive whole number"
	end
	local turns = M.index_turns(steps, ids, upto)
	for _, turn in turns do
		if turn.id == target_id then
			local blocks: { string } = {}
			for idx = turn.start, turn.stop do
				local step = steps[idx]
				if step.type == "user_input" then
					table.insert(blocks, "[user]\n" .. parts_text(step.content))
				elseif step.type == "model_output" then
					table.insert(blocks, "[model]\n" .. parts_text(step.content))
				elseif step.type == "function_call" then
					local args = if type(step.arguments) == "table" and type(step.arguments.code) == "string"
						then step.arguments.code
						else json.encode(step.arguments)
					table.insert(blocks, ("[call %s]\n%s"):format(step.name or "tool", args))
				elseif step.type == "function_result" then
					table.insert(blocks, ("[result %s]\n%s"):format(step.name or "tool", parts_text(step.result)))
				end
			end
			return table.concat(blocks, "\n\n"), nil
		end
		for _, res in turn.results do
			if res.id == target_id then
				return parts_text(steps[res.step_index].result), nil
			end
		end
	end
	return nil, ("no completed turn or result with id #%d (%s; %s)"):format(target_id, turn_id_hint(turns), result_id_hint(turns))
end

function M.replace_result(
	steps: { Step },
	ids: IdState,
	raw_id: any,
	replacement: string,
	upto: number?
): ({ Step }?, number?, string?)
	local target_id = M.parse_id(raw_id)
	if not target_id then
		return nil, nil, "id must be a positive whole number"
	end
	if type(replacement) ~= "string" or not replacement:find("%S") then
		return nil, nil, "replacement must be a non-empty string"
	end
	local turns = M.index_turns(steps, ids, upto)
	local step_index: number? = nil
	local matched_turn: TurnInfo? = nil
	for _, turn in turns do
		if turn.id == target_id then
			matched_turn = turn
			break
		end
		for _, res in turn.results do
			if res.id == target_id then
				step_index = res.step_index
				break
			end
		end
		if step_index then
			break
		end
	end
	if matched_turn then
		local hint = if #matched_turn.results > 0
			then (" or pass result id #%d"):format(matched_turn.results[1].id)
			else ""
		return nil, nil, ("#%d is a turn, not a tool result; use ctx.collapse(%d, %d, summary)%s"):format(
			target_id,
			target_id,
			target_id,
			hint
		)
	end
	if not step_index then
		return nil, nil, ("no completed tool result with id #%d (%s)"):format(target_id, result_id_hint(turns))
	end
	local original = steps[step_index]
	local old_bytes = step_bytes(original)
	local updated = table.clone(original)
	updated.result = { { type = "text", text = replacement } }
	local new_bytes = step_bytes(updated)
	if new_bytes >= old_bytes then
		return nil, nil, ("replacement (%d bytes) is not shorter than result #%d (%d bytes)"):format(
			new_bytes,
			target_id,
			old_bytes
		)
	end
	ids.step_ids[updated] = target_id
	local copy = table.clone(steps)
	copy[step_index] = updated
	return copy, old_bytes - new_bytes, nil
end

local function clone_user_with_parts(step: Step, extra: { Part }, ids: IdState): Step
	local parts = table.clone(step.content or {})
	table.move(extra, 1, #extra, #parts + 1, parts)
	local cloned = table.clone(step)
	cloned.content = parts
	preserve_id(ids, step, cloned)
	return cloned
end

local function splice_collapsed_steps(
	steps: { Step },
	ids: IdState,
	start_step: number,
	stop_step: number,
	summary_part: Part,
	summary_step: Step
): { Step }
	local rebuilt: { Step } = {}
	for i = 1, start_step - 1 do
		table.insert(rebuilt, steps[i])
	end
	local prev = rebuilt[#rebuilt]
	if prev and prev.type == "user_input" then
		rebuilt[#rebuilt] = clone_user_with_parts(prev, { summary_part }, ids)
	else
		assign_id(ids, summary_step)
		table.insert(rebuilt, summary_step)
	end
	for i = stop_step + 1, #steps do
		local cur = steps[i]
		local tail = rebuilt[#rebuilt]
		if i == stop_step + 1 and cur.type == "user_input" and tail and tail.type == "user_input" then
			rebuilt[#rebuilt] = clone_user_with_parts(tail, cur.content or {}, ids)
		else
			table.insert(rebuilt, cur)
		end
	end
	return rebuilt
end

function M.collapse_turns(
	steps: { Step },
	ids: IdState,
	raw_from: any,
	raw_to: any,
	summary: string,
	upto: number?
): ({ Step }?, number?, string?)
	local from_id = M.parse_id(raw_from)
	if not from_id then
		return nil, nil, "from_id must be a positive whole number"
	end
	local to_id = M.parse_id(raw_to)
	if not to_id then
		return nil, nil, "to_id must be a positive whole number"
	end
	if type(summary) ~= "string" or not summary:find("%S") then
		return nil, nil, "summary must be a non-empty string"
	end
	local turns = M.index_turns(steps, ids, upto)
	local from_idx: number?, to_idx: number? = nil, nil
	for idx, turn in turns do
		if turn.id == from_id then
			from_idx = idx
		end
		if turn.id == to_id then
			to_idx = idx
		end
	end
	if not from_idx then
		return nil, nil, ("no completed turn with id #%d (%s)"):format(from_id, turn_id_hint(turns))
	end
	if not to_idx then
		return nil, nil, ("no completed turn with id #%d (%s)"):format(to_id, turn_id_hint(turns))
	end
	if from_idx > to_idx then
		return nil, nil, ("from_id #%d comes after to_id #%d"):format(from_id, to_id)
	end
	local start_step, stop_step = turns[from_idx].start, turns[to_idx].stop
	local old_bytes = 0
	for i = start_step, stop_step do
		old_bytes += step_bytes(steps[i])
	end
	local summary_part: Part = { type = "text", text = summary }
	local summary_step: Step = { type = "user_input", content = { summary_part } }
	local new_bytes = step_bytes(summary_step)
	if new_bytes >= old_bytes then
		return nil, nil, ("summary (%d bytes) is not shorter than turns #%d..#%d (%d bytes)"):format(
			new_bytes, from_id, to_id, old_bytes)
	end
	return splice_collapsed_steps(steps, ids, start_step, stop_step, summary_part, summary_step),
		old_bytes - new_bytes,
		nil
end

function M.begin_stage(steps: { Step }): StagedPlan
	local active_start = M.active_turn_start(steps)
	local draft: { Step } = {}
	if active_start > 1 then
		table.move(steps, 1, active_start - 1, 1, draft)
	end
	return { active_start = active_start, draft = draft, status = "clean" }
end

function M.snapshot_stage(plan: StagedPlan): StageSnapshot
	return { draft = table.clone(plan.draft), status = plan.status }
end

function M.restore_stage(plan: StagedPlan, snap: StageSnapshot)
	plan.draft = snap.draft
	plan.status = snap.status
end

function M.commit_stage(steps: { Step }, plan: StagedPlan): ({ Step }, boolean)
	if plan.status == "clean" then
		return steps, false
	end
	local merged: { Step } = {}
	table.move(plan.draft, 1, #plan.draft, 1, merged)
	if plan.active_start <= #steps then
		table.move(steps, plan.active_start, #steps, #merged + 1, merged)
	end
	return merged, true
end

local function omit_result(step: Step, old_bytes: number, ids: IdState): (Step?, number)
	local spill = parts_text(step.result):match("the whole output is in ([^%s%]]+)")
	local notice = ("[tool result omitted after context overflow (%d bytes)%s; re-read selectively or inspect the spill file]")
		:format(old_bytes, if spill then "; full output in " .. spill else "")
	local updated = table.clone(step)
	updated.result = { { type = "text", text = notice } }
	local new_bytes = step_bytes(updated)
	if new_bytes >= old_bytes then
		return nil, 0
	end
	preserve_id(ids, step, updated)
	return updated, old_bytes - new_bytes
end

function M.shrink_tail_results(steps: { Step }, ids: IdState): ({ Step }?, number)
	local end_idx = #steps
	if end_idx == 0 or steps[end_idx].type ~= "function_result" then
		return nil, 0
	end
	local first = end_idx
	while first > 1 and steps[first - 1].type == "function_result" do
		first -= 1
	end
	local copy: { Step }?, saved = nil, 0
	for i = first, end_idx do
		local updated, delta = omit_result(steps[i], step_bytes(steps[i]), ids)
		if updated then
			local target = copy or table.clone(steps)
			copy = target
			target[i] = updated
			saved += delta
		end
	end
	return copy, saved
end

type EvictCandidate = { idx: number, bytes: number }

function M.evict_bulky_results(steps: { Step }, ids: IdState, target_fraction: number?): ({ Step }?, number)
	local candidates: { EvictCandidate } = {}
	local total_result_bytes = 0
	for i, step in steps do
		if step.type == "function_result" then
			local b = step_bytes(step)
			total_result_bytes += b
			if b > 256 then
				table.insert(candidates, { idx = i, bytes = b })
			end
		end
	end
	if #candidates == 0 then
		return nil, 0
	end
	table.sort(candidates, function(a: EvictCandidate, b: EvictCandidate): boolean
		if a.bytes ~= b.bytes then
			return a.bytes > b.bytes
		end
		return a.idx < b.idx
	end)
	local goal = math.max(1, math.floor(total_result_bytes * (target_fraction or 0.5)))
	local copy: { Step }?, saved = nil, 0
	for _, item in candidates do
		if saved >= goal then
			break
		end
		local updated, delta = omit_result(steps[item.idx], item.bytes, ids)
		if updated then
			local target = copy or table.clone(steps)
			copy = target
			target[item.idx] = updated
			saved += delta
		end
	end
	return copy, saved
end

function M.drop_oldest_turns(steps: { Step }, ids: IdState): ({ Step }?, number)
	local turns = M.index_turns(steps, ids)
	if #turns < 3 then
		return nil, 0
	end
	local from_id = turns[2].id
	local to_id = turns[math.max(2, math.floor(#turns / 2))].id
	local note = ("[earlier turns #%d..#%d omitted after context overflow; inspect files or globals if needed]")
		:format(from_id, to_id)
	local updated, saved = M.collapse_turns(steps, ids, from_id, to_id, note)
	return updated, saved or 0
end

function M.new_prefix(): PrefixState
	return { prev_encoded = nil, requests = 0, reused_bytes = 0, total_bytes = 0 }
end

function M.record_prefix(state: PrefixState, system: string, tools: { any }, steps: { Step }): (number, number)
	local header = system .. "\0" .. json_encode(tools)
	local count = #steps
	local encoded_list: { string } = tbl_create(count + 1, "")
	encoded_list[1] = header
	local total = #header
	for i = 1, count do
		local encoded = json_encode(steps[i])
		encoded_list[i + 1] = encoded
		total += #encoded
	end
	local reused = 0
	local prev = state.prev_encoded
	if prev then
		for i = 1, math_min(#prev, count + 1) do
			if prev[i] ~= encoded_list[i] then
				break
			end
			reused += #encoded_list[i]
		end
	end
	state.prev_encoded = encoded_list
	state.requests += 1
	state.reused_bytes += reused
	state.total_bytes += total
	return reused, total
end

function M.prefix_summary(state: PrefixState): PrefixSummary
	return {
		requests = state.requests,
		reused_bytes = state.reused_bytes,
		total_bytes = state.total_bytes,
		ratio = if state.total_bytes > 0 then state.reused_bytes / state.total_bytes else 0,
	}
end

function M.steps_bytes(steps: { Step }): number
	local total = 0
	for _, step in steps do
		total += step_bytes(step)
	end
	return total
end

function M.payload_bytes(system: string, tools: { any }, steps: { Step }): number
	return #system + #json.encode(tools) + M.steps_bytes(steps)
end

function M.new_budget(): BudgetState
	return {
		observation = { kind = "unseen" },
		band = { kind = "normal" },
		bytes_per_token = 3.5,
		max_turn_growth = 0,
	}
end

function M.observe_usage(budget: BudgetState, input_tokens: number?, payload_bytes: number)
	if type(input_tokens) ~= "number" or input_tokens <= 0 then
		return
	end
	local obs = budget.observation
	if obs.kind == "fresh" then
		local delta = input_tokens - obs.tokens
		if delta > budget.max_turn_growth then
			budget.max_turn_growth = delta
		end
	end
	local sample = math.max(1.0, payload_bytes / input_tokens)
	budget.bytes_per_token = if obs.kind == "unseen" then sample else 0.3 * sample + 0.7 * budget.bytes_per_token
	budget.observation = { kind = "fresh", tokens = input_tokens, payload_bytes = payload_bytes }
end

function M.mark_reduced(budget: BudgetState, full: boolean?)
	local obs = budget.observation
	if obs.kind ~= "unseen" then
		budget.observation = { kind = "stale", tokens = obs.tokens }
	end
	budget.max_turn_growth = 0
	if full then
		budget.band = { kind = "normal" :: "normal" }
	end
end

function M.estimate_tokens(budget: BudgetState, current_payload_bytes: number): number?
	local obs = budget.observation
	if obs.kind == "unseen" then
		return nil
	end
	local bpt = math.max(1.0, budget.bytes_per_token)
	if obs.kind == "stale" then
		return math.floor(current_payload_bytes / bpt + 0.5)
	end
	local delta = current_payload_bytes - obs.payload_bytes
	return math.max(0, math.floor(obs.tokens + delta / bpt + 0.5))
end

function M.growth_margin(budget: BudgetState, compact_at: number): number
	return math.max(math.min(4096, math.floor(compact_at * 0.1)), budget.max_turn_growth)
end

local function evaluate_urgent_budget(
	budget: BudgetState,
	estimated: number,
	margin: number,
	compact_at: number,
	pct: number,
	over_margin: boolean,
	mode: string,
	max_nudges: number
): BudgetDecision
	local prev_nudges = if budget.band.kind == "urgent" then budget.band.nudges else 0
	if mode == "edit" then
		if prev_nudges < max_nudges then
			local next_nudge = prev_nudges + 1
			budget.band = { kind = "urgent", nudges = next_nudge }
			local notice = ("[context: ~%s/%s tokens (%d%%, max turn jump +%s). Compact soon with ctx.list() and ctx.replace()/ctx.collapse() (nudge %d/%d before automatic checkpoint compaction).]")
				:format(format_tokens(estimated), format_tokens(compact_at), pct, format_tokens(margin), next_nudge, max_nudges)
			return { action = "urgent", notice = notice, estimated = estimated, margin = margin }
		end
		return {
			action = if over_margin or estimated >= compact_at then "compact" else "none",
			notice = nil,
			estimated = estimated,
			margin = margin,
		}
	end
	if estimated >= compact_at then
		return { action = "compact", notice = nil, estimated = estimated, margin = margin }
	end
	if budget.band.kind ~= "urgent" then
		budget.band = { kind = "urgent", nudges = 1 }
		local notice = ("[context: ~%s/%s tokens (%d%%, max turn jump +%s). Keep outputs concise; automatic checkpoint compaction runs at %s tokens.]")
			:format(format_tokens(estimated), format_tokens(compact_at), pct, format_tokens(margin), format_tokens(compact_at))
		return { action = "urgent", notice = notice, estimated = estimated, margin = margin }
	end
	return { action = "none", notice = nil, estimated = estimated, margin = margin }
end

function M.evaluate_budget(
	budget: BudgetState,
	current_payload_bytes: number,
	compact_at: number,
	mode: string,
	warn_ratio: number,
	urgent_ratio: number,
	max_nudges: number
): BudgetDecision
	local margin = M.growth_margin(budget, compact_at)
	local obs = budget.observation
	if obs.kind == "fresh" and obs.tokens > compact_at then
		return { action = "compact", notice = nil, estimated = obs.tokens, margin = margin }
	end
	local estimated = M.estimate_tokens(budget, current_payload_bytes)
	if not estimated then
		return { action = "none", notice = nil, estimated = nil, margin = margin }
	end
	if mode == "off" then
		return {
			action = if estimated > compact_at then "compact" else "none",
			notice = nil,
			estimated = estimated,
			margin = margin,
		}
	end
	local warn_at = compact_at * warn_ratio
	local urgent_at = compact_at * urgent_ratio
	local hysteresis = compact_at * 0.1
	local pct = math.floor((estimated / math.max(1, compact_at)) * 100 + 0.5)
	local over_margin = estimated + margin >= compact_at
	if estimated >= urgent_at or over_margin then
		return evaluate_urgent_budget(budget, estimated, margin, compact_at, pct, over_margin, mode, max_nudges)
	end
	if estimated < warn_at - hysteresis then
		budget.band = { kind = "normal" :: "normal" }
	elseif budget.band.kind == "urgent" then
		budget.band = { kind = "warned" :: "warned" }
	end
	if estimated >= warn_at and budget.band.kind == "normal" then
		budget.band = { kind = "warned" :: "warned" }
		local notice = if mode == "edit"
			then ("[context: ~%s/%s tokens (%d%%). Use ctx.list() and ctx.replace(id, summary) or ctx.collapse(from, to, summary) to prune bulky or settled results near the tail.]")
				:format(format_tokens(estimated), format_tokens(compact_at), pct)
			else ("[context: ~%s/%s tokens (%d%%). Keep tool outputs concise; automatic checkpoint compaction runs at %s tokens.]")
				:format(format_tokens(estimated), format_tokens(compact_at), pct, format_tokens(compact_at))
		return { action = "warn", notice = notice, estimated = estimated, margin = margin }
	end
	return { action = "none", notice = nil, estimated = estimated, margin = margin }
end

function M.snapshot(
	budget: BudgetState,
	prefix: PrefixState,
	steps: { Step },
	ids: IdState,
	current_payload_bytes: number,
	compact_at: number,
	upto: number?
): BudgetSnapshot
	local turns = M.index_turns(steps, ids, upto)
	local history_bytes = 0
	for _, turn in turns do
		history_bytes += turn.bytes
	end
	local indexed_end = if #turns > 0 then turns[#turns].stop else 0
	for i = indexed_end + 1, #steps do
		history_bytes += step_bytes(steps[i])
	end
	local summary = M.prefix_summary(prefix)
	local obs = budget.observation
	local out: BudgetSnapshot = {
		observed_tokens = if obs.kind == "unseen" then nil else obs.tokens,
		observed_stale = obs.kind == "stale",
		estimated_tokens = M.estimate_tokens(budget, current_payload_bytes),
		compact_at = compact_at,
		bytes_per_token = budget.bytes_per_token,
		max_turn_growth = M.growth_margin(budget, compact_at),
		turns = #turns,
		history_bytes = history_bytes,
		prefix_requests = summary.requests,
		prefix_reused_bytes = summary.reused_bytes,
		prefix_total_bytes = summary.total_bytes,
		prefix_ratio = summary.ratio,
	}
	return setmetatable(out, stats_meta) :: any
end

return table.freeze(M)
