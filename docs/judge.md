# The judge

An agent asked to make a number go up will sometimes make it only look higher: it skips the slow case, moves the
timer, or just says it won. So with `--judge KIT` the model only proposes. A judge that it can neither read nor
change measures each change against the best version so far, the **champion**, and keeps only what it confirms.
The idea is [Thermite](https://github.com/iammrduncan/thermite)'s, cut down to one machine and one process.

```
hx --judge ~/kits/primes "make 'python3 primes.py N' fast for large N, keeping every answer right"
```

A **kit** is the judge's half of the project, a directory with up to four files:

| File | Does |
|---|---|
| `run` | required, executable. Runs in a fresh copy of the built candidate and is timed by hx from outside; it exits 0 when it worked. `HX_JUDGE_SEED` holds a number that is new for each pair and the same for both of its runs, so a run that makes its inputs from it meets inputs no submission was written for |
| `build` | optional, executable. Runs once per candidate before any run, untimed, at the same path the runs use, so a build that records where it is still runs |
| `check` | optional, executable. Runs as `check DIR` after each run, in the kit's directory, with the run's `HX_JUDGE_SEED`, where `DIR/.judge/stdout` is what the run printed. A candidate run beside the champion is checked as `check DIR REF`, where `REF` is the champion's run of the same pair, so a check can hold the candidate to the champion's output and needs no answers of its own. The starting point, a first champion and the champion's run of each pair are checked with `DIR` alone, so a check that compares must pass a run it has nothing to compare with, and score it the same way: one that scores a candidate's run and not the champion's, or the other way round, makes the trial `invalid`, since the output a candidate leaves can do that, and the verdict says which side had no score. Links in `DIR` and `REF` are removed first, so the run cannot point the check at the kit, and the check does not start in `DIR`, so a module or file the candidate left there is not taken for the check's own. It exits 0 when the output is right. A number on its last line is the score: positive, and higher is better; without one, the measure is the run's time. What it prints when it fails goes to the model, unless `blind` is on |
| `kit.json` | optional: `{"runs": 5, "margin": 0.02, "timeout": 600, "blind": false}`: pairs per round (1 suits a score that does not vary), the smallest relative gain that counts, the seconds one build, run or check may take, and whether the model hears verdicts without numbers and without the candidate's or the check's words, so that it cannot fit what the kit holds back by reading them. `allow` and `deny`, lists of path patterns, limit what a submission may change, as the first step below says. `cpus`, a whole number, gives the judge CPUs of its own, as the paragraph after the steps says. An unknown key or a wrong type stops hx before the model is asked anything |

The model gets one more function, `submit(note?)`, and a paragraph in its prompt that says how judging works.
Before the model begins, the judge copies the project and measures it as it is. That is the first champion; if it
does not pass, the first submission that does is. Each submission then goes through the same steps:

1. **Copied.** The judge copies the project as it stands, without `.hx` and without any `.git`, so the files of a
   repository nested in it are in the patch like the rest, and writes its patch. With `allow` in `kit.json`, every
   path the patch changes must match one of its patterns, and with `deny`, none may match one of its; otherwise the
   trial is `invalid` and nothing is built, and the verdict names the paths, blind or not, since they are the
   model's own. A pattern is relative to the project: `src/` is everything under `src`, `*` and `?` match within a
   name, `**`, alone between slashes, matches any number of directories, and a pattern with no `/` matches a name
   at any depth, as in `.gitignore`: `*.log` is every log file. Every file counts, ones git ignores too, so build
   output left in the project must match the rules as well. The model is told the patterns. The rules judge the
   patch: what git does not record, such as an empty directory, is built as it is, and a
   run can still change any file in its copy, so a check should not trust a file in `DIR` that the candidate could
   have written.
2. **Built**, by the kit's `build`, if there is one. A build that fails is `broken`.
3. **Screened.** The candidate and the champion run in pairs, each pair in a random order, and each run in a fresh
   copy of its build. A run or check that fails is `invalid`. The change is better when the median pair favours it
   by more than the margin, and all pairs but one favour it at all. Otherwise it is `no different` or `worse`.
4. **Confirmed.** A change that looks better is measured again in fresh pairs and judged on those alone: `win`, or
   `not confirmed`.

A trial the judge cannot finish through no fault of the submission, such as a champion that stops passing, is an
`error`; one that the end of the session cuts short is `stopped`. The judge takes one submission at a time. One
can take longer than a `lua` call allows (`M.call_seconds`, 600): `submit` then says the judge is still measuring,
and `submit()`, with no note, waits for the verdict; a new note is refused until it comes. A note is refused
too while agents are at work, and `agents` starts no task while a verdict is owed, so that their edits and CPU use
stay out of the measure.

With `cpus` in `kit.json`, the judge runs on CPUs of its own: at least that many, rounded up to whole cores so
that no hyperthread is shared, taken from the highest-numbered end, with at least one core left for the session.
On a machine with cores of more than one speed, told apart by `cpu_capacity` or else `cpuinfo_max_freq` in
`/sys/devices/system/cpu`, a core less than 0.9 times as fast as the next faster one starting another kind, the
judge's cores all come from the fastest kind that holds them with a core to spare, so that a run is timed on one
kind of core; only when none does are kinds mixed, and the judge says so.
When the machine has more than one L3 cache, as a multi-chiplet or multi-socket one does, the session also keeps off
every CPU that shares an L3 cache with the judge's, as long as that leaves it one; those CPUs go unused. hx pins
itself, and everything it starts, to the rest, and neither side can change its CPUs again: a request for others
is answered yes and changes nothing, so `taskset` and thread pinning still run. A candidate cannot reach for more
cores than the champion had, and the session's own work stays out of the timing. The judge says which CPUs it
holds, and whether its L3 cache is its own; when a CPU's L3 cache cannot be read, it says the two may share one.
What the two sides still share is memory bandwidth and, on one socket,
the power budget; partitioning those takes root (resctrl). A kit that asks for more than the machine can spare
stops hx before the model is asked anything. Then agents may start
while a verdict is owed, and only agents that work in the project hold up a note: one given `copy = true` works
apart ([agents](agents.md)) and may go on while the judge measures. When the session ends, hx prints a summary with the champion's
measure and the start's. The judge's state directory, `$XDG_STATE_HOME/hx/judge/PROJECT-TIME-XXXXXX`
(`~/.local/state` by default), keeps `ledger.jsonl` (every trial: its note, verdict, each pair's measures and
seed, and the seed of a run that failed), `champion.patch` and `trials/N.patch` for every trial, whatever its
verdict. A patch is against the start, from
git, so it carries binary files, links and modes: `git apply` takes it in the project.

The walls are what make the verdicts worth having:

- **The judge is its own process.** hx forks it before the agent's wall goes up. It confines itself to reading the
  project and the kit and writing its state directory; the agent's wall leaves out the kit and the state
  directory, and hx refuses a kit or state directory inside a path the agent can read. It does not stop you
  handing the agent part of the kit with `--ro`. The two talk over
  one socket, a line each way, through `host.judge`. The agent sends only a note; the judge copies the project
  itself.
- **The candidate cannot read the kit's other files.** `build` and `run` run behind a narrower wall still: their
  copy of the candidate, the system directories and the `--ro` and `--rw` paths. Only the script being run is
  copied in, so `check` and whatever else the kit holds stay out of reach. `check` reads the kit, the run's copy
  and the `--ro` paths, not the `--rw` ones, and writes nothing that lasts. What a failed build or run printed
  goes to the model only from the file hx sent it to: a link left in that file's place is not read.
- **The judge runs nothing the model can write.** Its own commands and `check` cannot run a file in the project,
  in a run's copy or under a `--rw` path, whether it is named outright, found on `PATH` or reached through a link.
  The wall cannot open a directory and close part of it, so a `--ro` path or a system directory that holds the
  project or a `--rw` path runs nothing for them either: give a toolchain `check` needs a `--ro` path of its own.
  `build` and `run` are the candidate's, and run whatever the candidate's wall holds. What `check` hands to an
  interpreter itself, `sh "$1/fix.sh"`, is the kit's to answer for.
- **The judge's paths stay where they were.** It takes each `--ro` and `--rw` path as hx found it before the agent
  began: one named through a link is held to where the link led then, and one that lies in the project or under
  another `--rw` path is left out, since the model could put something else in its place and the agent's own wall
  holds it already.
- **The judge finds no program where the model can write.** Its `PATH`, and with it that of `build`, `run` and
  `check`, keeps only the absolute directories that lie outside the project and the `--rw` paths and are not
  reached through a link there; hx stops before the agent begins when none is left. Without a `PATH` it
  starts from the one a shell searches then, `/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin`.
  Otherwise a `tar` the model left in `node_modules/.bin` would run as the judge, with the kit in reach. A kit
  that wants a program from the project names it in the candidate's copy: `./node_modules/.bin/tsc`, or
  `PATH=$PWD/node_modules/.bin:$PATH` in `run`.
- **A candidate leaves nothing running.** What a build or run started dies when it ends, so no process of the
  candidate's can slow the champion's runs or write into an output after the run.
- **The judge is built into hx** (`lua/judge.luau`). A project's loop can change everything about the agent, but
  not the judge.

Limits: the candidate's code can read `run` and what it reads, so keep answers in `check`. Candidates are not cut
off from the network or from SysV IPC, so a helper the agent leaves running can carry results between runs, and
the agent can lower the priority of the judge's runs. A check that accepts a wrong answer lets it win, so try a
kit on the unchanged project and on a known-bad change before trusting it.
