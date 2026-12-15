-- Argument checks shared by built-in extensions
--!strict

return function(fname: string, value: unknown, position: number, name: string, kind: string?, optional: boolean?)
	local expected = kind or "string"
	if type(value) == expected or value == nil and optional then
		return
	end
	error(("%s: argument %d (%s) must be a %s, not %s"):format(fname, position, name, expected, type(value)), 0)
end
