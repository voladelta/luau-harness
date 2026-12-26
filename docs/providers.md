# Model providers

The host selects one provider at startup. The lead, subagents and compaction requests share it.
Use `--model` to choose a model within the selected provider.

| `HX_PROVIDER` | Credentials | Model when omitted |
|---|---|---|
| `gemini` | `GEMINI_API_KEY` | `gemini-4-helium` |
| `vertex` | `HX_VERTEX_PROJECT` and `HX_VERTEX_TOKEN` | `gemini-helium` |
| `deepseek` | `DEEPSEEK_API_KEY` | `deepseek-flash` |
| A configured endpoint name | Its `NAME_API_KEY` | Supply `--model` or a saved model |

With no explicit selection, `HX_VERTEX_PROJECT` selects [Vertex AI](usage.md#vertex-ai).
Otherwise hx uses Gemini Interactions. An explicit selection wins even when other credentials are present.
Gemini and Vertex expand Gemini model aliases. DeepSeek and custom providers receive the model name verbatim.

## DeepSeek

Export `DEEPSEEK_API_KEY` in your shell. hx reads the environment and leaves dotenv files alone.

```sh
HX_PROVIDER=deepseek hx "review the diff"
HX_PROVIDER=deepseek hx --model deepseek-flash --effort max "review the diff"
```

The first command defaults to Flash and high effort. Saved model and effort settings still apply.
The second sets both explicitly. The adapter uses the [Responses API](https://api-docs.deepseek.com/api/create-response/)
at `https://api.deepseek.com/responses`. It follows [DeepSeek's effort mapping](https://api-docs.deepseek.com/guides/thinking_mode/).

| Requested effort | Sent as `reasoning.effort` |
|---|---|
| `minimal`, `low` | `low` |
| `medium`, `high`, `xhigh` | `high` |
| `max`, `ultra` | `max` |

The [Responses API is stateless](https://api-docs.deepseek.com/guides/responses_api/).
hx sends the full history, including reasoning items and tool outputs, on each request.
Saved session logs retain those items for `--resume`. Only the answer is printed to stdout.
Flash accepts inline images from `see`. hx reports unsupported document attachments to the model
so it can extract text locally. It does not upload documents to the Files API.

DeepSeek model calls always use thinking mode. The [DeepSeek extensions](extensions.md#deepseek-tools)
run through the existing Luau tool. To encourage [prefix cache hits](https://api-docs.deepseek.com/guides/kv_cache/),
hx places the working directory and date after reusable instructions and keeps the tool schema stable.
On resume, hx keeps the saved start date and rebuilds the prompt with current project notes,
skills and extensions. Logs without a start date use the resume date.
It replays reasoning and original function arguments in order. The final usage line reports cached
input tokens. DeepSeek controls cache persistence. Compaction or changes to the prompt can reduce reuse.

## Add a provider to a project

For a JSON endpoint that accepts a bearer token, add one Luau file and configure the URL.
For example, save the mock adapter below as `.hx/ext/_provider_example.luau`.
Once that file exists, set `EXAMPLE_API_KEY` in your shell and run

```sh
HX_PROVIDER=example hx --endpoint "example=$EXAMPLE_URL" --model "$EXAMPLE_MODEL" "review the diff"
```

Use the full POST URL and model ID for your API. The host sends the key to that URL, removes it
from the environment, and exposes the endpoint as both `session` and `example`. The adapter
never needs the key. You can save `--endpoint` and `--model` with `hx config -l`.
To make the same adapter available in every project, put it in `lua/ext/` and rebuild.
Built-in provider files take precedence over project files with the same name.

## Adapter contract

Return a table with two functions. The loop calls them as plain functions, without a receiver.

- `request(r, continuation)` returns a JSON-encodable table. Treat the input as read-only.
  `r` has `model`, `system`, `steps`, `tools`, and optional `effort` and `max_output_tokens`.
  Each tool includes its name, resolved description and optional parameter schema. hx keeps the executable
  function locally. The optional continuation string comes from the previous reply.
- `reply(text)` receives the complete HTTP 200 body and returns a table with `steps` and `status`.
  Use `completed` for a final response, `requires_action` for tool calls and `incomplete` for an output
  limit. The loop skips tool execution for incomplete replies. Raise an error for malformed responses.
  An optional `continuation` string requests another segment before the loop executes calls.
  Optional `usage` fields are `total_input_tokens`, `total_cached_tokens`, `total_output_tokens`
  and `total_thought_tokens`. Keep thought tokens separate from output tokens to avoid double counting.

The optional `http_error(text)` returns a message for unsuccessful HTTP responses or nil for the
default excerpt. The optional `is_context_overflow(status, text)` returns true when an unsuccessful
response indicates the prompt exceeded the model's context limit, enabling automatic compaction or
tail-result recovery before failing the turn. hx handles HTTP retries, timeouts, usage totals and continuation limits.
An optional `xhigh` table maps supported model IDs to true. When present, other models get `high`
for `xhigh`. An optional `rpi = { lead = "...", agent = "..." }` sets workflow defaults.
Without those fields, the requested effort and session model pass through.

### Example

This mock adapter sends hx history to a server that replies with either `{"answer":"..."}`
or `{"code":"return 6 * 7","id":"c1"}`. A real adapter translates history and tool schemas to its
API's format and preserves any provider-specific fields needed for the next turn.

```lua
local provider = {}

function provider.request(r, continuation)
    return {
        engine = r.model, instruction = r.system, history = r.steps,
        functions = r.tools, effort = r.effort, cursor = continuation,
    }
end

function provider.reply(text)
    local chunk = assert(json.decode(text))
    local usage = { total_input_tokens = chunk.input_tokens, total_output_tokens = chunk.output_tokens }
    if chunk.code then
        local call = {
            type = "function_call", name = "lua", id = assert(chunk.id),
            arguments = { code = chunk.code },
        }
        return { status = "requires_action", steps = { call }, usage = usage }
    end
    local part = { type = "text", text = assert(chunk.answer) }
    local output = { type = "model_output", content = { part } }
    return { status = "completed", steps = { output }, continuation = chunk.cursor, usage = usage }
end

return provider
```

The next request includes a `function_result` with the matching `call_id`, tool `name`, an array
of `result` parts and optional `is_error`. Preserve IDs across calls and results. Text, image and
document parts can occur in tool results. See [the conversation format](loop.md#the-request),
[DeepSeek](../lua/ext/_provider_deepseek.luau), [Gemini](../lua/ext/_provider_gemini.luau) and [Vertex](../lua/ext/_provider_vertex.luau).

Run `python3 tests/agent_test.py build/hx AgentTest.test_project_provider` for a local example
covering credentials, a tool round trip, continuation and usage accounting.
