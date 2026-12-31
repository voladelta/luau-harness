--!strict

return function(fname: string, options: unknown, kinds: { [any]: string })
	if options == nil then
		return
	end
	if type(options) ~= "table" then
		error(("%s: options must be a table, not %s"):format(fname, type(options)), 0)
	end
	for name, value in options :: { [any]: unknown } do
		local kind = kinds[name]
		if kind == nil then
			local names: { string } = {}
			for known in kinds do
				table.insert(names, tostring(known))
			end
			table.sort(names)
			error(("%s: unknown option %q; it takes %s"):format(fname, tostring(name), table.concat(names, ", ")), 0)
		end
		if kind ~= "any" and type(value) ~= kind then
			error(("%s: option %s must be a %s, not %s"):format(fname, tostring(name), kind, type(value)), 0)
		end
	end
end
