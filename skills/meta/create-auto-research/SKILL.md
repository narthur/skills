---
name: create-auto-research
description: "Set up auto research in a repo for a metric such as build time, bundle size, test duration or query count. Use when asked to set up auto research, autoresearch, or an optimization loop for a metric."
---

# Create Auto Research

Writes a project skill into the current repo. The project skill runs the experiments; this skill only sets it up, so the measurement is fixed and committed before any experiment runs.

What gets written, to `.claude/skills/<name>/`:

| File | Source |
| --- | --- |
| `scripts/experiment.sh` | `template/experiment.sh`, copied **unchanged**. It is tested here (`test/test-experiment.sh`; run it under both `bash` and `/bin/bash` after changing the runner) and holds all the logic: the protected-file check, the setup and check commands, measuring in pairs, the keep/revert rule, trailers, history and the report. Each verdict is also appended to `history.tsv` in the skill's folder, which `start` creates; `history` and `report` read it, so the record survives a squash merge (`docs/adr/0003-auto-research-history-file.md`). The rule's design and reasons are in the narthur/skills repo, `docs/adr/0001-auto-research-keep-rule.md`. Run it with `help` for its interface. |
| `scripts/measure.sh` | Written fresh for this project. One measurement per call: prints `name=value` lines on stdout, each name once and the same names on every call (if two measurements of the same code print different names, `start` or `run` stops with exit 5; an experiment may add or drop a metric that is not judged; names `[A-Za-z_][A-Za-z0-9_]*`, plain numbers; other lines are ignored and reported), everything else on stderr, and exits nonzero on failure. Keep its stderr short: it is printed on every measurement. `template/measure.example.sh` shows the shape. `run` also measures the reference by checking out the previous commit's files in place, so measure.sh must not depend on anything an experiment commit can't change back, other than untracked state SETUP_CMD rebuilds from the tracked files. |
| `.gitattributes` | `template/gitattributes`, copied **unchanged**. It merges `history.tsv` with union, so two runs' appended lines don't conflict. |
| `auto-research.conf` | `template/auto-research.conf`, filled in. Its comments define every setting. |
| `SKILL.md` | `template/SKILL.md.tmpl`, with every `{{...}}` filled. |

## Procedure

Ask each step's questions one at a time, with a recommended answer.

1. **Metric.** What to optimize, and which direction is better. Name the skill after it, as a verb plus the metric: `optimize-build-time`, `reduce-bundle-size`, `cut-test-duration`. Also ask for `MIN_GAIN`: the smallest gain worth keeping, in the metric's units. Recommend 0, which keeps any gain the pairs show is real; a larger value is a question of worth, such as "under 0.1 s isn't worth a more complex config".
2. **Scan.** Read how the metric is produced, then look for ways an optimizer could win the metric while making the project worse, and for things measuring could harm. Examples: a build that fetches from someone else's servers, paid API calls, shared databases, output that shrinks by dropping content, a cache whose clearing loads an outside service. Propose guards (`name:direction:limit`, plus what each protects against) and PROTECT paths (instrumentation the measurement depends on). Where a risk found here makes measuring something directly harmful, also propose a stand-in metric, as in step 3.
3. **Side effects.** Ask what measuring must not do: hit external services, spend money, touch shared data, take too long. When a limit rules out measuring something directly, propose a stand-in. In the example this skill came from, warm-cache build time was the main metric, and fetch-call count stood in for cold-cache time, because cold builds loaded a third party's servers.
4. **Check command.** The command that proves the project still works: tests, typecheck, build. An empty `CHECK_CMD` is allowed only when the project truly has no checks. Say so when you write it.

   Then ask what a fresh checkout needs before `CHECK_CMD` passes: installing dependencies, generating code such as a gitignored client. Write it into `SETUP_CMD`, for example `pnpm install --offline && pnpm codegen`. `start` and `run` run it before `CHECK_CMD`, and `run` runs it again after every swap between the reference and the experiment. Each side is then measured with its own dependencies, so an experiment that removes a dependency is measured on both sides and its smaller install counts. Prefer an offline or frozen-lockfile install: it runs twice per pair, and it must not hit the network if step 3 rules that out. It must change no tracked file and leave only gitignored files. Leave it empty only if nothing untracked is needed.
5. **Profiling.** Choose the profiling command for this metric, and confirm it runs. Examples: `--cpu-prof`, a bundle analyzer, the build tool's timing flag, `EXPLAIN ANALYZE`. The project skill profiles at the start of every run and chooses experiments from that profile.
6. **Write the files and commit.** Copy `scripts/experiment.sh` and `.gitattributes` from the template unchanged. Write `measure.sh`, the conf and the instrumentation. If a guard needs a counter in the code, add it behind an env var so normal builds are unaffected, and list its file in PROTECT. `measure.sh` must obey every limit from step 3. Gitignore every file SETUP_CMD, CHECK_CMD and measure.sh leave behind: `start` and `run` refuse an untracked file. Both run in the user's locale, so measure.sh must print values with a decimal point: run any awk or printf that formats a number under `LC_ALL=C`. Run SETUP_CMD, CHECK_CMD and measure.sh where the project skill will run, such as a sandboxed Claude Code session, and handle failures that happen only there inside those commands (for example, a test runner's file watcher hitting a file-handle limit and needing polling). That way the baseline already includes these fixes, and no experiment can count one as a speedup. Write `SKILL.md` from the template, then commit the generated skill to a branch, `add-<name>-skill`. `start` refuses an uncommitted skill, because the protected-file check compares each experiment against the baseline commit `start` makes on top of it.
7. **Run `start` and read its output.** Run `.claude/skills/<name>/scripts/experiment.sh start`. It runs SETUP_CMD (exit 6 if that fails) and CHECK_CMD (exit 4 if that fails), measures the current code 5 times, and records the baseline on a new branch. Go through its output with the user:
   - Every metric is listed. Its spread is max minus min across the 5 samples.
   - The pair count. If the main metric or a guard with a nonzero limit varied, each experiment takes 5 to 8 pairs (a pair is one reference and one experiment measurement). If all of them repeated exactly, an experiment is usually decided on 2 pairs.
   - The spread of each limit-0 guard. If it is not 0, any noisy pair reverts the experiment, so give it a limit or make it repeatable.
   - The expected cost per experiment, in seconds and measurements. A run of N experiments costs about N times that, plus `start`. Multiply any side effect from step 3 by the measurement count.

   Then `git switch add-<name>-skill` and delete the branch `start` made. If the output calls for a change to the conf or measure.sh, amend the commit there and run `start` again the same way. Don't push.

Afterwards, tell the user how to start a run (invoke the new skill, optionally with a number of experiments).
