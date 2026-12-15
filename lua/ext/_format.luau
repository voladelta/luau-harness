-- Display values and shorten single-line descriptions
--!strict

local M = {}

local function table_text(root: any): string
	local active: { [any]: boolean } = {}
	local remaining = 2000
	local function render(value: any, depth: number): string
		if type(value) == "string" then
			return ("%q"):format(value)
		elseif type(value) ~= "table" then
			return tostring(value)
		elseif active[value] then
			return "<cycle>"
		elseif depth >= 16 then
			return "{...}"
		end
		active[value] = true
		local fields = {}
		for key, item in next, value do
			if remaining == 0 then
				table.insert(fields, "...")
				break
			end
			remaining -= 1
			table.insert(fields, "[" .. render(key, depth + 1) .. "] = " .. render(item, depth + 1))
		end
		active[value] = nil
		table.sort(fields)
		return "{" .. table.concat(fields, ", ") .. "}"
	end
	return render(root, 0)
end

function M.show(value: any): string
	if type(value) ~= "table" then
		return tostring(value)
	end
	local meta = getmetatable(value)
	if type(meta) == "table" then
		if meta.__tostring then
			return tostring(value)
		elseif meta.__map and type((next(value))) == "number" then
			return table_text(value)
		end
	end
	local ok, text = pcall(json.encode, value)
	return if ok then text else table_text(value)
end

function M.clip(text: string, limit: number): string
	text = text:gsub("%s+", " ")
	local length = utf8.len(text)
	if length and length > limit then
		text = text:sub(1, utf8.offset(text, limit + 1) - 1) .. " ..."
	elseif not length and #text > limit then
		text = text:sub(1, limit) .. " ..."
	end
	return text
end

return table.freeze(M)
