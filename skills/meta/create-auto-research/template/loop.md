# Auto research: the loop

This is the procedure for an auto-research run. It is the same in every project: `create-auto-research` copies it unchanged next to `experiment.sh`. What is specific to this project (the metric, its guards, the rules for measuring, which changes need approval, the profiling command) is in the skill's `SKILL.md`, one folder up. Where the two differ, `SKILL.md` wins.

`<skill>` below stands for the skill's folder, `.claude/skills/<name>/`, which holds `SKILL.md`, `auto-research.conf`, `history.tsv` and `scripts/` (with `experiment.sh` and `measure.sh`). Run the commands from the repository root. PROTECT entries in `auto-research.conf` are relative to the repository root.

## How it decides

An agent tries one change at a time, measures it, and keeps it only if the main metric improves significantly without any guard getting significantly worse than its limit. `run` measures in pairs of the code before the change (the reference) and the change, alternating which goes first, so noise and drift are measured on every experiment, not configured. Every experiment is a commit with its results as trailers. Every verdict is also one line in `<skill>/history.tsv`, so the record of what was tried survives any merge method, squash included.

## Rules for every run

- Measure only through `<skill>/scripts/experiment.sh`. Never edit `scripts/`, `auto-research.conf` or the PROTECT paths it lists during a run: `run` refuses to record a result if they changed since the baseline. Changing how something is measured happens between runs, and starts a new baseline.
- One change per experiment commit, with the subject `perf: <what changed>`. The subject is the record of what was tried.
- Never edit `history.tsv`. `experiment.sh` appends to it with each verdict, and `run` refuses an experiment that changes it.
- If `SKILL.md` has a **Needs approval** section, a change it lists may be tried, but its experiment commit must carry the trailer `Needs-approval: <what changes, in one line>`. Add it when you commit: `git commit -m "perf: <what changed>" --trailer "Needs-approval: <what changes>"`. Nothing detects an unlabelled change, so label every one. `run` records the trailer in `history.tsv` and, on a kept experiment, prints `needs approval: <value>`; if that line is missing, the trailer was misspelled or misplaced, so say so in the report. `report` lists the kept ones first, so a human approves or rejects each before the run's branch merges. If a later experiment builds on a Needs-approval one, say so in its subject.

## Loop

Argument: the number of experiments, N (default 10).

1. `<skill>/scripts/experiment.sh start`: runs the setup command and the checks, measures the baseline, and creates the run's branch. If it exits 6 (the setup command failed) or 4 (the checks failed on unchanged code), nothing was recorded: fix the cause, which is outside any experiment, and run `start` again. A fix to `auto-research.conf` or `measure.sh` is a change to the skill, so commit it first. If `start` warns that the run starts on top of kept Needs-approval experiments not yet on the default branch, `report` won't list them, so tell the human in the final report that each still needs approval or `reject`.
2. `<skill>/scripts/experiment.sh history`: everything tried before, in any run, read from `history.tsv`. Its first column is the commit of a reverted experiment, or of a kept one rejected in review (verdict `rejected: <reason>`); to see what it changed after a squash merge, fetch it as described under "After a squash merge" below. Skip an idea that was reverted or rejected unless the code it touched has changed since. A revert whose reason says `on pair <n>, limit 0` (a guard with limit 0 regressed in one pair) may not have judged the main metric, so it does not rule out the idea: retry it without the change that broke the guard.
3. Profile with the command in `SKILL.md`'s **Profiling** section. Choose the next experiment from where the cost actually is, not from a generic list.
4. Repeat until N experiments have a verdict, whatever the verdicts are. Never stop early. For each: make one change, commit it as a single commit, then `<skill>/scripts/experiment.sh run`. While it measures the reference, `run` checks out the previous commit's files in place, and it puts the experiment back afterwards, even on an error or interrupt. It runs the setup command after every swap, so each side is measured with its own dependencies. Don't edit files while it runs. Then act on its exit code (next section).
5. `<skill>/scripts/experiment.sh report`, and present it. It lists first the kept experiments with a Needs-approval trailer, then those with a Checks-adjusted trailer, for the human to review before merging. Ask the human to approve or reject each Needs-approval one. Give up a rejected one with `reject` (see "Rejecting a kept experiment in review").

## What `run` exits with

- **0 kept, 1 reverted:** continue. After a revert, untracked state (dependencies, generated code) is still the experiment's until the next `run` sets it up again, so run the setup command, if the conf sets one, before profiling.
- **4 checks failed:** if the failing test was tied to the old implementation (it mocked the replaced function, or asserted on internals) and behaviour is unchanged, fix the test, then `git commit --amend --no-edit --trailer "Checks-adjusted: <which test, why it was implementation-bound>"` and `run` again. Changing what a test asserts about behaviour is never an adjustment. The trailer is self-reported: nothing detects a test edit without it, so add it whenever an experiment commit touches a test. Otherwise run `<skill>/scripts/experiment.sh revert "broke checks: <test>"`.
- **2 state error:** read the message (an uncommitted file, two commits instead of one, rerunning a settled commit), fix it, and `run` again. If it says the revert never happened, follow the steps in the message. If HEAD moved or files changed during evaluation, leave the tree alone while `run` works, and gitignore anything the checks or `measure.sh` generate. If it says an earlier run was stopped while the reference was checked out, don't commit the changed files. When HEAD is still that experiment, restore it with the command the message gives before anything else; when HEAD has moved on, check the files and delete the marker as the message says. If it says a local file sits where the reference tracks one, move that file aside and `run` again. If it says the experiment changes a submodule, take that change out of the experiment commit (the runner can't measure a reference with another submodule commit), or give it up with `revert`.
- **3 protected files changed:** undo that part of the change, amend, and `run` again.
- **5 measure failed:** find out why. If the experiment caused it, `revert` with the reason. If `measure.sh` printed different metrics on different measurements, `measure.sh` itself is unreliable: stop the run and fix it between runs, since it is protected.
- **6 setup failed:** nothing was recorded, and any tracked file the setup command changed was put back. If it failed on the experiment (`SETUP_CMD failed on the experiment` or `... back to the experiment`) because of the change, such as a broken lockfile, fix it and amend, or `revert` with the reason. If it failed on the reference or for reasons outside the change (network, disk), fix the cause and `run` again; the setup command itself is protected, so changing it means stopping the run and starting a new one.
- **`HINT: re-profile`:** three or more failures in a row. Profile again before choosing the next experiment; it is not a reason to stop.

## Rejecting a kept experiment in review

When a reviewer gives up a kept experiment, don't `git revert` it: its `history.tsv` line is inside its own commit, so a plain revert takes the line out or conflicts on it. Run:

```sh
<skill>/scripts/experiment.sh reject <commit> "<reason>"
```

On the run's branch, `git log --oneline --grep='^Verdict: kept$'` lists the kept experiments' commits. `reject` reverts the experiment and appends a `rejected: <reason>` line in the same commit, keeping the kept line. `history` then shows the rejection with its reason, so the next run skips the idea, and `report` leaves it out of its total and its review lists. It needs a clean tree and a reason, and changes nothing if the commit isn't a kept experiment of this skill, is already rejected, or its revert conflicts with later changes outside `history.tsv`.

## After a squash merge

`history.tsv` keeps every verdict, but the experiments' own commits are only in the run's pull request. To see what a reverted or rejected experiment changed, or to `reject` a kept one, fetch them first: `git fetch origin pull/<n>/head`, where `<n>` is the pull request's number. A kept experiment's hash is in the pull request's commit list.
