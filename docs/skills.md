# Skills

A skill is instructions for one kind of task, in the [Agent Skills](https://agentskills.io) format: a directory
with a `SKILL.md` whose front matter gives a `name` and a `description` of when to use it, plus whatever scripts
and references the text points to. Extensions are code the model calls; skills are text the model reads.

```
---
name: release-notes
description: Write release notes from the git log. Use when asked for release notes or a changelog entry.
---
Group commits by area, newest first. Run scripts/authors.sh for the credits line.
```

hx looks in `.hx/skills/`, `.agents/skills/` and `.claude/skills/` in the project, then `~/.agents/skills/` and
`~/.claude/skills/`, then among the skills built into it (below), and the first skill of a name wins. The two in your home directory are outside the wall, so
they are found only when you open them: `hx --ro ~/.claude/skills "..."`. A skill with
`disable-model-invocation: true` is left out of the prompt and of the list, but still loads by its name. Other
fields, such as `allowed-tools`, `model` and `hooks`, are ignored: there is one tool, and the wall is the same for
everything.

The system prompt lists each skill with its description when there are at most `M.skill_index_full` (30) of them, and
names only once there are more than 30. The list is made once per run, so it does not upset the prompt cache. The model loads a skill
from its code:

| Call | Returns |
|---|---|
| `skill("release-notes")` | the text after the front matter, headed by the skill's directory and its other files by their paths from the project (up to `M.skill_files_shown`, 30), so a script the skill names can be run as it is listed; the work itself stays in the project directory. An exact name wins first; otherwise case, `-`, `_`, `.` and spaces do not matter, so `skill("Release_Notes")` is the same call, and an ambiguous normalized match raises with both paths |
| `skill()` / `skill("changelog")` | with no name, or when no skill has that name: the skills as `name: description` lines, up to `M.skill_listed` (50) and then how many more, for the model to pick one (an unknown name raises with that list). There is no fuzzy search: the model reads descriptions better than a score would |

Scripts in a skill run through `bash`, inside the wall like any other command. A skill in the project can be
written by the model, and a skill in a repository you cloned is text from whoever wrote it, like its README.

## Built-in skills

The built-in skills are `hx`, `rpi`, `review`, `context`, `climb` and `board`. A project skill of the same name replaces the entire
built-in skill, including its initializer. The build embeds `lua/skills/NAME/SKILL.md` and its optional
`init.luau`. See [Agents](agents.md) for the RPI workflow, [Climb](climb.md) for the hill-climbing workflow and
[Board](board.md) for the peer message board workflow.

## Workflows

`hx --workflow NAME TASK` selects a skill for the lead. A project can also set `M.workflow` in its loop.
The selected skill's instructions stay in the lead prompt across compaction. Reading a skill with
`skill(NAME)` only returns text. Only the selected workflow runs code.

An optional `init.luau` in the selected directory returns a function of the loop table. It runs once
per lead process after the project overlay loads and before prompts and conversations are built.
A missing or ambiguous skill, a broken initializer or an initialization error stops startup.

```lua
return function(M)
    M.default_model = M.default_model or "gemini-4-carbon"
    M.agent_model = M.agent_model or "gemini-4-helium"
    M.before_finish = M.checks(M.before_finish, function()
        local result = host.sh("make check", { timeout = 60 })
        if result.code ~= 0 then
            return "Check failed. Review the output and fix the failure.\n" .. result.out
        end
        return nil
    end)
end
```

A model selected on the command line or in config takes precedence over `M.default_model`. The
initializer has the same access as the project loop. Its checks run inside the project's wall.
A permission restart loads the workflow again. Keep durable evidence in files when needed.
To replace the lead turn loop entirely (for example, to drive a predefined host-routed workflow
with `_swarm`), set `M.workflow_main = function() ... return 0 end` inside `init.luau`.

## The hx skill

`hx` is on using and extending hx itself: starting it from a shell, scripts with `--run`, agents and
the rpi workflow, and what to make for which need, from an extension or a skill to a function or a sub-agent in
`.hx/loop.luau` to a change in hx's source. The prompt's paragraph on extending hx points to it, because a model
that is not pointed there takes that paragraph for all there is to know and loads nothing.

Its router is `.agents/skills/hx/SKILL.md` with detailed references beside it under `.agents/skills/hx/references/`. To install the full skill for Claude Code everywhere, copy the skill directory from this repository:

```
cp -r .agents/skills/hx ~/.claude/skills/hx
```

`SKILL.md` alone is also compiled into the binary as `host.skills.hx` (with inline core contracts for built-in `skill("hx")` when `references/` is not on disk), and can be written out from any project directory:

```
mkdir -p ~/.claude/skills/hx
echo 'print(host.skills.hx)' | hx --run - > ~/.claude/skills/hx/SKILL.md
```
