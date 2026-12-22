--!strict
return function(M: any)
	local models = M.provider.rpi
	if models then
		M.default_model = M.default_model or models.lead
		M.agent_model = M.agent_model or models.agent
	end
end
