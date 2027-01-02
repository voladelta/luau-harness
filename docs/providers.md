# Model providers

The host selects one provider at startup. The lead, subagents and compaction requests share it.
Use `--model` to choose a model within the selected provider.

| `HX_PROVIDER` | Credentials | Model when omitted |
|---|---|---|
| `gemini` | `GEMINI_API_KEY` | `gemini-4-helium` |
| `vertex` | `HX_VERTEX_PROJECT` and `HX_VERTEX_TOKEN` | `gemini-helium` |
| `deepseek` | `DEEPSEEK_API_KEY` | `deepseek-flash` |
| `fireworks` | `FIREWORKS_API_KEY` | Supply `--model` or a saved model |
| `chatsub` | `HX_CHATSUB_PROFILE` after browser sign-in | First listed model |
| A configured endpoint name | Its `NAME_API_KEY` | Supply `--model` or a saved model |

With no explicit selection, `HX_VERTEX_PROJECT` selects [Vertex AI](usage.md#vertex-ai).
Otherwise hx uses Gemini Interactions. An explicit selection wins even when other credentials are present.
Gemini and Vertex expand Gemini model aliases. Fireworks prepends `accounts/fireworks/routers/` to bare model names (without `/`). DeepSeek and custom providers receive the model name verbatim.

## ChatGPT plan

Use [Sign in with ChatGPT](https://developers.openai.com/siwc/token-sharing-open-source/sign-in) with an eligible account. No API key is needed.

```sh
hx chatsub login personal
hx chatsub login work
hx chatsub status work
hx chatsub models work
export HX_PROVIDER=chatsub HX_CHATSUB_PROFILE=work
hx --model SLUG "review the diff"
hx --resume last "check the tests"
hx chatsub logout work
```

Open the printed link in a browser on the same machine within three minutes. Choose the account
and workspace and approve plan usage. The redirect returns to a temporary port on 127.0.0.1.
Use a separate label for each workspace, even if both have the same email address. Labels take
1–64 letters, digits, hyphens or underscores. Repeating login checks the original registration
and identity. Logout revokes the renewable session and keeps the registration for later sign-in.
Status reports local sign-in state.

To reuse a profile label for another account or workspace, run `hx chatsub forget work` and
then `hx chatsub login work`. Forget attempts to revoke any active refresh token and removes
the local credentials and issued client ID, even after logout. The next login starts with
`dynamic_agent_client`. Other profiles, the host ID and project logs stay in place.
If remote revocation fails, logout and forget still clear local tokens and report an error.
Disconnect hx in ChatGPT Settings to finish revoking access.

Replace SLUG with a listed model. Without a saved or explicit model, hx uses the first visible
entry from that profile’s [model catalog](https://developers.openai.com/siwc/token-sharing-open-source/models-and-inference).
The third column of `hx chatsub models PROFILE` shows whether the account advertises Fast
for each model. `fast=yes` means the catalog lists `priority` or `fast`, `fast=no` means it
lists tiers without either, and `fast=unknown` means it omits tier information.
Choose low, medium, high (default) or xhigh effort subject to the model’s advertised levels.
Resume requires the same profile and registration. Local logs include tool arguments, results
and opaque reasoning items. Treat them as private.

The ChatGPT adapter requests normal priority (`service_tier: "default"`) by default.
Use `hx --priority fast "review the diff"` for one run or `hx config -g --priority fast`
to save [Fast mode](https://developers.openai.com/api/docs/guides/fast-mode). Use
`--priority normal` to switch back. The adapter maps `fast` to
`service_tier: "priority"` and `normal` to `service_tier: "default"`. Fast can consume more plan
allowance. Unless quiet mode is enabled, hx shows the requested priority and the server’s
reported tier on the first reply that includes it and on changes. A reply can report
`default` even when the catalog lists Fast and hx requested it. Measure throughput separately to compare speeds.

The adapter places reusable instructions in the first developer message so they can be cached.
Each ChatGPT conversation sends the same `prompt_cache_key` and matching `Session-Id` header
on successive requests. Workers get their own keys. Resume restores the key from the log
or creates one for an older log. hx still sends the full active history on every request.
[Prompt caching](https://developers.openai.com/api/docs/guides/prompt-caching/) depends on
matching prefixes and server availability. The final usage line includes cache reads in total input.
Subtract cache reads from total input to get uncached input.

The host keeps credentials in `~/.hx-chatsub/` with owner-only permissions. Keep that directory
out of projects and grants. ChatGPT sessions require Landlock. A native helper outside the wall
reads only the selected profile for renewal. Workers use the existing host transport for inference.
Refreshes take a profile lock across processes. The CLI discards ID tokens after verification.

The [preview](https://developers.openai.com/siwc/token-sharing-open-source/preview-limitations)
requires streaming and local replay. hx buffers the stream and executes tools only on a completed response.
Worker request limits still apply. Output allowances are checked against reported usage after generation.
A response can exceed the allowance. The request omits `max_output_tokens`, including when set by an overlay.
There is no hard spending cap. A plan limit stops new inference across the running lead and workers.
In-flight requests may finish. Check [ChatGPT Usage](https://chatgpt.com/settings/usage) before starting again.
hx never switches to a different profile or paid API on failure.

### Optional live smoke test

Only after authorizing the selected profile and deciding to use plan allowance, run this from
a project directory. It lists models internally and makes one inference request without tools
or retries. It prints the text from the completed response.

```sh
HX_PROVIDER=chatsub HX_CHATSUB_PROFILE=work hx --run - <<'LUA'
local body = json.encode({
    model = host.model, store = false, stream = true,
    input = { { role = "user", content = "Reply with exactly OK." } },
})
local status, text = host.post("session", body, { timeout = 60 })
assert(status == 200, text)
for _, item in json.decode(text).response.output do
    if item.type == "message" then
        print(item.content[1].text)
    end
end
LUA
```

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

## Fireworks

Export `FIREWORKS_API_KEY` in your shell and supply an explicit `--model` slug (or save one with
`hx config -l --model ...`). hx reads the environment and leaves dotenv files alone.

```sh
HX_PROVIDER=fireworks hx --model deepseek-v4p1-flash-1214-ultrafast --effort high "review the diff"
HX_PROVIDER=fireworks hx --model kimi-k3p2-flash --effort high "review the diff"
```

Bare model names (without `/`) automatically expand to `accounts/fireworks/routers/<name>`. Full
paths containing `/` (such as `accounts/fireworks/models/...`) pass through verbatim.

The adapter posts stateless requests (`store: false`) to Fireworks' Responses API at
`https://api.fireworks.ai/inference/v1/responses` (override via `HX_FIREWORKS_URL`). It replays
reasoning items (`content` and `summary`) and original function arguments in order, omits `tools`
when no tools are bound (such as tool-less child reviewer calls), and maps `low`, `medium`, `high`,
and `xhigh` (sent as `high`) to `reasoning.effort`.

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
  The ChatGPT adapter also receives `prompt_cache_key` for requests from the conversation loop.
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
