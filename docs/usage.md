# Usage

```
hx [options] [TASK...]              run the agent; without a task, read it from stdin or start a prompt
hx [options] --run FILE [ARGS...]   run a Luau script with the host primitives (FILE - reads stdin)
hx --init [--full]                  write .hx/loop.luau, which starts from the built-in loop (--full: a copy)
hx --workflow NAME [options] [TASK...]  select a skill to lead the session
hx chatsub login|status|logout|forget|models PROFILE  manage a ChatGPT plan profile
hx config [-g|-l] [options]         view or save default options globally (-g/--global) or per project (-l/--local)
hx --help | --version
```

A task is any words at all: `hx run the tests` asks the model. Options go before the task; from the first
word that is not an option on, everything is the task, and `--` ends the options early. After `--run FILE`,
every word goes to the script, even one that starts with `-`. A value can follow its option as the next word or
after `=`: `--ro /opt/sdk` and `--ro=/opt/sdk` are the same (the shell does not expand `~` after `=`).

With a task on the command line, stdin is not read: it stays there for the model's code, which reads a line of
it with `host.input`. Text that goes with an instruction goes on stdin with it:
`{ echo review this change; git diff; } | hx`.

| Option | Meaning |
|---|---|
| `--model NAME` | the model to ask (default `gemini-4-helium`); `carbon`, `argon`, `neon` and `helium` are the Gemini 4 models |
| `--effort LEVEL` | the model's thinking level: `low`, `medium`, `high` or `xhigh` (default `high`), translated by the selected provider. [DeepSeek](providers.md#deepseek) also accepts `minimal`, `max` and `ultra`. Use `max` for its highest effort |
| `--priority LEVEL` | ChatGPT plan only. Request `normal` or `fast` (default `normal`). Other providers ignore saved priority. |
| `--workflow NAME` | activate a [skill](skills.md) for the lead. `rpi` plans and delegates implementation. `review` looks for regressions. `--no-workflow` clears a saved selection |
| `--ro PATH` | also allow reading `PATH` |
| `--rw PATH` | also allow writing `PATH` |
| `--resume LOG` | go on from a conversation saved in `.hx/log/`: `LOG` is the file, by its name there or its path, or `last` for the newest that is not an agent's (see [The loop](loop.md)) |
| `--endpoint NAME=URL` | one more endpoint for `host.post(NAME, body)`, for an extension of your own. Its key is read from `NAME_API_KEY`, upper-cased with `-` as `_` (`my-api` has `MY_API_API_KEY`), taken out of the environment like the other keys and sent as a Bearer token to that URL only. May be given more than once |
| `--keep-env NAME` | keep a secret-looking variable in the environment of commands |
| `--unix-sockets` | before Landlock ABI 9, let commands create unix sockets (see [The wall](wall.md)) |
| `-y`, `--no-sandbox` | run without Landlock; the model is told it is not confined (`--sandbox` turns it back on to override saved config) |
| `--built-in-loop` | run the loop built into hx and leave `.hx/loop.luau` unread. Without it, a `.hx/loop.luau` that does not load stops hx with exit status 2 |
| `-q`, `--quiet` | leave out progress lines; the answer, warnings and errors still show |
| `--no-input` | never prompt: with no task and stdin a terminal, fail instead of waiting |
| `-h`, `--help` / `--version` | print help or the version to stdout |

| Variable | Meaning | Default |
|---|---|---|
| `HX_PROVIDER` | [Provider](providers.md) name. Choose `gemini`, `vertex`, `deepseek`, `fireworks`, `chatsub` or a custom endpoint name | `vertex` if `HX_VERTEX_PROJECT` is set, otherwise `gemini` |
| `HX_CHATSUB_PRIORITY` | ChatGPT priority when no command-line or saved priority is set | `normal` |
| `HX_CHATSUB_PROFILE` | Required [ChatGPT profile](providers.md#chatgpt-plan) for `chatsub`. Use `hx chatsub login PROFILE` first | |
| `DEEPSEEK_API_KEY` | Bearer key for [DeepSeek](providers.md#deepseek) and its [tools](extensions.md#deepseek-tools) | |
| `HX_DEEPSEEK_URL` | Trusted override for sessions and vision | `https://api.deepseek.com/responses` |
| `HX_DEEPSEEK_SEARCH_URL`, `HX_DEEPSEEK_FETCH_URL`, `HX_DEEPSEEK_OCR_URL` | Trusted tool overrides. Each receives the DeepSeek key | `https://api.deepseek.com/v1/tools/` followed by `search`, `fetch` or `ocr` |
| `FIREWORKS_API_KEY` | Bearer key for [Fireworks](providers.md#fireworks) Responses | |
| `HX_FIREWORKS_URL` | Trusted override for Fireworks Responses | `https://api.fireworks.ai/inference/v1/responses` |
| `GEMINI_API_KEY` | API key for Gemini's Interactions API (`https://generativelanguage.googleapis.com/v1/interactions`) | |
| `HX_API_URL` | Optional trusted override for the Gemini Interactions endpoint | `https://generativelanguage.googleapis.com/v1/interactions` |
| `HX_VERTEX_PROJECT` | Google Cloud project ID for Vertex AI | |
| `HX_VERTEX_LOCATION` | Vertex AI location | `global` |
| `HX_VERTEX_TOKEN` | OAuth bearer token for Vertex AI | |
| `HX_VERTEX_BASE_URL` | Optional trusted server override that receives the bearer token | Google AI Platform for the selected location |
| `HX_EXA_URL` | Exa's search endpoint, which the built-in `web` and `exa` extensions search through with `EXA_API_KEY` | `https://api.exa.ai/search` |
| `HX_EXA_CONTENTS_URL` | Exa's contents endpoint, which the built-in `web` extension reads pages through with `EXA_API_KEY` | `https://api.exa.ai/contents` |

The model's words go to stdout and progress lines go to stderr, so `hx "..." > answer.txt` captures the answer.
Exit status: 0 done, 1 the run failed, 2 bad usage or `hx` cannot start here, 130 interrupted (Ctrl-C), 143
terminated. A misspelt option is refused with the closest real one suggested; nothing is sent to the model.

At the prompt, each line is a message and a pasted message of many lines is one message (in a terminal that
supports bracketed paste); Ctrl-C stops the current turn and Ctrl-D leaves.

## Saved defaults (`hx config`)

`hx config` saves default CLI options in `$XDG_CONFIG_HOME/hx/config.json` (`~/.config/hx/config.json` by
default), outside the Landlock wall. Both global (`-g`/`--global`) and per-project (`-l`/`--local`, keyed by the
current directory's canonical path) settings live there, so nothing inside the project can weaken or widen the wall.

```
hx config -l --workflow rpi           # choose a workflow for this project
hx config -g --effort medium -q        # set global defaults
hx config -l --model carbon --no-quiet # override for this project
hx config                              # show global and local config
hx config -g --unset quiet             # remove one key
hx config -l --reset                   # clear local config for this project
```

Precedence is defaults < global < local < command line. List options (`--ro`, `--rw`, `--keep-env`, `--endpoint`)
merge across scopes; scalar and boolean options override. Saved options can be turned off for a
single run or in local config with `--sandbox`, `--no-quiet`, `--input`, `--no-workflow`, `--no-built-in-loop` and
`--no-unix-sockets`. To pass a task whose first word is `config` or `chatsub`, put `--` before it (`hx -- config ...`).

## Migrating saved workflows

Use `--workflow rpi` in place of the former `--rpi` flag. In older config files replace
`"rpi": true` with `"workflow": "rpi"` and `"rpi": false` with `"workflow": ""` in each affected
scope. The old key is no longer recognized. The built-in judge and its submission API have been removed.
Workflow checks run with the agent's permissions. Use a separate evaluator for hidden tests.

## Vertex AI

Run `gcloud auth login` once if needed. From your project directory, try

```sh
HX_VERTEX_PROJECT=my-project HX_VERTEX_TOKEN="$(gcloud auth print-access-token)" \
  hx --model gemini-helium "What can you do in two concise sentences?"
```

The project selects Vertex AI unless `HX_PROVIDER` overrides it. The defaults are `global` and `gemini-helium`.
Use the full model ID to select another model. Short aliases like `helium` still expand to Gemini 4 names.
Vertex ignores `GEMINI_API_KEY` and `HX_API_URL`. The host removes the token from the environment
before running Luau or shell commands. It uses the same token throughout the session. If the token
expires, start hx again with a new token and use `--resume last` if you have a saved conversation.

The built-in loop buffers the JSON stream until the turn ends. It supports text, tool calls and
attachments from `see`. Projects with a full copy of the old loop need to update it to use Vertex.
