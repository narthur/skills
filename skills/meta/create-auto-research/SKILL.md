---
name: create-auto-research
description: "Set up auto research in a repo for a metric such as build time, bundle size, test duration or query count. Use when asked to set up auto research, autoresearch, or an optimization loop for a metric."
---

# Create Auto Research

Writes a project skill into the current repo. The project skill runs the experiments; this skill only sets it up, so the measurement is fixed and committed before any experiment runs.

What gets written, to `.claude/skills/<name>/`:

| File | Source |
| --- | --- |
| `scripts/experiment.sh` | `template/experiment.sh`, copied **unchanged**. It is tested here (`test/test-experiment.sh`; run it under both `bash` and `/bin/bash` after changing the runner) and holds all the logic: the protected-file check, the check command, averaging, the keep/revert rule, trailers, history and the report. Run it with `help` for its interface. |
| `scripts/measure.sh` | Written fresh for this project. One measurement per call: prints `name=value` lines on stdout, each name once (names `[A-Za-z_][A-Za-z0-9_]*`, plain numbers; other lines are ignored and reported), everything else on stderr, and exits nonzero on failure. Keep its stderr short: it is printed on every measurement. `template/measure.example.sh` shows the shape. |
| `auto-research.conf` | `template/auto-research.conf`, filled in. Its comments define every setting. |
| `SKILL.md` | `template/SKILL.md.tmpl`, with every `{{...}}` filled. |

## Procedure

Ask each step's questions one at a time, with a recommended answer.

1. **Metric.** What to optimize, and which direction is better. Name the skill after it, as a verb plus the metric: `optimize-build-time`, `reduce-bundle-size`, `cut-test-duration`.
2. **Scan.** Read how the metric is produced, then look for ways an optimizer could win the metric while making the project worse, and for things measuring could harm. Examples: a build that fetches from someone else's servers, paid API calls, shared databases, output that shrinks by dropping content, a cache whose clearing loads an outside service. Propose guards (`name:direction:limit`, plus what each protects against) and PROTECT paths (instrumentation the measurement depends on). Where a risk found here makes measuring something directly harmful, also propose a stand-in metric, as in step 3.
3. **Side effects.** Ask what measuring must not do: hit external services, spend money, touch shared data, take too long. When a limit rules out measuring something directly, propose a stand-in. In the example this skill came from, warm-cache build time was the main metric, and fetch-call count stood in for cold-cache time, because cold builds loaded a third party's servers.
4. **Check command.** The command that proves the project still works: tests, typecheck, build. An empty `CHECK_CMD` is allowed only when the project truly has no checks. Say so when you write it.
5. **Profiling.** Choose the profiling command for this metric, and confirm it runs. Examples: `--cpu-prof`, a bundle analyzer, the build tool's timing flag, `EXPLAIN ANALYZE`. The project skill profiles at the start of every run and chooses experiments from that profile.
6. **Write `measure.sh`, the conf and the instrumentation.** If a guard needs a counter in the code, add it behind an env var so normal builds are unaffected, and list its file in PROTECT. `measure.sh` must obey every limit from step 3. Gitignore every file CHECK_CMD and measure.sh leave behind: `start` and `run` refuse an untracked file. Run both where the project skill will run, such as a sandboxed Claude Code session, and handle failures that happen only there inside measure.sh and CHECK_CMD (for example, a test runner's file watcher hitting a file-handle limit and needing polling). That way the baseline already includes these fixes, and no experiment can count one as a speedup.
7. **Calibrate.** Run `.claude/skills/<name>/scripts/experiment.sh calibrate 10` (it runs CHECK_CMD first and stops with exit 4 if that fails; it ignores RUNS and NOISE, so any placeholder values do). Show the spread and the suggested values. Write them in only once approved. A guard limit below its `noise@RUNS` will revert good experiments on noise. Also tell the user what a run costs: at most `RUNS × (experiments + 1)` measurements (fewer when a limit-0 guard regresses and `run` stops early) plus one check per experiment and one each for calibrate and start, and multiply any side effect from step 3 by that.
8. **Write `SKILL.md`** from the template.
9. **Commit** the generated skill to a branch, `add-<name>-skill`. `start` refuses an uncommitted skill, because the protected-file check compares each experiment against the baseline commit `start` makes on top of it.
10. **Dry run.** Run `.claude/skills/<name>/scripts/experiment.sh start`, which creates its own branch. Confirm the baseline prints every metric. Then `git switch add-<name>-skill` and delete the dry-run branch. Don't push.

Afterwards, tell the user how to start a run (invoke the new skill, optionally with a number of experiments). Also tell them to merge each run's branch with a merge commit, because a squash merge deletes the per-experiment records.
