# Agents

One model working down a list is slow where the list could be split. `agents` splits it: the session's model, the
**lead**, gives each task to an agent, the agents work at the same time, and the lead gets their reports.

```lua
return agents({
	{ name = "parser", task = "In src/parse.c, make parse_line accept CRLF line ends. ... Check with make test-parse." },
	{ name = "docs", task = "In README.md, document the --strict flag. ..." },
})
```

```
[agent parser: done in 142 s]
Changed src/parse.c: parse_line strips a trailing \r. make test-parse: 14 passed.

[agent docs: done in 38 s]
README.md has a "Strict mode" section.
```

An agent is a model with a conversation of its own. Each run of one is a child process: a fork of hx as it is when
the task is sent (`host.spawn`), so it stands behind the same wall, in the same directory, with the same
functions, extensions and skills, and needs no key passed to it. It runs one turn and sends back its
conversation, which the lead's process keeps. The lead's own conversation holds tasks and reports and none of
the agents' steps, which is what keeps a long job inside its context.

- **The model.** Agents run on `M.agent_model`, which is the lead's own model unless a project names another, or
  a workflow does: under `--rpi` they run on `gemini-4-hydrogen`. Every model is asked through the session's
  endpoint with its key. Their tokens are counted with the session's, on the line of their model.
- **The prompt.** An agent gets the session's system prompt and `M.agent_prompt` after it: that it is one of
  several, to change only what its task gives it, to leave git's index and branches alone, to check its own work
  narrowly, and to end with a report. It knows nothing of the lead's conversation, so the task has to carry what
  it needs; the `agents` line in the tool's description tells the lead so.
- **Sending work back.** A task for a name that already has an agent is the lead's next message in that agent's
  conversation, with everything the agent did still there. A new name is a new agent.
- **Waiting.** The call returns when every agent has reported, or after `M.agent_wait` (270) seconds with the
  reports so far and a line for each agent still at work; `agents()` with no tasks waits again. The wait is short
  on purpose: the lead's next request then falls inside the time the prompt cache is kept, and well
  inside `M.call_seconds`. A report is given once. An agent at work takes no second task until it has reported.
- **How many.** `M.agent_limit` (8) agents work at once; more wait their turn. One run of an agent may take
  `M.agent_seconds` (1800), and is then stopped and reported as stopped, with its conversation intact.
- **What is shared.** Files, and nothing else. What an agent sets in the VM, globals and loaded extensions, is its
  own and gone with its run; what its commands left running is killed when the run ends. Agents write the one
  project directory, and the lead is told to give each task its own files. `write` holds the line where it can:
  it refuses to overwrite a file that changed since the conversation last read or wrote it, and, once agents
  share the directory, a file it never read that was written after its task began. The refusal says to read the
  file first, so it costs a step and loses nothing. `edit` reads the file as it is and replaces one text in it,
  so it carries another's change along rather than undoing it. Commands and `host.write` are not checked: two
  agents that run a formatter over the same file still overwrite each other.
- **Working apart.** `{ name = "x", task = "...", copy = true }` gives the task a fresh copy of the project,
  `NAME-N` in the session's `host.copies` (`~/.cache/hx/copies/PROJECT-XXXXXX`, or `$TMPDIR/hx-copies-XXXXXX`
  when there is no cache directory to write), made as it starts: the files as they stand, build outputs and all,
  without the project's `.git`, any nested one, or `.hx/log`. In their place the copy holds an empty git
  repository, so that tools that read `.gitignore`, `rg` and `git ls-files` among them, see the project's rules;
  the patch is made apart from it. The copy is on disk, not in `/tmp`, and made with `cp --reflink=auto`, so on
  btrfs or XFS it takes no time and no space until a file changes. The agent runs there behind a narrower wall,
  `host.spawn` with a `cwd`, with a `$TMPDIR` of its own: the project is out of its reach, to read or write, so a
  tool set up before the copy that still points at the project, a build directory, a virtualenv's scripts or an
  editable install, fails with Permission denied rather than quietly running the lead's code;
  `M.agent_copy_prompt` tells it so. Its report ends with its change as a patch, `NAME-N.patch` beside the copy,
  against the copy as it was made; the lead takes it with `git apply` or leaves it, so agents can try ideas that
  compete or write the same files. What git ignores and `.hx` stay out of the patch, unless git tracks the file
  anyway, and the report names each file the agent changed that the patch leaves out. The copy is then removed,
  and each task starts from a fresh copy of the project as it then stands, so work sent back finds the agent's last
  change only if the lead applied it, and `write` refuses to overwrite a file the new copy holds changed until the
  agent reads it again. An agent works in a copy, or in
  the project, as its first task set, for good: a task that asks for the other way is refused, since its
  conversation is about the place it worked. The first copy of a session hashes the project; later ones reuse
  what it learned and hash only what changed. The copies go when `hx` ends, killed or not, and a later session
  clears any that a machine that went down left.
- **The report.** Under its `[agent NAME: done in N s]` line a report names the files the agent wrote with
  `write` and `edit`, up to `M.agent_wrote_listed` (20), and, when the project has `.hx/`, the file its whole
  conversation is saved in. The lead reads that file when a report leaves out what it needs, rather than
  sending the agent back to say it again.
- **What an agent lacks.** It has no `agents` function, so agents do not multiply, and no `submit` under
  `--judge`: the lead submits, and only while no agent is at work, so that their edits and CPU use stay out of
  the measure; while a verdict is owed, `agents` starts no task. When the judge has CPUs of its own (`cpus` in
  its kit), only agents in the project hold up a submission, and agents start while a verdict is owed. Its words go to stderr as progress lines headed by its name, `[parser] bash make
  test-parse`, and only the lead's words are the answer on stdout.
- **Stopping.** `agents({ { name = "parser", stop = true } })` stops one agent's run (`host.stop`): what it
  started is killed, its report says it was stopped, and it has the conversation it had before that task. One
  that was still waiting for a place is taken off the list. Ctrl-C reaches the agents as it reaches hx, and each ends its run; an agent stopped that way keeps
  the conversation it had before the task. When hx exits, every agent still at work is killed with what it
  started. A lead that answers while agents are at work would end them that way, so that reply is withheld and it is
  told once; its next answer stands.

## The rpi workflow

`hx --rpi TASK` runs the task by **rpi**: research, plan, implement. The lead is Gemini 4 Carbon, unless `--model`
names another, and its agents are Hydrogen's (`M.workflow_agents.rpi`), as Google's guidance for Carbon has it: the
expensive model reads, decides and judges, and the cheap ones type.

1. **Research.** The lead reads the code the task touches, and runs the project's build and tests once to know
   where it starts. It changes nothing.
2. **Plan.** It splits the change into tasks that each own their files, fixes the seams between them itself
   (names, arguments, formats), orders what depends on what, and gives each task a check narrow enough to run
   while the others are half way.
3. **Implement.** It sends a round of tasks with one `agents` call. Each task names the goal, the files, the
   seams, what the lead learned that the agent would otherwise look up again, and the check.
4. **Verify.** It reads the whole diff against the plan and runs the whole build and tests itself. What fails
   goes back to the agent that wrote it, under its name, with the failing output; then it verifies again.

The procedure is a skill, `rpi`, built into hx (`lua/skills/rpi/SKILL.md`). `--rpi` puts its text into the lead's
system prompt, so it holds for every message of the session, is cached with the prompt and outlasts a compaction;
the agents' prompt does not carry it. Without the flag the skill is listed like any other, and a session on any
model follows it when asked: `hx "use the rpi skill to ..."`. A project's own `.hx/skills/rpi/SKILL.md` takes its
place in both cases, so a project can say how its own work is to be split and checked.

`--rpi` is one case of a **workflow**: a skill that leads the whole session rather than one the model picks.
`M.workflow` names it (`host.workflow`, which is `"rpi"` with the flag), and a project's `.hx/loop.luau` can set
it to any skill, to start every session there under that skill. A workflow whose skill is missing stops hx
rather than running without it.
