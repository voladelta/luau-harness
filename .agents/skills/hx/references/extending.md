# Extensions, skills, and project notes

## Project extensions (`.hx/ext/NAME.luau`)

`NAME` uses letters, digits, `_`, and `-`. Line 1 is a `--` comment stating what the module does and how to call it (the only line future sessions see in the system prompt); put `--!strict` on line 2. Return a table of functions.

```lua
-- counts TODO comments per file: count(dir) -> text
--!strict
return {
	count = function(dir: string): string
		local res = host.sh({ "grep", "-rc", "TODO", "--", dir })
		if res.code ~= 0 and res.code ~= 1 then
			error(res.out, 0)
		end
		local lines: { string } = {}
		for _, line in ext("text").lines(res.out) do
			if line ~= "" and not ext("text").ends(line, ":0") then
				table.insert(lines, line)
			end
		end
		return #lines > 0 and (table.concat(lines, "\n") .. "\n") or ""
	end,
}
```

- Call as `ext("NAME").count("src")`. Editing the file reloads it automatically on the next `ext("NAME")` call.
- Extensions see the same functions as the model's `lua` code (through read-only views), keep their own globals, and send `print` output into the tool result.
- Report failure with `error(message, 0)`. Return strings or tables; tables render as JSON unless their metatable defines `__tostring`.
- Names starting with `_` are private helpers omitted from the system prompt, still loadable via `ext("_helper")`. Built-in extensions always load their bundled `_` helpers even if `.hx/ext/_name.luau` exists.
- For authenticated external APIs, start hx with `--endpoint tickets=https://tickets.example/api/search` and `TICKETS_API_KEY` in the shell, then call `host.post("tickets", json.encode(payload))` inside the extension so keys never enter Luau (endpoint names: lowercase `[a-z0-9_-]`, starting with a letter, <= 40 chars; key env uppercases `-` to `_`).

### Built-in extensions

A project file of the same name overrides any public built-in extension.

| Group | Modules | Notes |
|---|---|---|
| Always available | `bytes`, `text`, `path`, `csv`, `data`, `search`, `http` | `csv.load` and `data.load` cache read-only tables by file revision; `search.files`/`grep` respect `.gitignore` |
| `EXA_API_KEY` set | `web`, `exa` | `web.search`/`fetch` for fast lookups; `exa.deep` for multi-step grounded research |
| `DEEPSEEK_API_KEY` set (any provider) | `ds_search`, `ds_fetch`, `ds_ocr`, `ds_vision` | `ds_search.search(query, count?, need_content?)`, `ds_fetch.fetch(url)`, `ds_ocr.recognize(path, purpose?)`, `ds_vision.describe(path, question?)` |

### Verify an extension

Inside a session, call `ext("NAME").fn(...)` directly. From outside:

```
echo 'local loop = host.load(host.default_loop, "=loop")() print(loop.ext("NAME").count("src"))' | hx -q --run -
```

## Skills (`NAME/SKILL.md`)

hx searches skill directories in priority order, and the first match wins:

1. `.hx/skills/`
2. `.agents/skills/`
3. `.claude/skills/` (shared with Claude Code)
4. `~/.agents/skills/` and `~/.claude/skills/` (when opened with `--ro`)
5. Built-in skills (`hx`, `rpi`, `review`, `context`, `climb`, `board`)

```
---
name: release-notes
description: Write release notes from the git log. Use when asked for release notes or a changelog entry.
---
Group commits by area, newest first. Run scripts/authors.sh for the credits line.
```

- Keep `description` within 250 characters (hx's listing limit) and name both what the skill does and when to load it.
- hx parses `name`, `description`, and `disable-model-invocation: true` (omits from prompt/list while keeping `skill("name")` callable) and ignores other frontmatter fields.
- Place scripts and reference docs beside `SKILL.md`; `skill("name")` lists them by path from the project so the model can `read` or run them. Calling `skill()` with no name—or an unknown name—lists available skills.
- A project skill replaces a built-in skill completely, including its initializer.
- **Verify a skill**: call `skill("NAME")` inside a session, or from outside run `echo 'print(host.load(host.default_loop, "=loop")().skill("NAME"))' | hx -q --run -` and check the header, listed files, and body.

## Workflow initializers (`init.luau`)

Selecting a skill with `hx --workflow NAME` or `M.workflow = "NAME"` keeps its instructions in the lead prompt across compaction and runs an optional `init.luau` beside `SKILL.md` once per lead startup (`skill("NAME")` reads text only and runs no initializer).

`init.luau` returns `function(M)` to configure defaults, compose checks, or replace the main loop:

- Set `M.default_model` (overridden by CLI/config `--model`) and `M.agent_model`.
- Compose finish checks with `M.before_finish = M.checks(M.before_finish, check)`.
- Set `M.workflow_main = function() return swarm.bind(M).main(spec) end` for a host-driven `_swarm` workflow.
- **Verify an initializer**: load `M = host.load(host.default_loop, "=loop")()`, call `assert(host.load(assert(host.read(init_path)), "=" .. init_path))()(M)`, and assert the expected `M.*` fields changed.

## Project notes (`.hx/prompt.md`)

Put only stable, static project instructions in `.hx/prompt.md` (build commands, repo conventions) to preserve prompt caching. Verify it appears in a fresh session with `echo 'assert(host.load(host.default_loop, "=loop")().system_prompt():find("EXPECTED", 1, true)) print("prompt ok")' | hx -q --run -`.
