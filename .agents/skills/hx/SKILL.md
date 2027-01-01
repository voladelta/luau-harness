---
name: hx
description: Use, extend or change hx, the Luau coding-agent host: invoke hx or workflows, script with hx --run, coordinate workers or swarms, add .hx/ extensions, skills or loop overrides, or build and test hx source.
---
# hx

hx is a single-project coding-agent host: a Luau VM, one tool (`lua`), a Landlock wall, and a Luau loop extended through files under `.hx/`.

Two vantage points share `.hx/`:

- **Outside** (shell or external agent): invoke `hx` as a CLI command.
- **Inside** (the model hx runs): write Luau in `lua` using `run`, `bash`, `read`, `write`, `edit`, `see`, `skill`, `ext`, `ctx`, and (lead-only) `agents`, `agent`, `wait`, plus `ask_access` when stdin is a TTY with the sandbox on and `--no-input` unset. Child commands lack the API key, so delegate to other model conversations with `agents` or `agent` instead of nested `hx TASK`.

## Route by need

When this skill is loaded from disk (such as `.agents/skills/hx/` or `~/.claude/skills/hx/`), read one or more sibling files under `references/` matching your task. When loaded as the built-in `skill("hx")` inside hx (header says `built into hx`), `references/` is not in the project directory: use **Core contracts** below, `host.default_loop`, `host.extensions`, `host.skills`, `host.initializers`, and `hx --help`.

| Need | Artifact / action | Takes effect | Reference |
|---|---|---|---|
| Run hx from a shell, pick providers/models/effort, grant wall paths, resume logs, or save `hx config` | `hx` CLI / `hx config` | immediately | [references/cli.md](references/cli.md) |
| Coordinate parallel workers (`agents()`, `agent()`/`wait`, `copy`/`fork`/`workspace`) or `rpi`/`board`/`climb`/`_swarm` workflows | `agents`, `agent`, `--workflow` | immediately | [references/agents.md](references/agents.md) |
| Reusable code chore | `.hx/ext/NAME.luau` | next `ext("NAME")` | [references/extending.md](references/extending.md) |
| Reusable text procedure or workflow initializer | `.hx/skills/NAME/SKILL.md` (+ optional `init.luau`) | next `skill("NAME")` / `--workflow` | [references/extending.md](references/extending.md) |
| Always-loaded project notes | `.hx/prompt.md` | next session | [references/extending.md](references/extending.md) |
| Persistent function, tool, hook, setting, or in-process sub-agent | `.hx/loop.luau` (`hx --init`) | next session | [references/loop.md](references/loop.md) |
| Confined script with no model or direct `host.*`/`json.*` calls | `hx --run FILE [ARGS...]` | immediately | [references/scripts.md](references/scripts.md) |
| Host primitive, wall rule, provider, or built-in | hx C++/Luau source | after rebuild | [references/contributing.md](references/contributing.md) |

## Core contracts (for built-in `skill("hx")` without `references/`)

- **Extension** (`.hx/ext/NAME.luau`, `[A-Za-z0-9_-]+`): line 1 is a `--` summary comment shown in future prompts (add `--!strict` on line 2); return a table of functions; call `ext("NAME").fn(...)`. Prefix `_` for unlisted helpers. Verify by calling it.
- **Skill** (`.hx/skills/NAME/SKILL.md`): YAML frontmatter `name` and `description` (<= 250 chars), plus optional `disable-model-invocation: true` and sibling scripts/docs. Add `init.luau` returning `function(M)` for `--workflow NAME`. Verify with `skill("NAME")`.
- **Loop overlay** (`.hx/loop.luau`): start with `local M = host.load(host.default_loop, "=loop")()`, modify `M.*` settings, hooks (`M.before_turn`, `M.before_finish`, `M.agent_before_finish`, `M.checks`), or `M.functions`, and `return M`. Inspect `host.default_loop` before editing; verify it loads and returns a table with `type(M.main) == "function"`.
- **Delegation (lead-only)**: `agents({ { name = "x", task = "..." } })` runs parallel workers (add `copy = true` for isolated patch workers, `fork = true` for lead-history snapshots, or `workspace`/`artifacts`/`allowance` for staged budgets). Use `agent(name, opts):send(task)` with `wait.any`/`wait.all` for handles.
- **Scripts**: `hx --run FILE [ARGS...]` (`-` for stdin) exposes `host.*` and `json.*` with args in `host.args`; load sibling files via `host.load(host.read(path), "=" .. path)()`; return `{ main = fn }` for an explicit exit status.

## Guardrails

- **Version `.hx/` selectively**: commit intentional config (`ext/`, `skills/`, `prompt.md`, `loop.luau`), leaving runtime state (`log/`, `board/`, `climb/`, `swarm/`) untracked.
- **Outside runs**: start from a clean git checkpoint (ask before committing unrelated user edits), because hx writes files without confirmation. For untrusted inputs, run hx in a fresh clone and pull commits back, since `.git/hooks` and `.git/config` stay out of `git diff`.
- **Keep the Landlock wall active**: use `--sandbox` to override a saved `-y`, and pass `--no-sandbox` only on explicit user request.
- **Verify every artifact**: call a new extension, load a new skill, load-check `.hx/loop.luau`, run a script, and verify worker diffs/tests before reporting.
