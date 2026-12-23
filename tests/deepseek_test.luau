local provider = assert(host.load(host.extensions._provider_deepseek, "=deepseek"))()
local here = (debug.info(1, "s"):gsub("[^/]*$", ""))
local T = assert(host.load(assert(host.read(here .. "check.luau")), "=" .. here .. "check.luau"))()

local request = {
	model = "deepseek-flash",
	system = "Describe the picture.",
	tools = {},
	steps = {
		{ type = "user_input", content = { { type = "text", text = "go" } } },
		{ type = "function_call", id = "1", name = "lua", arguments = { code = "see('pic.jpg')" } },
		{ type = "function_result", call_id = "1", result = {
			{ type = "text", text = "pic.jpg" },
			{ type = "image", mime_type = "image/jpeg", data = "YWJj" },
			{ type = "document", mime_type = "application/pdf", data = "cGRm" },
		} },
	},
}
local sent = provider.request(request)
T.check("high by default", sent.reasoning.effort, "high")
T.check("uncapped by default", sent.max_output_tokens, nil)
T.check("call arguments are JSON", sent.input[2].arguments, json.encode(request.steps[2].arguments))
local output = sent.input[3].output
T.check("inline image", output[2].image_url, "data:image/jpeg;base64,YWJj")
T.check("unsupported document is reported", output[3].type, "input_text")
T.lacks("no fake file upload", json.encode(output[3]), "cGRm")
T.check("API error", provider.http_error('{"error":{"message":"invalid key"}}'), "invalid key")
T.raises("failed reply", "quota", provider.reply, '{"status":"failed","error":{"message":"quota"}}')
T.raises("content blocked", "content filter", provider.reply,
	'{"status":"incomplete","incomplete_details":{"reason":"content_filter"},"output":[]}')
local truncated = provider.reply('{"status":"incomplete","output":[{"type":"function_call","arguments":"{"}]}')
T.check("output limit", truncated.status, "incomplete")
T.check("partial tool call never runs", #truncated.steps, 0)
local malformed = provider.reply('{"status":"completed","output":[{"type":"function_call","call_id":"a","name":"lua","arguments":"{"}]}')
T.check("malformed arguments cannot run", malformed.steps[1].arguments, nil)
T.check("original call can be paired with a tool error", malformed.steps[1].raw_arguments, "{")
T.check("missing usage stays unknown", malformed.usage.total_output_tokens, nil)
local counted = provider.reply('{"status":"completed","output":[],"usage":{"output_tokens":10,"output_tokens_details":{"reasoning_tokens":3}}}')
T.check("visible tokens", counted.usage.total_output_tokens, 7)
T.check("reasoning tokens", counted.usage.total_thought_tokens, 3)
local negative = provider.reply('{"status":"completed","output":[],"usage":{"output_tokens":-5,"output_tokens_details":{"reasoning_tokens":2}}}')
T.check("negative output stays unknown", negative.usage.total_output_tokens, nil)
local fractional = provider.reply('{"status":"completed","output":[],"usage":{"output_tokens":1.5}}')
T.check("fractional output stays unknown", fractional.usage.total_output_tokens, nil)
local worded = provider.reply('{"status":"completed","output":[],"usage":{"output_tokens":"many"}}')
T.check("nonnumeric output stays unknown", worded.usage.total_output_tokens, nil)
local bad_reasoning = provider.reply('{"status":"completed","output":[],"usage":{"output_tokens":10,"output_tokens_details":{"reasoning_tokens":-2}}}')
T.check("malformed reasoning leaves output unknown", bad_reasoning.usage.total_output_tokens, nil)
T.done("deepseek")
