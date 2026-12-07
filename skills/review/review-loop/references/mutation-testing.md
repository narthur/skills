# Mutation pass (Step 4c): opt-in, diff-scoped, fixes verified by a rerun

Tests written by an agent and not reviewed line by line can pass without checking anything. A surviving mutant on a line the branch changed shows exactly that: the code was changed and no test noticed. This pass turns those survivors into findings and fixes each one with a test that must kill it.

It runs locally inside the loop and never in CI. Mutation runs are slow (about 30-90 s on a small diff, minutes on a large one), and a CI step would spend Actions minutes on every push.

## Opting in: the script contract

A repo opts in by defining a root `package.json` script named `test:mutation:changed`. With no such script, the helper's `run` prints `{"status": "absent"}` and runs nothing, and the review carries on exactly as before. It writes no report line and no Step 14 executed entry.

The script must:

- take an optional base ref as its only argument;
- mutate only the non-test source files changed since `git merge-base HEAD <base>` (working tree, so uncommitted edits count). The helper counts every line of an untracked file as changed, so a script that mutates untracked files gets their survivors as findings. Any changed source file, tracked or untracked, that no report covers is listed in the verdict's `unmutated` as not checked, so a script (or a Stryker config) may leave files out on purpose without the run reading as having checked them;
- print a line `MUTATION_REPORTS <json array of {package, report, files}>`, where each `report` is a path to a Stryker [mutation-testing-report-schema](https://github.com/stryker-mutator/mutation-testing-elements/tree/master/packages/report-schema) JSON file. The helper reads the last such line in the script's combined stdout and stderr and ignores other output;
- exit 0 when Stryker ran, surviving mutants included, and non-zero only when Stryker itself failed.

Run it with `--incremental` inside the script so that reruns, including the verify rerun below, reuse earlier results for mutants whose code and covering tests did not change.

Only Stryker reports are read. Other report formats are out of scope.

## Running it

At loop step a2 in every cycle, after the code-analysis pass has staged its autofixes:

```bash
python3 ~/.claude/skills/review-loop/mutation-check.py run --base <this cycle's base> --out <run dir>/mutation-c<N>
```

`--base` is required, and the helper always passes it to the script. Never let the script fall back to its own default: a default of local `main` goes stale, and one such run mutated 32 files the branch never touched and took 6.5 minutes. The base is the one the review already diffs against, so the mutated files are the reviewed files, and the helper measures changed lines against the same merge-base.

`<this cycle's base>` follows the cycle's review scope. In cycle 1 it is `origin/<base_branch>` (the whole branch). On cycles 2+ it is the previous-cycle marker: the tip the previous cycle reviewed, before its fix commits (SKILL.md Step 10), so only the source files the last cycle's fixes touched are mutated. A marker taken after those commits would be `HEAD` itself, and the run would see no change to mutate. On a fast-path re-entry it is `last_reviewed_sha`. A mutation fix only adds tests, which the script never mutates, so a cycle whose only fixes were mutation tests runs nothing on the next cycle and returns `MUTATION_REPORTS []` at once.

Always start it with `run_in_background: true` right after the code-analysis pass, spawn the Step 5 agents, and collect it before Step 8a bucketing. A foreground Bash call is cut off at 600 seconds, before the helper writes a verdict, and a 15-file api diff in TaskRatchet takes 4.5 minutes or more. The helper kills the script and every process it started after `--timeout` seconds (default 1500) and reports a timeout as a failure. A pass that timed out would cost as much again on the next cycle, so after a timeout every later `run` whose `--out` is in the same run dir returns `failed` at once without running the script; each of those cycles is recorded as not checked. A retry of the timed-out pass itself, with the same `--out`, still runs. If the log at `<run dir>/mutation-c<N>.log` shows a sandbox refusal (`EPERM`, `Operation not permitted`), re-run the same command with the sandbox off.

The time is bounded per call, not per review. In the worst case each cycle pays a full `run` and a full `verify`, so a review can spend up to cycles × (`run` + `verify`) × `--timeout` on mutation: 50 minutes a cycle at the 1500 s default, and the loop's bound is in agents, not cycles. In practice the timeout skip above stops later `run`s after the first timeout, and `--incremental` makes reruns cheap; there is no budget across cycles beyond that.

The helper writes the script's output to `<out>.log` and its verdict to `<out>.json`, and prints the verdict. `run` and `verify` each delete any earlier `<out>.json` as soon as their arguments parse, so a background call that exits early or dies before writing a verdict (killed, out of memory, the session ended) leaves no `<out>.json` at all. `absent` is the one verdict written to no file: it is only printed. A call that exits non-zero without printing a verdict (a usage error, or an earlier file it could not delete, which stays on disk) did not run either. **A missing `<out>.json`, when the call did not print `absent`, means the check did not run**: record and report it exactly like `failed`, never as a clean run, and never fall back to an earlier cycle's file.

- **`ran`** has `findings[]`: every `Survived` or `NoCoverage` mutant whose span touches a line the working tree changed since the merge-base. It also carries `on_changed_lines`, the count of every status on those lines, `mutants_total`, and `unmutated`, the changed source files (tracked or untracked: a supported code extension, not a test, mock or type declaration, with at least one added or changed line) that no report covers. Name each of those in the report as not mutated. They do not fail the run, since a Stryker config may exclude a file on purpose, but they were not checked. Mutants on unchanged lines are never findings, even in a changed file. `Killed`, `Timeout`, `CompileError`, `RuntimeError` and `Ignored` are not test gaps.
- **`failed`** has a `reason`: the root `package.json` cannot be read, the script exited non-zero, ran past the timeout, or printed no `MUTATION_REPORTS` line, a report cannot be read, was not written during this run, or has no mutants although its entry lists files, or an earlier pass in this run timed out. It has no `findings` key. **This is a check that did not run, never a pass.** Record it as skipped (below) and carry on with the cycle. Do not retry it in a loop, and do not read an earlier cycle's verdict as this one's.
- **`absent`**: not opted in. Nothing to record.

Each finding is `{id, key, file, line, line_range, status, mutator, original, replacement, covered_by, description, suggested_fix}` plus its `bucket.py` routing fields. Its `description` already frames it as a test gap, e.g. ``no test fails if `x >= 4` becomes `>` at packages/app/src/a.ts:2``, or for `NoCoverage`, ``no test runs packages/app/src/a.ts:2, so nothing fails if …``. `id` is stable across runs for the same mutant at the same place; `verify` uses it.

## Routing

Mutation findings are **not Haiku-scored**. Like a SAST finding (Step 4a), the tool has already established the fact: with this mutant applied, the covering tests pass, or no test runs the line at all. Pass each one to `bucket.py` as the helper emitted it; it already carries its routing fields (`finding()` in `mutation-check.py` sets them). The fix is a new or stronger test: a pure addition, test-only, binding nothing later. That makes all three Step 8a dimensions low, so they land in `auto_fix`. The user agreed to auto-fixing them on the condition below: each new test has to kill its specific mutant.

The learnings file's Dismissed list still applies. A mutant matching a dismissal (say, a repo whose auth middleware is mocked globally, so guard survivors are known noise) is not fixed. List it in the report as dismissed.

## The fix path

1. **One fixer subagent** (`model: sonnet`) takes all of this cycle's mutation findings, grouped by source file. If there are more than about 20, split them across several fixers and run them **one after another, not in parallel**, because two source files often share a test file and parallel fixers would edit it at the same time. Each fixer counts toward `--agents`. Brief it with:

   > For each mutant below, write a new test or strengthen an existing one so that the test fails when the mutant is applied and passes on the real code. The mutant is the `original` text at `file:line` replaced by `replacement`. `covered_by` names the tests that already run that line (empty for NoCoverage).
   >
   > - Never edit the source file under test, and never weaken, delete or skip an existing assertion.
   > - Assert the behaviour the original code exists for, not the mutated detail: a test that only re-states the implementation kills the mutant and checks nothing useful.
   > - Don't write a test the checklist below would flag. If the only test that kills a mutant would expect output you'd call wrong (checklist item 1), don't write it; return verdict `known-wrong` and say what the right output would be. Item 1's notes on a finding's description and routing are for reviewers; you report it only through the verdict.
   > - Run the test file you changed and confirm it passes on the unmutated code.
   > - If no test can tell the mutant apart from the original (an equivalent mutant), or the mutant sits in code tests should not assert on (log text, telemetry attributes), do not write a test. Return a verdict instead.
   > - If a mutant matches an entry in the learnings Dismissed list, return verdict `dismissed`.
   >
   > <from Agent #6 in `references/agent-roster.md`, pasted verbatim: the **Quality** paragraph's rule, the **Test-quality checklist** and the **Don't flag** line>
   >
   > Return a JSON list: `{id, verdict: "test" | "equivalent" | "noise" | "dismissed" | "known-wrong", test_file, test_name, reasoning}`.

2. **Verify every `test` verdict with one rerun**, after the fixers have finished and before Step 9:

   ```bash
   python3 ~/.claude/skills/review-loop/mutation-check.py verify --before <run dir>/mutation-c<N>.json --ids <id,id,...> --out <run dir>/mutation-c<N>-verify
   ```

   It re-runs the script with the same base and looks up each mutant by file, mutator, replacement and exact location. Each id lands in one of three lists:
   - `killed` (with `killed_by`, the killing tests' names): the only ids that count as fixed.
   - `not_killed` (with the status it still has): the new test did not catch the mutant. A mutant the rerun shows as `Timeout` lands here, though Stryker counts a timeout as detected: a timeout can come from a slow machine or a hung worker as easily as from the new test, so it does not confirm the test catches the mutant, and the edit is reverted like any other unconfirmed one.
   - `missing`: the mutant is not in the rerun at that location, usually because the fixer edited the source after all. It is not confirmed.

   A `failed` rerun confirms nothing: every id is unconfirmed. An unreadable `--before` (gone, or not valid JSON) is a `failed` verify too. `--ids` must name at least one id from the earlier verdict; an empty list, or an id the verdict does not hold, is a usage error (exit 2) that reruns nothing and writes no verdict. Like `run`, `verify` first deletes any earlier `<out>.json`, so a verify that exits early or dies leaves no `killed` list behind to read as confirmed. It refuses (exit 2, deleting nothing) an `--out` whose `.json` is the `--before` file.

3. **Keep only test edits that killed something.** Revert a test edit whose every target mutant is unconfirmed. A test that was meant to kill a mutant and does not is not evidence of anything, and keeping it would inflate the suite with assertions nobody verified. If one edit targeted several mutants and killed some, keep it and report the rest as unconfirmed.

4. **Count and report.** Only `killed` ids count as applied: in `--applied`, in `auto_fix` at finish, and in the commit message (`mutation: N survivor(s) killed`). Every other mutation finding goes in the report's mutation section, one line each: unconfirmed ones with the status the rerun showed, and `equivalent`, `noise` and `dismissed` ones with the fixer's one-line reasoning. None of them is dropped silently, because the fixer's judgment that a mutant is equivalent is exactly the kind of claim nobody else checks. They are not asked (no AskUserQuestion, nothing added to `--asks`), except `known-wrong`: the fixer found that the code's current output is wrong, and whether it is, and the issue an `it.fails` test would link, are the user's call. Add each `known-wrong` verdict to the ask-user bucket, so Step 8b asks it even if the bucket was otherwise empty, like Agent #6's known-wrong expectations (`scoring-and-routing.md`). The user reverses a verdict by replying, and a reply that dismisses a pattern goes into learnings like any Step 8b answer.

The fixer's tests then go through Step 9 like every other fix, and the next cycle's review agents read them as part of the fix delta.

## Recording it

When the repo opted in, or any cycle's `run` returned `failed` (an unreadable package.json leaves opt-in unknown), add a `mutation` entry to Step 14's `--executed`:

One rule, which Step 14 and `finish.md` summarize: **`done` needs every cycle's `run` to return `ran`, and every `verify` a cycle needed to return `ran`.** A cycle needs a `verify` only when its fixer returned at least one `test` verdict. A cycle with no findings, or only `equivalent`, `noise`, `dismissed` or `known-wrong` verdicts, runs no `verify` (an empty `--ids` is a usage error), and that does not stand in the way of `done`.

- every cycle's run `ran`, and every needed `verify` `ran` → `{"status": "done"}`, with a `reason` naming what still was not checked when there is any: `"<n> changed file(s) not mutated; <m> mutant(s) unconfirmed"` from `unmutated` and the ids `verify` did not list as `killed`;
- any cycle's run `failed`, or left no verdict of its own (no `<out>.json` without printing `absent`, or a non-zero exit that printed none, whatever file is on disk) → `{"status": "skipped", "reason": "not checked in cycle <N>: <the verdict's reason, or `no verdict written`>"}`. A skipped cycle is never folded into a `done`.
- any needed `verify` that `failed`, or left no verdict of its own (never started, no `<out>.json` once it ended, or a non-zero exit that printed none, whatever file is on disk) → `{"status": "skipped", "reason": "fixes not verified in cycle <N>: <the verdict's reason, or `no verdict written`>"}`, for the same reason: the gate table is what a push reader scans, and a rerun that confirmed nothing must not read as done there.

`mutation` is not a gate `looper plan` plans, so this entry does not change the tier. It reaches the PR comment's gate table, and the narrative's mutation line (`report-format.md`) says the rest.

## Known limits

- Mutants are only as good as the repo's Stryker config. `ignoreStatic` skips module-level code, and a package's mutants are tested only against its own tests.
- A globally mocked dependency (an auth middleware, say) makes guards on it survive. Those survivors are real in the sense that no test fails, but the user may decide they are noise. Record that decision in learnings so later fixers return `dismissed`.
- Mutants that span many lines (a removed block) count when any line they cover changed.
