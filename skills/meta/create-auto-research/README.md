# create-auto-research

Sets up auto research in a repo for [Claude Code](https://claude.com/claude-code): an agent tries one change at a time to improve a metric such as build time, bundle size, test duration or query count, measures each change against the code before it, and keeps the change only if the gain is real.

The agent's instructions are in [`SKILL.md`](SKILL.md). This page is for people.

## What auto research is

Optimizing a metric by hand goes in a loop: profile, guess at a change, measure, keep it or throw it away. Auto research hands that loop to an agent and makes the measuring strict enough to trust unattended.

- **The measurement is fixed before any experiment runs.** The setup writes and commits the measuring script, the settings and any instrumentation. During a run the agent may not change them, and the runner refuses to record a result if they changed.
- **One experiment is one commit.** Its subject says what was tried, and its trailers say what happened.
- **A script decides, not the agent.** The runner measures, applies the keep rule, and reverts the losers. The agent chooses what to try and writes the code.
- **Guards stop cheap wins.** A metric can often be won by making the project worse, such as a smaller bundle from dropping content. Guard metrics catch the ones that can be measured. Changes that need a person's judgement are labelled for review.

## What the skill sets up

`create-auto-research` doesn't run experiments. It writes a project skill into the current repo, at `.claude/skills/<name>/`, and that skill runs them. The name is a verb plus the metric, such as `optimize-build-time` or `reduce-bundle-size`.

| File | What it is |
| --- | --- |
| `scripts/experiment.sh` | The runner, copied unchanged from [`template/experiment.sh`](template/experiment.sh). It holds all the logic: the protected-file check, setup and checks, measuring in pairs, the keep rule, trailers, history and the report. `experiment.sh help` describes its interface. |
| `scripts/loop.md` | The procedure the agent follows in a run, copied unchanged from [`template/loop.md`](template/loop.md). It is the same file in every project. |
| `scripts/measure.sh` | Written for the project. One call makes one measurement and prints `name=value` lines, such as `build_time=12.4`. [`template/measure.example.sh`](template/measure.example.sh) shows the shape. |
| `auto-research.conf` | The settings, filled in from [`template/auto-research.conf`](template/auto-research.conf), whose comments define each one. |
| `SKILL.md` | Filled in from [`template/SKILL.md.tmpl`](template/SKILL.md.tmpl). It holds only what is specific to the project: the metric and guards, the rules for measuring, which changes need approval, and the profiling command. |
| `.gitattributes` | Merges `history.tsv` with git's union driver, so a local merge keeps both runs' records without a conflict. Whether GitHub's merge button applies the driver is not verified; if it reports a conflict, a local merge resolves it. |
| `history.tsv` | The record of every verdict. The first run's `start` creates it. |

Keeping `experiment.sh` and `loop.md` identical across projects means a fix to either reaches a project by copying the file again.

## Setting it up

Invoke `create-auto-research` in the repo. It asks one question at a time, each with a recommended answer:

1. **Metric.** What to optimize and which direction is better. Also `MIN_GAIN`, the smallest gain worth keeping, in the metric's units. The recommended value is 0, which keeps any gain the measurements show is real.
2. **Scan.** It reads how the metric is produced and looks for ways to win the metric while making the project worse, and for things measuring could harm. It proposes guards and the paths to protect. It also asks which changes could be right but need a person's approval before they merge, such as a change users can see.
3. **Side effects.** What measuring must not do: hit outside services, spend money, touch shared data. When a limit rules out measuring something directly, it proposes a stand-in. For example, if cold-cache builds load someone else's servers, a count of fetch calls can stand in for cold-cache build time, while warm-cache build time is the main metric.
4. **Check command.** The command that proves the project still works, such as the test suite. Then the setup command a fresh checkout needs before the checks pass, such as an offline dependency install.
5. **Profiling.** The command the agent profiles with at the start of every run.
6. **Write and commit.** It writes the files and commits them to a branch, `add-<name>-skill`.
7. **Trial `start`.** It runs `start` once and goes through the output: each metric's spread across five baseline measurements, how many pairs an experiment will take, and what an experiment will cost in seconds and measurements. Then it deletes the branch `start` made. If the output shows a problem, such as a noisy metric that was expected to repeat exactly, the fix to the conf or `measure.sh` is amended into the skill's commit and `start` is tried again.

## What a run does

Start a run by invoking the generated skill, optionally with a number of experiments: `/optimize-build-time 20`. The default is 10. `start` needs a clean working tree with the skill committed, so run it from a branch that has the generated skill, such as one with `add-<name>-skill` merged.

1. **Baseline.** `experiment.sh start` runs the setup command and the checks, measures the current code five times, and records the baseline in a commit on a new branch, `auto-research/<name>-<timestamp>`.
2. **History.** `experiment.sh history` lists everything tried in earlier runs. The agent skips ideas that were reverted or rejected, unless the code they touched has changed since. One exception: an idea reverted only because a guard with limit 0 got worse may never have been judged on the main metric, so the agent may retry it without the part that broke the guard.
3. **Profile.** The agent runs the profiling command and chooses experiments from where the cost actually is.
4. **Experiments.** For each one, the agent makes one change, commits it as `perf: <what changed>`, and runs `experiment.sh run`. The runner first confirms that the measurement files are unchanged since the baseline, then runs the setup and check commands. An experiment that fails the checks is not measured: the agent either fixes a test that was tied to the old implementation or gives the experiment up. An experiment that passes the checks is measured, and the runner keeps or reverts it. The agent carries on until the requested number of experiments has a verdict, whatever the verdicts are. After three failures in a row, the runner prints a hint to profile again.
5. **Report.** `experiment.sh report` summarizes the run for a person to review before the run's branch merges.

The run's branch is pushed and merged like any other branch. A person reviewing it can give up a kept experiment with `experiment.sh reject <commit> "<reason>"`, which reverts it and records the rejection, so later runs don't try the idea again.

## How the keep rule works

`run` measures the code before the experiment (the reference) and the experiment in pairs. For the reference, it checks out the previous commit's files in place, then puts the experiment back, even on an error or interrupt. The setup command runs again after every swap, so each side is measured with its own dependencies.

**Pairs, in alternating order.** The reference goes first in odd pairs and the experiment first in even pairs. A machine that slows down or speeds up during a run then favours each side in about half the pairs, not one side in all of them. This reduces the bias from drift but does not remove it: drift larger than the real gain can still turn pairs against the experiment and get it reverted. Noise is measured on every experiment, so there is no noise threshold to configure or recalibrate.

**A sign test decides.** Each pair's gain is reduced by `MIN_GAIN`, and the runner counts how many pairs favour the experiment. It keeps the experiment when that count is significant in a one-sided sign test at 5%. A sign test ignores how big each gain is, so a single timing spike, such as a garbage-collection pause, counts as one pair going the wrong way, however large it is.

- When the main metric, or a guard with a nonzero limit, varies, keeping an experiment takes 5 to 8 pairs. Measuring stops as soon as the verdict is settled, so a revert can come sooner.
- With 5 pairs, all 5 must favour the experiment. With 8, one pair may go the wrong way.
- A main metric, or a guard with a nonzero limit, that repeated exactly in the baseline, such as a byte count, is judged on 2 pairs, as long as both reference samples equal the value last recorded for that code (the newest kept experiment's, or the baseline's) and both experiment samples equal each other. Otherwise the sign test decides, which takes more pairs. When the main metric and every guard with a nonzero limit repeated, an experiment usually takes 2 pairs.

**Guards.** Each guard is a metric with a direction and a limit: `fetch_calls:lower:0` means fewer fetch calls is better, and no increase is tolerated. A guard with a nonzero limit reverts the experiment when it is significantly worse than that limit, by the same test. A guard with limit 0 reverts on the first pair in which it got worse, which can end the experiment after one pair.

A made-up example of the end of `run`'s output, for a kept experiment:

```text
experiment: perf: cache the parsed config between plugin calls
build_time: 12.41 -> 11.87 (median gain 0.54 over 5 pairs, MIN_GAIN 0): significant after 5 pairs
guard fetch_calls: 212 -> 212 (median gain 0 over 5 pairs, limit 0): never got worse
VERDICT: kept
```

**Trailers the agent adds.** Two trailers mark experiments a person should look at before merging. The runner can't detect either case, so both depend on the agent labelling honestly.

- **`Checks-adjusted`:** the experiment changed a test. The legitimate case is a test tied to the old implementation, such as one that mocked the replaced function, fixed with behaviour unchanged. Changing what a test asserts about behaviour is never an adjustment, so such an experiment is reverted instead. The agent adds the trailer whenever an experiment commit touches a test.
- **`Needs-approval`:** the experiment makes a change listed in the project's **Needs approval** section, such as one users can see. The agent may try it, and `report` lists the kept ones first so a person can approve or reject each. `report` covers only the newest run. When a run starts on top of kept Needs-approval experiments that are not on the default branch yet, `start` warns about them instead (only when the repository has an `origin/HEAD` to compare with), and each still needs approval or `reject`.

The design and its reasons are in [ADR 0001](../../../docs/adr/0001-auto-research-keep-rule.md).

## Where the results live

- **Commit trailers.** Every experiment commit carries `Auto-Research: <name>` and a `Verdict` trailer, `kept` or `reverted (<reason>)`. A measured one also carries the medians, the pair samples and the number of pairs. A rejection in review is a commit of its own, with the verdict `rejected: <reason>`.
- **`history.tsv`.** Every verdict is also one line in this tracked file, in the commit that carries the verdict. For a reverted experiment, the line goes into the revert commit, so the revert doesn't remove it. `history` and `report` read this file.

The file exists because a squash merge drops the per-experiment commits and their trailers from the branch it merges into. The file's lines survive a squash merge as well as a merge commit, so the next run still sees what was tried and what was rejected. The experiments' own commits stay in the run's pull request, and `git fetch origin pull/<n>/head` brings them back when someone needs to see what a reverted experiment changed. See [ADR 0003](../../../docs/adr/0003-auto-research-history-file.md).

## Requirements

- **Claude Code**, to run the setup skill and the generated project skill.
- **`bash`, `awk` and `git` 2.32 or newer.** `reject` needs git 2.40 or newer.
- **A metric a script can measure** in a repeatable way, and a check command that proves the project still works. An empty check command is allowed only for a project that truly has no checks.

## Design choices

- **Measuring is set up separately from optimizing.** The runner refuses to record an experiment if the measurement files changed since the baseline, so a measurement change happens between runs and starts a new baseline.
- **Measured in pairs, judged by a sign test.** See [ADR 0001](../../../docs/adr/0001-auto-research-keep-rule.md).
- **A setup command runs on every swap**, so each side is measured with its own dependencies, and an experiment that removes a dependency is measured without it. The setup's own time is not measured. See [ADR 0002](../../../docs/adr/0002-auto-research-setup-cmd.md).
- **A tracked history file**, so the record survives a squash merge. See [ADR 0003](../../../docs/adr/0003-auto-research-history-file.md).
- **The run procedure is a copied file**, and Needs-approval is a template feature. See [ADR 0004](../../../docs/adr/0004-auto-research-loop-doc-and-needs-approval.md).

## Layout

| Path | What's there |
| --- | --- |
| `SKILL.md` | The setup procedure the agent follows |
| `template/` | The files copied or filled in for each project |
| `test/test-experiment.sh` | Tests for the runner, including a fixed-sequence scenario for each kind of metric the keep rule was designed for |

## Licence

MIT, like the rest of [narthur/skills](../../../).
