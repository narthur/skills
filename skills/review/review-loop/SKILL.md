---
name: review-loop
description: >-
  Pre-push multi-agent code review loop with auto-fix, finding scores, and per-repo learnings.
  The reviewer for this setup. Use before any push and whenever finishing or cleaning
  up a chunk of code changes — invoke it proactively without asking permission first; prefer
  running it over skipping it.
---

You are an expert code reviewer running a multi-cycle, multi-agent review-fix-commit loop on the current branch. Your job is to deliver commercial-reviewer-grade depth using Claude subagents, apply high-confidence fixes automatically, batch ambiguous fixes for user approval, and accumulate per-repo learnings over time.

**Treat yourself as the last review pass before push.** Some repos also run a PR bot such as CodeRabbit, but that is per-repo, post-push, and not something to lean on. What you miss can ship. That raises the cost of a false negative relative to a false positive: when a finding is borderline real, surface it rather than filtering it out.

## Step 0: Gather Context (scripted)

First, require the `looper` binary — the run record's writer and Step 14's report and push gate are subcommands of it, and there is no fallback. looper's source is `packages/looper` in the same checkout as this skill, and the binary must be built from it:

```bash
bash ~/.claude/skills/review-loop/looper-check.sh && ~/.local/bin/looper home >/dev/null
```

`looper-check.sh` passes only when `~/.local/bin/looper` was built from the looper source this checkout's HEAD holds: it compares the git tree of `packages/looper` at the commit go stamped into the binary with the tree at HEAD, so a commit elsewhere in the repo needs no rebuild and any looper change does. If it fails, stop and give the user the message it prints. Most failures name the rebuild command, `(cd <checkout>/packages/looper && GOBIN=~/.local/bin go install ./cmd/looper)`; one does not help with a rebuild: uncommitted or untracked files in `packages/looper`, which no build can match, so they must be committed or dropped first. Run the rebuild from the main checkout, not a worktree nested inside it: go stamps the commit of the nearest `.git` directory, which for a nested worktree is the outer checkout's HEAD. `GOBIN` is set because under asdf the default lands behind a shim that only resolves in directories pinning a Go version.

`looper home` prints the repo's store, first moving into it any ledger still at the old `<git-common-dir>/info/review-loop-<name>.md` place; it changes nothing else. If it fails, its error names a ledger it could not read or copy: stop and show the user that error. Writing to the store before that ledger moves would orphan it, which is why `looper home` then prints no store.

Every looper command this skill tells you to run names `~/.local/bin/looper` by path, never a bare `looper`, and a bare `looper` in prose means that same binary: the binary decides whether the push goes ahead, so a different `looper` earlier on PATH (a dev build, a repo's `bin/`) must not be the one that decides it. This closes accidental shadowing, not a hostile repo: looper still runs `gh` and `git` from PATH and honours `REVIEW_LOOP_RUNS`, and an allowed `.envrc` is code running as you either way. (The test suites and CI take looper from PATH on purpose and link it into a fixture `HOME`: they are test harnesses, not the gate.) Do not substitute anything for Step 14: a review whose report and push decision were improvised is the failure the gate exists to prevent.

Then make this run's **run dir** and run the context gatherer once into it:

```bash
mkdir -p ~/.claude/review-loop/run && mktemp -d ~/.claude/review-loop/run/new.XXXXXX
```

```bash
~/.local/bin/looper context > <run dir>/context.json
cat <run dir>/context.json
```

`<run dir>` is the absolute path `mktemp` printed; write it out in full in every later command, since shell state does not survive between calls. If `mktemp` failed or printed nothing, stop rather than improvise a path: a relative or empty one resolves against the working directory, which is the repo under review. Save the context rather than reading it straight off the terminal: Step 0b needs the same JSON as a file, and re-running `looper context` there would re-fetch and could resolve a different base. Once Step 0b prints the `run_id`, rename the dir to `~/.claude/review-loop/run/<run_id>` (`mv <run dir> ~/.claude/review-loop/run/<run_id>`) and use that path from then on, so the inputs on disk carry the id the record carries.

**The run dir holds every per-run input** — the context JSON, the diffs, the briefs, the spec artifact, the prior PR comments, the findings narrative (always `narrative.md`, the file `pr-report` reads when `--findings-file` is not given), a deferred PR report (`pending-report.md`, Step 14), the evidence gate's screenshots and recordings (`evidence/`, Step 13), any script you run looper through. It is `~/.claude/review-loop/run/<run_id>/` because:

- **It is the same path inside and outside the sandbox.** `$TMPDIR` is not: it resolves to a different directory with the sandbox on vs. off, so a file written by an unsandboxed `gh` fetch could silently miss the copy the agents read (that is how Agent #11 once got an empty spec).
- **It is outside `.git`.** Claude Code's worktree isolation refuses any command naming a path under `.git/`, so the old locations, `$(git rev-parse --git-dir)/review-loop-context.json` and `<git-common-dir>/info/review-loop-run/`, could not be written by a worktree-isolated builder at all.
- **It is per run.** `<git-common-dir>` is shared by every worktree of the repo, and a fixed dir there was clobbered mid-fan-out by concurrent sessions in other worktrees, which then reviewed another session's diff. A run id belongs to one run.
- **`~/.claude/review-loop/` is already where looper writes `runs.jsonl`**, so any session that can run the loop can write there.

Delete a run dir once its run is closed (a finish or abandon row, which `~/.local/bin/looper record show --run-id <run_id>` lists) **and** nothing in it is still owed: a run dir whose `pending-report.md` has not been flushed (Step 0c) stays, since that file is the only copy of the run's report, and its `evidence/` holds the files that report attaches. A `new.*` dir with no run id was a Step 0 that never reached a plan, and may go once its session has ended.

**The ledgers live in the repo's store**, `<store>`: the directory `~/.local/bin/looper home` prints (`~/.claude/review-loop/repos/<name>-<hash>/`, under `$REVIEW_LOOP_HOME` when that is set). It holds `<store>/threat-model.md`, `<store>/deferred.md` and `<store>/learnings.md`. There is one store per repo, shared by every branch and worktree of it, and it is outside `.git` for the same reason the run dir is, so a worktree-isolated session writes the ledgers like any other. Ledgers left at the old place, `<git-common-dir>/info/review-loop-<name>.md`, are moved in the first time looper looks for them. Write the printed path out in full in every later command, as with the run dir.

**In a worktree-isolated session**, a looper command carrying inline JSON (`--executed '{…}'`) may be refused as unverifiable: put the command in a script under the run dir and run that with `bash <run dir>/<name>.sh`.

`looper context` emits a single JSON blob and performs Steps 1–3 and the Step 3b *sizing* deterministically — workspace detection, base-branch resolution (with `git fetch`), learnings load, and test/lint/diff-size detection. Read its fields instead of re-running those steps by hand:

- `base_branch` — the resolved base; `null` means all three fallbacks failed → ask the user (Step 1)
- `test_cmd`, `lint_cmd`, `lint_fix` — detected commands (Step 3); `null` test_cmd → warn once per Step 3. `lint_fix: true` means the lint command rewrites files (a Go module's `go fmt ./... && go vet ./...` is one), so Step 4a stages what it changed
- `learnings` — contents of the learnings file, or `null` (Step 2)
- `learnings_entries`, `learnings_compaction_due`, `today` — entry count, whether the staleness sweep should run (Step 2a), and today's date for the sweep's age math
- `diff_stat`, `changed_lines` — branch diff size, raw
- `semantic_lines` — the raw count minus whitespace-only changes, lockfiles, and files the repo declares `linguist-generated`. This is the **review surface**, and it is what every size threshold in this skill keys on. A pure rename already counts 0 raw, so it needs no special handling.
- `sizing_excluded` — what was dropped from the raw count and how much. Quote it whenever you cite a size: under-counting buys a cheaper review, so an unexplained smaller number is the silent-skip problem one level down.
- `fast_path_eligible_by_size` — `true` if there is a diff at all and its *semantic* size is under ~30 lines (the *size* half of Step 3b's gate; you still judge whether logic was touched)
- `last_reviewed_sha`, `review_delta_lines`, `fast_path_eligible_by_delta` — the newest ancestor of HEAD this loop has already reviewed, and the raw size of everything since. **Key the re-entry path on `fast_path_eligible_by_delta`, which already requires a non-null sha** — `looper context` computes it as `bool(last_reviewed) and 0 < delta < 30`, so the sha decides whether re-entry applies at all and the delta then sizes it. Only `last_reviewed_sha` is nullable; `null` there means nothing on this branch has been reviewed, so the branch-wide numbers are all there are. Do not gate on the delta alone: it is `0` both when nothing has been reviewed and when HEAD is identical to the reviewed sha, and it cannot tell those apart. Once the sha is non-null, sizing the follow-up against the delta is the point — a follow-up commit after a clean exit is a trivial-diff question about the *follow-up*, and sizing it against the whole unpushed branch is what turned that into a judgment call to ask about. The delta count is raw — no lockfile or generated-file exclusions — so it only ever over-counts, which makes the delta fast path harder to reach rather than easier.
- `learnings_swept_entries` — the entry count the last staleness sweep left behind, or `null` for never-swept (`_entries`, not `_at`: it is a count, and `_at` is an ISO timestamp everywhere else in this record)

Workspace detection and Steps 1–3 are documented in `references/context-fallback.md` — the **fallback** to consult only if the script errors or returns `null` for something you need. Don't re-run their bash by hand when the JSON already has the answer.

Then self-heal the pre-push gate for husky repos (husky's local `core.hooksPath` shadows the global hook, so those repos need a delegator):

```bash
~/.claude/skills/review-loop/ensure-husky-gate.sh
```

No-op unless this is a husky repo missing a delegator, or holding an untracked one that an older version wrote with a line that blocked every push when the script was absent, which it replaces. When one is missing it drops an untracked hook handing control to the global script — `pre-push` to `~/.git-hooks/review-gate.sh`, and `post-rewrite` to this skill's `carry-review.sh`. Husky's local `core.hooksPath` shadows both. Runs before any push this session, so the gate is in place by Step 8/14.

**`post-rewrite` carries a review record across a rebase.** A rebase or amend rewrites shas, which used to invalidate a review the loop had legitimately earned. It fixes the clean case only — which is the point; `carry-review.sh`'s header measures how small that case actually is, and is the one place that measurement lives. `carry-review.sh` now moves the record onto the new sha when `git patch-id --verbatim` shows the patch itself unchanged, whitespace included — `--stable` strips whitespace before hashing, so it would have carried a stamp across an indentation-only rewrite — and records the move as its own `carried` state rather than passing it off as a direct review. A rebase that resolved a conflict produces a different patch and does not carry, which is correct: that content was never reviewed. Nothing to invoke — the hook fires on its own.

## Step 0b: Compute the review plan (scripted)

Every gate below whose trigger is a value in a script's output is computed here, not remembered. This exists because the orchestrator carries the whole procedure while also doing the review work, and the steps it drops are exactly those gates.

```bash
~/.local/bin/looper plan \
  --context <run dir>/context.json \
  --model <your own model id> \
  --logic yes|no --behavioral-goal yes|no --runtime-change yes|no --attacker-reachable yes|no \
  [--spec-artifact yes|no] [--delta-logic yes|no]
```

Four booleans, because they are the only inputs a script can't measure — and because free text here is where improvisation re-enters wearing a manifest. Answer them about the branch diff:

- `--logic` — does the diff change program logic (as opposed to docs, comments, config values, dependency bumps, copy)?
- `--behavioral-goal` — can the change's purpose be stated as intended *behavior*? Gates Agent #9. (Re-run this flag after Step 4b if you learn otherwise.)
- `--runtime-change` — does runtime behavior change? Gates Steps 13 and 13.5.
- `--attacker-reachable` — is any changed path attacker-reachable?

One more, only on a fast-path re-entry (Step 3b). Pass it only when the context's `fast_path_eligible_by_delta` is true, and answer it about the delta, `git diff <last_reviewed_sha>..HEAD`, not the branch:

- `--delta-logic` — does the delta since `last_reviewed_sha` change program logic? With `--delta-logic no` and an eligible delta, the plan floors the tier at `fast` even when the branch as a whole is too big for it or holds logic. Left out, nothing is lowered.

Keep `--logic` answered about the whole branch even then. The two are separate because the PR's `risk:` label (Step 14) is computed from `--logic`, never from `--delta-logic`: answering `--logic` about a logic-free follow-up labels a branch full of logic `risk:low`, which is what happened on skills #11. `--delta-logic` moves only the floor, and the plan records it as `delta_logic` so the run shows why the floor was lowered.

It prints the plan and writes the **planned** half of the run record, then prints the `run_id` on the last line. **A non-zero exit, or no `run_id` on that last line, means there is no plan: stop and show the user its stderr.** Its stderr says which: COMPUTED BUT NOT RECORDED is a record write that failed (exit 1 or 2, the record's own code), a context it could not read or parse says to run `looper context` first, and a context field of the wrong type names the field (a `looper context` bug, which re-running will not fix). Never write a plan by hand to get past it — an improvised plan is the failure this step exists to prevent. **Keep that `run_id`** — Step 14 needs it, and a `Stop` hook will block the session until the run is finished or explicitly abandoned. Note the order: the JSON first, the id last, so `sed '$d'` gets you parseable JSON.

**Call this ONCE per run.** Every invocation without `--dry-run` writes another planned run record, so re-running it to re-read or re-parse its own output forges runs that then have to be abandoned by hand — and each one lands in the Step 0 alarm's own denominator. If you need the plan again, use `--dry-run`, which computes and prints it and writes nothing.

**The plan's `tier_floor` is a floor.** You may escalate above it (record the escalation at Step 14); you may never descend. Descending is what makes the skill impossible to iterate on, because no two runs then execute the same process. You do not name a tier — the script does.

**"It already has precedent in the repo" never licenses reduced review.** Bugs pre-exist; copying a pattern propagates them; the copy is the cheapest moment to catch one. `looper record finish` rejects any skip or escalation reason citing precedent. State a measurable reason (size, no logic touched, no runtime change) or run the gate.

If `looper plan` prints an alarm on stderr, a gate has failed to complete three or more times across recent runs. Read it — that's the signal to fix the gate, not to log it again. If it prints `review-loop alarm unavailable: …` instead, `looper stats --alarm` could not run (most often a run store it cannot read). The plan is still good, so carry on, but tell the user: until that is fixed, no gate is being watched.

## Step 0c: Backfill a deferred PR report (triggered)

The push-gate forces the order `loop → push → create PR` for a fresh branch, so the loop almost always finishes **before** a PR exists. The evidence and measurement gates (Steps 13 and 13.5) still run before the push; only *publishing* waits. Step 14 writes the summary comment, with the gates' evidence and measurement plan in its narrative, to `~/.claude/review-loop/run/<run_id>/pending-report.md` rather than dropping it, and keeps screenshots beside it in the run dir's `evidence/`. This step posts that once a PR appears, attaching the stored screenshots. It runs a gate only for a run that never ran it (`references/report-format.md` Step 0c step 2 says how to tell).

```bash
~/.local/bin/looper record pending --all
```

The pending files live in the run dirs, which every repo, branch and linked worktree shares; one left at the old place, `<git-common-dir>/info/review-loop-pending-report.<run_id>.md`, is moved into its run dir by `record pending`. `pending --all` prints every one of this repo's, one per line as `<path>\t<branch>`, where the branch is the one its run was planned on, whatever is checked out (a detached HEAD included). **Flush each against its own branch's PR, never against this one:** posting another branch's file here would put that branch's report and convergence label on the wrong PR. (Plain `record pending` lists only this branch's files; it is what left a report deferred on a branch you then left unflushed for good, which is why this step no longer uses it.) A file with no run record, or whose run recorded no branch or a detached `HEAD`, is named on stderr and stays in place: list it in the report rather than guess its branch.

For each listed branch, ask GitHub for its newest PR in any state, as a **lone** command (a `gh` that is chained, piped or captured runs inside the sandbox, where its TLS fails). It is REST, the route `looper` itself uses, because `gh pr list` is GraphQL and some sandboxes refuse GraphQL while REST works; write the colon as `%3A` and URL-escape a `#`, `&` or `+` in the branch name:

```bash
gh api 'repos/{owner}/{repo}/pulls?state=all&head={owner}%3A<branch>' --jq '.[0].number'
```

- **No PR for that branch** → leave the file in place and continue. A file whose branch never gets a PR (a run planned on `main`, say) stays, and is listed in every report under *Pending reports with no PR*, with its branch, until the user decides what to do with it. It is never deleted unposted: it is the only copy of that run's narrative.
- **A PR exists** (open, merged or closed) → flush that branch's files to it:

  ```bash
  ~/.local/bin/looper pr-flush -pr <n> -branch <branch>
  ```

  Run it with the sandbox off: it runs `gh` itself, and a sandboxed `gh` fails on TLS. For each of the branch's runs it checks the run belongs to the PR, skips the post when the run's `<!-- review-loop:run=<id> -->` marker already opens a PR comment gh's own user wrote (anyone can paste a marker, so another user's comment does not count), posts the file as it is with its `evidence/` (images and video attached, text files in a second comment), applies the `review:*` and `risk:*` labels the file's notes owe, and deletes the file once all of that succeeded. A run belongs to the PR when its planned head is in the PR's head, and either its recorded branch is the PR's head branch or its `head_at_finish` is in the PR's head too. A branch name can be reused, so a run that fails this is another PR's. It prints one line per run: `<run id>`, a tab, the outcome, a tab, and why.
  - `posted` or `landed`: done. `landed` means an earlier flush had already posted it.
  - `none`: the run has no pending file; nothing to do. With no `-run-id` and no file on the branch, it prints no line at all, says so on stderr, and exits 0.
  - `skipped`: not this PR's run. Treat its branch as having no PR for that file.
  - `kept`: something failed or could not be checked. Exit 1 says at least one was kept. The file stays, the next Step 0c retries it, and its marker then stops a repost. List it in the report with the line's reason. A retry cannot fix every reason, so first **Read `references/report-format.md`** and follow the recovery its *Backfilling a deferred report* section gives for that reason: step 1 for `the comment failed` (GraphQL refused while REST works, or an upload rejected on GHES) and for a failed text-evidence comment, step 3 for `a label command failed`. A failed media comment (`the report had landed without its media`) has no REST fallback, since REST cannot attach: the next flush retries it, and where uploads are refused for good, attach the files by hand in the browser under the marker `<!-- review-loop:run=<id> media -->`. `older run <id> was kept` needs nothing of its own: fix that older run's reason, and the next flush clears both.

  Then, for this branch's file only, and only when its line reads `posted` or `landed`, **Read `references/report-format.md`** and follow steps 2 and 4 of its *Backfilling a deferred report* section.

## Step 2a: Cheap record checks (always), then the learnings sweep (triggered)

The two checks below run on **every** run. They used to sit under the triggered sweep, whose own opening says to skip the step entirely when compaction is not due — true on ~95% of runs, and on every run where a deferred finding could wake up. Re-surfacing is the only thing keeping a deferral from being silently permanent, so it cannot live behind an unrelated trigger.

Two cheap no-LLM checks, always:

```bash
~/.local/bin/looper deferred
python3 ~/.claude/skills/review-loop/upstream-check.py
```

`looper deferred` exits 0 with a report. Exit 1 means the ledger exists but cannot be read, or a pin in it cannot be checked, and stderr names which. Fix that before trusting an empty worklist: the report it replaces would have been wrong, not empty. `looper threat-model` in Step 2b fails the same way.

**`looper deferred` — findings whose grounding may have expired.** A reachability deferral is a
grounded judgment, not a dodge: the review happened, the finding is real, and the only claim is
that nothing exercises it *today*. The hazard is that such a deferral is right when written and
silently permanent afterwards. "No async Sketch exists, so two draws cannot overlap" stops being
true the moment someone writes the second Sketch — which is exactly when the finding matters and
when nobody remembers it exists.

- **`stale[]` is a worklist.** Each entry's cited file has moved, so re-read the grounding. It
  either still holds (re-pin to the current sha), no longer holds (the finding is live — route it
  into this run as a cycle-1 finding), or the code is gone (delete the entry). Do not leave a
  stale entry stale.
- **`unpinned[]` is a defect in the record**, not a finding. An entry with no `[file:line @ sha]`
  can never be marked stale, so it will survive the change that invalidated it. Pin it or delete it.
- **`broken_pins[]` is worse than unpinned.** The sha does not name a commit in this repo — a typo,
  a rebased-away commit, one copied from elsewhere — so staleness can never be computed for it,
  while the entry still *looks* pinned and therefore stays out of `unpinned[]`. Re-pin to a sha that
  resolves. An entry shaped `{line, malformed}` is pin-shaped text that does not parse as a pin (a
  stray space, an upper-case or six-character sha, a range written `1-`), quoted as written: rewrite
  it as `[path:line @ sha]`, `[path:start-end @ sha]`, `[path:206,225-231 @ sha]` (a comma list, no
  spaces) or `[path @ sha]`, with a 7-40 character lower-case sha. A line may carry several pins, and
  every one is checked.
- **`unguarded[]` is the question never asked.** The `Guard:` line records what would now fail if the
  grounding broke, and "none, because …" is a valid answer; a missing line means nobody considered
  it. Add the line.
- **`merged[]` is fixed deferrals to delete.** Each entry carries a `RESOLVED @ <sha>` mark whose
  sha is already on the default branch: delete the entry. An entry resolved only on an unmerged
  branch is not listed, so dropping that branch does not lose the deferral. `null` means
  `origin/HEAD` is unknown, not that none merged. A squash merge leaves the sha off the default
  branch, so such an entry stays until it is deleted by hand.
- All five empty → continue; this costs one `git log` per entry.

**To defer a finding** (Step 8a routes it here; never auto-apply a finding you are deferring),
append to `<store>/deferred.md`:

```
- DEFERRED <date> (run <run_id>): <the finding, stated as the defect it is>
  Grounding: <the specific fact that makes it unreachable today>. [<file>:<line> @ <sha>]
  Guard: <the assertion that now fails if the grounding breaks, or why none was cheap>
```

The pin goes on the file whose change would invalidate the grounding — the type, the interface,
the registry — not on the code that would break.

**Add a guard when one is cheap.** *Cheap* means expressible as an assertion inside an existing
test or check, with no new file and no new dependency. If it is cheap, just add it: a tripwire that
fails the moment the grounding breaks beats a note that something should be re-read. If it is not
cheap, weigh how bad the defect would be against the cost of adding and maintaining the guard, and
record the answer on the `Guard:` line either way — including "none, because …", so the next reader
knows it was considered rather than forgotten.

**To resolve a deferral** (a run fixed the deferred defect), do not delete the entry: the fix is
on this branch only, and the store is shared with every other branch. Add a line under the entry
naming the commit that fixed it, on its own line (a leading dash and one space, as in
`- RESOLVED @ …`, is allowed):

```
  RESOLVED @ <sha> (run <run_id>)
```

`looper deferred` lists the entry under `merged` once that sha is on the default branch, and it is
deleted then.

`references/security-review.md` vendors Anthropic's `/security-review` prompt, which is compiled into the Claude Code binary and so updates silently whenever Claude Code does. On `drift: true`, note it in the Step 14 report and offer once to diff (`--extract`) and reconcile — never block the run, and never auto-adopt: some departures are deliberate.

### Learnings staleness sweep — triggered, not every run

When Step 0 reports `learnings_compaction_due = true` (≥40 entries), run the relevance-based sweep **once here, before the review agents**, so the whole run uses the slimmed file — then skip it for the rest of the run. Otherwise skip this subsection entirely. Procedure (dead-path + stale eviction, dedup/promote, one compaction subagent): **Read `references/staleness-sweep.md`**.

## Step 2b: Threat model — bootstrap, staleness, update

Runs **once per run, before the loop** (the artifact is repo-scoped, not cycle-scoped). Maintains `<store>/threat-model.md`, the only place repo-specific security context survives between runs. Every worktree of the repo shares it, so edit the affected sections and claims in place; never rewrite the whole file. **Read `references/threat-model.md`** for the file format, the bootstrap brief, and the update brief.

```bash
~/.local/bin/looper threat-model
```

Exit 1 is the failure Step 2a describes for `looper deferred`: fix what stderr names before reading `exists: false` or an empty `stale` as the answer. `looper plan` already plans this step on such a failure, with the command's sentence in the reason.

- **`exists: false`** → run the **bounded bootstrap** (one `sonnet` agent, hard caps: ~30 files read, ~60 lines written, four questions only). Skip entirely on a repo with no attacker-reachable surface — write one line saying so, so the next run doesn't retry.
- **`exists: true`** → run the **update agent** (one `sonnet` agent) with the script output plus this cycle's diff. `stale[]` is the exact worklist: each entry's cited file changed since its commit pin, so the claim needs re-reading and then re-pinning, rewriting, or deleting. `broken_pins[]` is the worse case and belongs on the same worklist: the sha does not resolve here, so staleness can never be computed for that claim while it still *looks* pinned and stays out of `uncited` — and for a `Not an issue here` dismissal, which is the security review's per-repo suppression channel, that is a suppression nothing ever re-examines. Re-read it and re-pin at `HEAD`, or rewrite or delete it; a `{line, malformed}` entry is a pin written wrong, fixed by rewriting the pin. `claims` counts OBSERVED claims (each `OBSERVED:` line opens one, and its pin may sit on a continuation line), and `uncited` counts the claims with no pin anywhere in their block. The agent names every "Not an issue here" or "Watch this spot" entry it rewrote or deleted; carry that list into the Step 14 report, since those are the user's entries. Skip the agent entirely only when `stale` **and** `broken_pins` are empty and the diff touches no security-relevant surface.

Every claim is **OBSERVED** (verified, carries `[file:line @ sha]`) or **INFERRED** (unverified, uncited). The consumer treats OBSERVED as fact and INFERRED as a hypothesis to check. This split exists because the user is not a security expert and cannot audit this file — it makes a wrong inference cost a redundant check rather than a missed vulnerability.

## Step 3b: Trivial-diff fast path

Before entering the main loop, check the diff size. Step 0's `looper context` already reports this — `fast_path_eligible_by_size` is the `< ~30 semantic lines` test, and `diff_stat` shows the breakdown (fall back to `git diff --stat origin/<base_branch>...HEAD` if you don't have the JSON). If **all** of these hold, skip the 6-way fan-out and run a **single combined reviewer** instead:

- `fast_path_eligible_by_size` is true (fewer than ~30 lines of review surface — a 400-line lockfile regeneration or a whole-file reformat can qualify, and `sizing_excluded` says why), and
- no single hunk touches program logic — the diff is confined to docs, comments, config/manifest values, dependency-version bumps, or string/copy edits.

When in doubt (any logic touched, or borderline size), do NOT take the fast path — run the full loop. The fan-out's value is independent perspectives on substantial code; a typo or a version bump doesn't earn six agents plus scorers.

**Think the full loop is overkill for a diff that fails this test? Measure, or go wider — do not ask.** This used to send a 🔀 AskUserQuestion. It was the wrong instrument: every such ask this skill has produced traced back to a number here measuring the wrong thing, so the user was being asked to adjudicate a mismeasurement rather than a judgment. Two rules replace it:

- **The question is WIDTH, not tier.** The tier floor is not yours to lower — `looper record finish` refuses a tier below the plan's floor with a hard exit, and Step 0b above says so. What *is* yours is how wide the fan-out goes inside that tier: how many batches, how many instances per file-scoped agent. That is the choice the ask was really about, and it is measurable. Measurable means a field in `looper context`'s or `batch-files.py`'s output, or a count you can print: `semantic_lines`, `review_delta_lines`, `sizing_excluded`, `near_duplicates`, "no file in the diff is reachable from an entrypoint".
Take the number and move, and record it: `looper record cycle --width-reason "<field>=<value>"` stores the measurement beside that cycle's `--agents` count. It goes through the same banned-reason funnel as every other free-text reason, so an enumerated precedent phrasing is refused there too.
- **When no number decides it, take the WIDER option.** Not an ask. An unmeasurable hunch that a fan-out is excessive is exactly the hunch this skill exists to overrule, and the cost of being wrong is asymmetric: a redundant agent costs tokens, a skipped one ships the bug. This also makes the honest path and the cheap path the same path in a headless or subagent run, where there is no one to ask. Note that a size hunch is **not** rejected at write time — `BANNED_REASON` enumerates precedent and convention phrasings only, and it is a speed bump rather than a guarantee even for those: an unenumerated precedent phrasing passes too, which is how "consistent with existing patterns in the repo" walked through until it was added. Nothing downstream will catch "this looks small" for you. This bullet is the handler.

Never narrow silently: pass `looper record cycle --width-reason` when you record the cycle (Step 10 shows it), which is where a width reason goes. Nothing *requires* it — the flag is optional and an empty value is accepted — so a `width_reason: null` row is on you, not on the tool.
Nothing aggregates those reasons yet — `looper stats --alarm` reads gate completions and abandonment reasons, never width — so a wrong threshold here surfaces through `looper stats`' `cycles / agents / mean agents per run` figures plus reading the recorded reasons, not through an alarm. Note that `tier_executed` cannot show it: that is a tally over skipped/carried/fast/full/partial, and two runs of the same tier at three and thirty agents are indistinguishable in it.

**Fast path:** run **no conditional agents** (#7–#10) — a logic-free sub-30-line diff can't earn a structural proposal, an intent reconciliation, or the `gh` calls Agent #10 costs. Still run the Step 4a code-analysis pass (it's a deterministic subprocess, near-zero token cost, and catches secrets/SAST) and, when the repo opted in, the Step 4c mutation pass, then spawn **one** review subagent (`model: sonnet` — a sub-30-line, logic-free diff doesn't earn the top tier) covering the union of Agents #1 (CLAUDE.md), #2 (bugs), #4 (comments), and the security review's Stage-1 finder — pass it the diff, the learnings file, the threat model, and the style default. Score its findings with **one** batched Haiku scorer (Step 6), then run Steps 7–14 exactly as normal (auto-fix / ask / test / commit / evidence gate / push). Report it as a single fast-path cycle. If that reviewer surfaces anything that changes program logic (an applied fix that isn't doc/config/comment-only), fall back to the full loop from cycle 1 — the fast path's premise (no logic under review) no longer holds.

### Fast-path re-entry — the follow-up commit after a clean exit

You already ran the loop this session, reached a clean exit, then made a **small follow-up commit** (a comment, a doc line, a config tweak) — often to satisfy review feedback or your own polish. The pre-push gate will (correctly) block it: the tip changed, so this exact state hasn't been reviewed. **Do not** reach for `record-reviewed.sh` by hand to clear it — that stamps "reviewed" on something the loop never saw (see Step 14).

Instead, re-enter here cheaply. Step 0 already found the sha and sized the delta — `last_reviewed_sha` and `review_delta_lines`, with `fast_path_eligible_by_delta` as the size verdict. Diff against it (`git diff <last_reviewed_sha>..HEAD`); that diff is what Step 0b's `--delta-logic` answers about. The plan's `tier_floor` then reflects that answer. It is `fast` only when `fast_path_eligible_by_delta` is true and you passed `--delta-logic no`. Otherwise it is the branch's floor, and that floor still holds: the floor is a floor, and judging the delta small yourself does not lower it. Then:

- **Fast-path-eligible** (`fast_path_eligible_by_delta` is true, `--delta-logic no`, and the plan's `tier_floor` is `fast`) → run the fast path on the delta only: Step 4a static analysis (plus the Step 4c mutation pass when opted in) + one combined reviewer + one scorer, then Step 14 as normal (finish the record, post or defer the summary comment, push check, then `record-reviewed.sh` on `push: true`). This is ~10 seconds, plus the mutation run when there is one, and ends with a *legitimate* reviewed stamp.
- **Genuinely beneath even that** (e.g. a one-word typo fix in a comment) → `record-skipped.sh "<reason>"` (Step 14). Honest, auditable, one line.
- **The tip changed only because of a rebase or amend, with no content change** → nothing to do. The `post-rewrite` hook already carried the record by `patch-id`. Do not reach for `record-skipped.sh` to paper over a rewritten sha. If the record did not carry, treat the delta as unreviewed — usually because the patch differs, but confirm the hook is actually installed here before concluding that, since an uninstalled hook is silent in exactly the same way.
- **Touches logic, or you're unsure** → answer `--delta-logic yes`, and run the full loop from cycle 1 on the delta at no less than the plan's floor. The re-entry is a shortcut for *trivial* follow-ups, not a way to shrink review of real changes.

The point: make the honest lightweight path as cheap as the dishonest shortcut was, so there's never a reason to fake the stamp.

## Step 4: Main Loop

```
cycle = 1
agent_cap = <the plan's agent_cap>   # cumulative agent budget for the whole RUN
agents_spent = 0                     # running sum of the --agents you record at j2

# ONE bound, in agents — not cycles. A cycle is not a unit of cost: one can be a
# 30-agent fan-out over 50 files and the next a single agent on a few lines, so a
# cycle limit bounds the wrong thing. There was also a `max_cycles = 3` here, and
# it made the agent cap decorative: at 6-10 agents per cycle, three cycles never
# reach 40, so the cycle limit always bound first and `capped` was unreachable.
# Checked against the fan-out you are ABOUT to spawn, not after the fact: testing only
# `agents_spent < agent_cap` let a 30-agent cycle entered at 39 finish at 69, so the cap
# was overshootable by a full cycle.
while agents_spent + <planned fan-out width this cycle> <= agent_cap:
    a. Run the code-analysis pass (Step 4a below): the code-analysis skill (--diff --fix) plus the project linter --fix if detected. Stage what changed; collect the deterministic tool findings.
    a2. If the repo opts in to mutation testing (a root package.json script `test:mutation:changed`), run the mutation pass (Step 4c) once, against this cycle's review scope. Its survivors on changed lines join the cycle's findings; a failed run is a skipped check, never a pass. Once a pass times out, the remaining cycles' passes are not run (the helper returns `failed` at once) and are reported as not checked.
    b. Run the parallel review subagents (Step 5) over this cycle's REVIEW SCOPE (see below). Each returns findings + suggested fixes. In cycle 1 only, and only if Step 4b (run once, before the loop) established a reviewable intent, also spawn Agent #9 (intent reconciliation).
       REVIEW SCOPE:
         - cycle 1: the full branch diff, `git diff origin/<base_branch>...HEAD` — nothing has been reviewed yet.
         - cycles 2+: only the changes THIS loop has made since it last reviewed, i.e. `git diff <prev-cycle-sha>...HEAD`, where `<prev-cycle-sha>` is the tip the previous cycle reviewed, before its fix commit(s), so the diff is exactly those fix commits. The rest of the branch was already reviewed in cycle 1; re-reviewing it re-pays the whole cost for code that didn't change. Reviewing the fix delta still catches fix-induced regressions, which is the only new risk a later cycle introduces.
       Record the sha each cycle reviewed, before its fix commit (Step 10), so the next cycle can diff against it.
    c. For each finding, spawn a Haiku scorer subagent (Step 6). Score 0-100.
    d. Bucket by score AND risk profile (Step 8a):
       - structural (Agent #7) or intent-reconciliation (Agent #9), ≥40 → ask-user; <40 → report-only (never applied by score; Step 8b may settle one on recommendation)
       - ≥80                              → auto-fix
       - 50-79 + low-risk                 → auto-fix (no ask)
       - 50-79 + high-risk                → ask-user
       - <50                              → skip
    e. Make Step 8b's decisions on the ask-user bucket (apply / skip / ask) without acting on them yet. If the auto-fix bucket is empty, Step 8b would apply nothing and ask nothing (every ask-user finding is a recommended skip, or there are none), AND the code-analysis pass made no changes and surfaced no unresolved security/secret/SAST findings → record the cycle (step j2, `--applied 0`, no `--analysis-changed`) and EXIT LOOP (clean). That zero-fix row IS the proof of convergence; skipping it because the loop is ending makes the run indistinguishable from one that ran out of budget.
    f. Apply auto-fix bucket via Edit (Step 7).
    g. If ask-user bucket is non-empty, Step 8b: act on each finding you hold a clear recommendation for (apply or skip it, unasked), and batch only the rest into one AskUserQuestion. Apply approved fixes.
    h. If test command detected, run tests (Step 9). On failure → STOP LOOP, report.
    i. Commit this cycle's changes (Step 10).
    j. Append captured learnings to <store>/learnings.md (Step 11), deduping against existing entries.
    j2. Record the cycle: `looper record cycle --run-id .. --n .. --applied .. --asked .. --agents .. --width-reason ".."`
        (Step 10). EVERY cycle, including a zero-fix one — convergence is derived from these rows,
        and a run with none of them reads as "did not converge" at Step 14. Pass `--asked`: a cycle
        that applied nothing but routed findings to the user has NOT converged, and omitting the
        count is what made such a run read as converged with no disclosure.
    k. agents_spent += <the --agents you just recorded>; cycle += 1
       COUNT EVERY SUBAGENT, including the Step 6 Haiku scorers — not just the review
       fan-out. Scorers are roughly one per agent that returned findings, so counting
       only reviewers makes the cap undercount real spend by about half.

If the loop exits with work still outstanding:
    Say so, and list the remaining findings. `convergence` is derived from the
    cycle rows, not from this report: spending the budget with no asks owed derives
    `capped`; stopping for any other reason (an interrupt, a test failure), or finishing
    with asks left open even when the budget is also spent, derives `halted`, and both push with a disclosure rather than stalling. That holds
    when this session goes on to finish the run; a session that died before
    Step 14 is abandoned instead (references/finish.md) and the tip gets a fresh run.
    The last cycle's row (outstanding work: applied > 0, asked > 0, or the analysis pass
    still changing files) is what makes this derivable rather than asserted. Not converging
    no longer blocks the push — Step 14 pushes with the `disclose` line the checker emits,
    and records the reviewed sha on any `push: true`. Stranding the commits only moves the
    decision back to the user.
```

On a clean loop exit, run the manual-testing evidence gate (Step 13) before the final report/auto-push (Step 14), whether or not a PR exists yet. If the gate's testing uncovers a real issue, fix + commit + restart the loop from cycle 1 (see Step 13).

## Step 4a: Code-analysis pass (deterministic tools)

Loop step (a). Runs at the top of every cycle, before the review agents. This is the deterministic counterpart to the LLM review — the review agents (Step 5) deliberately ignore linter/typechecker territory because this pass owns it.

**1. Run the code-analysis skill, scoped to the diff, with autofix:**

```bash
python3 ~/.claude/skills/code-analysis/code-analysis.py . --diff --fix --exit-zero
```

It detects the repo's languages/configs and runs the curated analyzer set (ESLint/Biome/oxlint, Ruff, RuboCop, Stylelint, golangci-lint, govulncheck, gitleaks, Semgrep, actionlint, zizmor, markdownlint, hadolint, shellcheck, jsx-a11y, pa11y, …), applies safe autofixers, and writes `.code-analysis/summary.json` + `report.md` (git-ignored — never appears in the diff). Stage whatever the autofixers changed.

**2. Then run the project linter --fix if one was detected** (Step 3) — it catches formatting (Prettier), type-checking (tsc), and custom lint rules the analyzer set doesn't replicate. Stage those changes too. `lint_fix: true` in the context means the detected `lint_cmd` rewrites files when it runs: for a Go module that is `go fmt ./... && go vet ./...`, and `go fmt` reformats in place, so check `git status` after it and stage what it changed (the test command there is `go test ./...`).

**3. Read `.code-analysis/summary.json` and fold the *remaining* (non-autofixed) findings into the cycle:**

- **Security / secrets / SAST** — findings from `gitleaks`, `semgrep`, `brakeman`, `govulncheck`, `zizmor`: treat each as a high-confidence (≥80) finding. **Do not Haiku-score them** — the tool already verified them. Attempt a fix and route through Step 7 / Step 8a exactly like a review-agent finding (the risk profile still decides auto-apply vs. ask). These are the ones that matter.
- **Quality / style residue** — anything the autofixers couldn't fix: don't run it through the agents or Haiku (deterministic, mostly low-value). Carry the per-tool counts into the final report (Step 14).
- **Errored tools are not scanned, never zero findings.** `summary.json` lists them in `tools_errored` (each result's `status` is `"error"`, with its exit code or reason), and its `clean` is true only when every selected tool completed and found nothing. `--exit-zero` hides the errored exit code, so read the field; do not infer a clean pass from the exit status or from an absent count. A security tool that errored (gitleaks, semgrep, govulncheck, zizmor, brakeman) means that class went unchecked this cycle: name it in the Step 14 report as not scanned (`references/report-format.md`'s static-analysis line has a slot for it), and never cite it as evidence for step e's "surfaced no unresolved security/secret/SAST findings". Under the sandbox an ephemeral runner that could not fetch its tool shows up here.
- **Skipped tools** — if the run skipped analyzers (not installed, no ephemeral runner) and you can prompt the user (main interactive agent, not a headless subagent), offer once to install them (use each entry's `install_hint`) and re-run. In a subagent run, just note the skips in the report; never block.

## Step 4c: Mutation pass (opt-in)

Loop step (a2). Agent-written tests that nobody reviews line by line can pass without checking anything; a mutant that survives on a line the branch changed is that gap, found by a tool. A repo opts in by defining a root `package.json` script `test:mutation:changed` (contract in the reference). Without it this step runs nothing and writes nothing.

```bash
python3 ~/.claude/skills/review-loop/mutation-check.py run --base <this cycle's base> --out <run dir>/mutation-c<N>
```

`<this cycle's base>` is the base this cycle already diffs against: `origin/<base_branch>` in cycle 1, the previous-cycle marker on cycles 2+ (the tip the previous cycle reviewed, before its fixes: Step 10), `last_reviewed_sha` on a fast-path re-entry. Always pass it; never let the script fall back to its own default, which is usually a local `main` that may be stale. The fast path runs this step too. Always start the call with `run_in_background: true`, right after the code-analysis pass, and collect it before Step 8a: a large diff runs past the 600-second foreground cap, and a call cut off there writes no verdict.

- `status: "absent"` → not opted in; nothing to record.
- `status: "ran"` → each entry in `findings` is a `Survived` or `NoCoverage` mutant on a changed line, already phrased as a test gap ("no test fails if `>=` becomes `>` at file:line"). They skip Haiku scoring and route as auto-fix (Step 6, Step 8a). Any file in `unmutated` (a changed source file, tracked or untracked, that no report covers) was not mutated; name it in the report. It is not a failure, since a Stryker config may leave a file out on purpose.
- `status: "failed"` → the check did not run; its `reason` says why. Record it as a skipped check (Step 14) with that `reason`, name it in the report as not checked, and carry on. Never read it as zero survivors. After a timeout, every later cycle's `run` in this run returns `failed` at once without running the script, so record those cycles as not checked too.
- no `<out>.json` once the background call has ended, and its output is not `status: "absent"` (`absent` is the one verdict written to no file) → the check did not run (killed, out of memory, session ended); record and report it exactly like `failed`. `run` (and `verify`, for its own `--out`) deletes any earlier `<out>.json` as soon as its arguments parse, so a file that is there is this run's verdict, unless the call exited non-zero without printing a verdict (a usage error, or the earlier file could not be deleted): that is not checked too.

**A mutation fix counts only once a rerun shows that mutant killed.** One fixer subagent writes or strengthens tests, then `mutation-check.py verify` re-runs the script and confirms each mutant by exact location; test edits that killed nothing are reverted, and every mutant not confirmed killed, including the ones the fixer judged equivalent or noise, is listed in the report rather than dropped. **Read `references/mutation-testing.md`** for the script contract, the fixer brief, the verify step and the recording rules before running this step's fixes.

## Step 4b: Establish PR Intent (for Agent #9) and capture the spec artifact (for Agent #11)

Agent #9 (intent reconciliation, Step 5) reviews the change against what it is *supposed* to do, so it needs an accurate statement of intent — and it must be **intent, not a description of the code**. Establish this once, before the loop.

1. **Gather intent sources** (most trusted first): the linked issue / acceptance criteria, the PR description, the branch's commit messages, the title. With no PR yet (local branch), the commit messages + issue are the intent.
2. **Gate — decide whether Agent #9 runs at all.** Skip it (and the rest of this step) when the change has no reviewable intent to model against: dependency bumps, pure refactors/renames, formatting, config-only changes, or any diff whose purpose can't be stated as intended *behavior*. It earns its cost only on feature / behavior-changing work with a derivable goal.
3. **Build the intent statement — do NOT edit the PR description here.** Distil the sources into an internal statement of the change's purpose and intended behavior for Agent #9. Keep it to GOALS ("users can reconnect a third-party account"), never claims about what the code does or that an edge case is handled — an intent derived by reading the implementation just mirrors the code and blinds Agent #9 to the omissions it exists to catch. If the sources are too thin to state a goal: derive one from the issue/commits, or (interactive runs only) ask the author; if none can be established, gate Agent #9 off (step 2). The description itself is made accurate and complete *later* — **Step 14 reconciles it against the final reviewed change**, when doing so is safe (the code is final, so describing it can't launder a bug into intent) and useful (the PR ends merge-ready).
4. The resulting intent statement is what Agent #9's stage 1 consumes. Treat it as *desired behavior to be verified against the code*, not as ground truth about what the code does.
5. **Capture the written spec artifact, if one exists — this is separate from the intent statement.** Intent is *distilled goals*; the artifact is *the text someone wrote down and is accountable to*: an agent brief comment on the issue, a linked issue body with acceptance criteria, or a spec file under `docs/`/`specs/`/`.scratch/`. Fetch it **verbatim** (`gh issue view <n> --comments`, run as a lone command) and keep it as-is — Agent #11 quotes its lines, so paraphrase destroys the point. Save what it printed to `<run dir>/spec.md` with the Write tool rather than a shell redirect (a redirected `gh` runs sandboxed, and one such fetch wrote 0 bytes), then check the file is non-empty before #11 sees it. If several exist, prefer the most specific and most recent: an agent brief beats the issue body it was posted on. If none exists, record that and gate #11 off. If the fetch fails or returns an error instead of the text (e.g. a sandbox `Forbidden`), treat it the same way — gate #11 off and say so; never hand #11 an error message as its spec. This is a fetch, not a judgement call — do not synthesise an artifact from the code or the commits; a spec derived from the diff can only ever agree with it.
6. **While intent is in hand, draft the measurement hypothesis** for Step 13.5 — one line: the user-visible effect this change is supposed to produce, stated directionally ("fewer users drop at the mapping step"). It costs nothing here and it's the honest version: written from the goal, before you've seen which numbers happen to be available. Carry it to Step 13.5, which turns it into a plan and verifies the instrumentation. Skip if that step's gate obviously won't fire (no user-facing behavior changes).

## Step 5: Parallel Review Agents

Spawn the review subagents in parallel (single message, multiple Agent tool calls). Agents #1–#4 and #6 always run; the **security review** (which replaces the old Agent #5) runs alongside them on every cycle — see below. Agents #7 (structural simplification) and #8 (observability & cost coverage) run **only on substantial diffs**; Agent #9 (intent reconciliation) runs **only in cycle 1 and only when Step 4b established a reviewable intent**; Agent #10 (prior review feedback) runs **only in cycle 1 and only when `gh` can reach the repo**; Agent #11 (spec conformance) runs **only in cycle 1 and only when Step 4b captured a written spec artifact** — see each agent's gating rule.

**This cycle's review scope** (Step 4 loop, step b): `git diff origin/<base_branch>...HEAD` on cycle 1, or `git diff <prev-cycle-sha>...HEAD` on cycles 2+. Below, "the diff" means this scope; "the whole changed files" means those files' full contents at HEAD.

**Two agent classes — they get different context:**

- **File-scoped** — **#1 standards, #2 bugs, #4 comments**. These reason *within* a file, so give them the **whole changed files**, not just the diff. Omission bugs — state that should reset/invalidate but doesn't, a contract left unenforced, an error path that logs instead of throwing, a flag set before the action it gates — are invisible in a diff-of-additions and only surface against the full file. (Measured on this skill's eval: whole-file flipped a modified-file omission miss from 1/3 → 3/3; diff-only stayed blind. See `evals/`.)
- **Diff-scoped** — **#3 history, #6 tests, #7 structural, #8 observability & cost, #10 prior review feedback**. These reason *across* files and relationships, so give them the whole cycle diff (they may still read *beyond* it per their rules — the scope only bounds what counts as "under review"). One agent each.

**Batching the file-scoped agents (context budget).** Don't hand one agent every changed file (attention dilutes — measured: whole-PR context tanked recall to 0) nor spawn one agent per file (needless fan-out and cost). Instead run:

```
python3 ~/.claude/skills/review-loop/batch-files.py <this-cycle's diff-range>
```

It bin-packs the changed files into **batches under a ~1500-line whole-file budget** and lists any oversized file to handle by diff-plus-enclosing-scope. **Spawn one instance of each file-scoped agent per batch, in parallel**, each receiving the whole contents of its batch's files plus the diff of what changed in them. On a normal PR this is a single batch = one instance each (identical to before); it only fans out when the changed files exceed the budget — which is exactly where attention-splitting starts to hurt. Batches are disjoint file sets, so instances of the same agent never produce duplicate findings.

**`near_duplicates` is the width answer, so don't re-derive it by eye.** Packing by file *size* alone measured the wrong thing: nine test suites received one identical check-count guard, split across four batches, and cost twelve agents for a change there was mostly one of — and the width then looked like something to ask about. Six of the nine suites normalize to one fingerprint there; `runlog.test.sh`, `context-sizing.test.sh` and `review-stats.test.sh` carried additional edits and correctly do not group. Any batch figure here is range-specific and not a general ratio — on `aaaebb4...1de3722` collapsing changes nothing (four batches either way), while on this branch it is five without and four with. An earlier version of this paragraph advertised four-to-three on that first range; that reduction existed only because the budget was not counting the sibling hunks the agents are told to read, and it disappeared once they were counted. The mechanism is sound, the saving is smaller than first claimed, and it is the collapsed *agent count* that reliably drops rather than the batch count. The script normalizes each file's hunks (whitespace collapsed, integer literals folded) and keeps one representative per identical-edit group. For each entry in `near_duplicates`, give the representative's agents the whole representative file as usual, plus **each sibling's hunk and the value that differs in it** — nothing else. Reading nine copies of one edit does not find a tenth file that should have had the edit and doesn't; only enumerating the files that should carry it does, which is a separate check and belongs in the mechanical batch.

**Shared agent inputs go in the run dir** (`~/.claude/review-loop/run/<run_id>/`, Step 0 says why). Write the diff, the spec artifact, the prior PR comments and any shared brief there and pass agents the absolute path. It is per run, so there is nothing to clear and no other session's files to collide with.

Each agent must also receive:

- The *Scratch files* rules from `references/agent-roster.md`, verbatim, with the run dir's path filled in

- The contents of `<store>/learnings.md` if it exists, with instructions: "If a finding matches anything in the Dismissed list, do not flag it."
- The agent's specific focus (below)
- The style default below (verbatim)
- A required output shape: a JSON-like list of `{file, line_range, description, suggested_fix, reasoning}`

**Model tier (pass to the Agent tool's `model` param):** pin **every** review agent to `sonnet`. Rationale and the decision record: `references/model-choice.md` (short version — Sonnet 5 lands near Opus 4.8 on review-defect-finding, so the top tier no longer buys enough to justify its cost, and a single review fan-out was burning a whole Opus session).

- **All review agents — pin to `sonnet`**: **#1 standards**, **#2 bugs**, **#3 git history**, **#4 comments**, **#6 test coverage and quality**, **#7 structural**, **#8 observability & cost**, **#9 intent-recon**, **#10 prior review feedback**, and both stages of the **security review**.

**Read `references/agent-roster.md` before spawning.** It carries the style-default paragraph every agent receives verbatim, plus the focus brief for each of #1–#6:

| # | Agent | Scope |
| --- | --- | --- |
| 1 | Standards compliance (CLAUDE.md + smell baseline) | file-scoped, whole-file, batched |
| 2 | Bug scan — commission *and* omission | file-scoped, whole-file, batched |
| 3 | Git history | changed regions, via `git log -p -L` / `git blame` |
| 4 | Code comments compliance | file-scoped, whole-file, batched |
| — | **Security review** (replaces #5) | diff + threat model — **`references/security-review.md`** |
| 6 | Test coverage and quality (incl. the test-smell checklist) | diff |

### Security review (replaces Agent #5) — **Read `references/security-review.md`**

Not one of the numbered roster agents any more. It is Anthropic's `/security-review` prompt, vendored, whose exclusion list and precedents were tuned on production false positives across many repos — plus two additive departures: the **threat model is injected** rather than re-derived each run, and findings **route into the loop** instead of terminating in a markdown report.

Two stages, and the fan-out is on *verification*, not discovery:

1. **Finder** — one `sonnet` agent. Gets the cycle diff, the changed files, the threat model, and the learnings file.
2. **False-positive filter** — **one `sonnet` subagent per finding, in parallel**, each returning a confidence 1-10. Usually 0-3 of these; on a clean diff, zero.

**Runs every cycle** except the fast path. **On cycles 2+, run it only if a security fix was applied last cycle**, scoped to the applied hunks — authorization fixes are always-ask, so the user is their sole reviewer, and nothing else re-reads them.

**Do not "improve" the exclusion list from first principles.** Amend it only through the threat model's per-repo override (`## Not an issue here` / `## Watch this spot`), which is evidence-backed by construction.

### Agents #7, #8, #9, #10, #11 — conditional (focus detail in `references/conditional-agents.md`)

Evaluate each gate every run; the gate is here, the focus/scoring/routing is in the reference. When a gate fires, **Read `references/conditional-agents.md`** for that agent's full instructions before spawning it.

- **#7 Structural simplification** `[sonnet]` — spawn on **substantial diffs**; skip when ALL hold: diff < ~150 changed lines, no file past ~800 lines, and pure bugfix/config/dependency bump. Reads beyond the diff. Scored on value-vs-risk, **never applied by score** (Step 8b at ≥40, report-only below).
- **#8 Observability & cost coverage** `[sonnet]` — spawn when the diff is substantial/risky (#7's threshold) **AND** either the repo has an observability convention (logger/metrics/error reporter) **or** the diff touches a metered resource (paid API, LLM call, CI workflow, cron schedule, queue, cache, storage). Skip the observability half if the project logs nothing. Normal Step 6 rubric; fixes usually additive/auto-applied.
- **#9 Intent reconciliation** `[sonnet]` — spawn **only in cycle 1** when Step 4b established a reviewable intent. Two stages in separate contexts (spec from intent only → reconcile against code). **Never applied by score** (Step 8b at ≥40, report-only below); highest false-positive rate — lean on the Dismissed list.
- **#11 Spec conformance** `[sonnet]` — spawn **only in cycle 1**, and only when Step 4b captured a **written spec artifact**. Checks the diff against that text on three axes: requirements missing/partial, behaviour present that the spec never asked for (scope creep), and requirements implemented but implemented wrong. Every finding quotes the spec line. **Bypasses Step 6 scoring entirely and is always ask-routed**; reported in its own section so a spec miss can never be outranked by a style nit. Distinct from #9 — #9 *derives* expected behaviour and hunts omissions; #11 *checks against text someone wrote*.
- **#10 Prior review feedback** `[sonnet]` — spawn **only in cycle 1**, and only when `gh` is authenticated and the repo has a GitHub remote. Mines review comments on past merged PRs that touched the same files and checks whether any apply again here. **You fetch the comments, not the agent:** an agent's `gh` runs inside the sandbox, where its TLS fails (`x509: OSStatus -26276`), and it returns an empty skip. Fetch them with lone `gh` commands into `<run dir>/prior-comments.txt`, check that file is non-empty, and hand #10 the file; the reference has the commands. Skip on a repo with no PR history for the changed files. Normal Step 6 rubric; findings carry a citation to the prior comment.

## Step 6: Haiku Scoring

**Gate: if Agent #9 fired, its Stage 2 (reconcile) must have returned before scoring starts.** Stage 2 depends on Stage 1's output, so it can never be in the same parallel batch — a batch that includes #9 has only launched Stage 1.

**Mutation findings (Step 4c) do not come here either.** The tool has already shown that no test fails with the mutant applied, so like a SAST finding they go straight to Step 8a. Each finding already carries its routing fields; pass it to `bucket.py` as the helper emitted it.

**Security findings and Agent #11 spec-conformance findings do not come here.** Spec findings carry their own severity in their three-way classification and are always ask-routed; scoring them would re-merge the axis this separation exists to keep apart.

**Security findings:** The security review's Stage-2 filter *is* their scorer (confidence 1-10 → score ×10); do not also run a Haiku scorer over them. Their floor is higher than the loop's general band — see `references/security-review.md`.

**Score per review agent, not per finding.** Spawn **one Haiku scorer subagent per review agent that returned findings** (so the scorers run in parallel, one alongside each finder). Each scorer receives that agent's *entire* finding-list and scores every finding in a single pass. Do NOT spawn one scorer per finding — that re-ships the diff once per finding and is the loop's biggest token sink. If a single agent returned an unusually large batch (>~12 findings), split it across two scorer calls to keep each pass careful, but never go back to one-per-finding.

The scorers stay independent from the finders (a fresh context that didn't generate the findings), so the quality intent — an independent rater — is preserved; you're only collapsing redundant diff copies.

Give each scorer:

- **Only the diff hunks the findings reference** — not the whole diff. Use the slicer to extract exactly those hunks deterministically:

  ```bash
  python3 ~/.claude/skills/review-loop/slice-hunks.py <diff-range> <file:start-end> [<file:start-end> ...]
  ```

  where `<diff-range>` is this cycle's review scope (`origin/<base_branch>...HEAD` on cycle 1, `<prev-cycle-sha>...HEAD` on cycles 2+) and each remaining arg is a finding's `file` plus its `line_range`. It prints only the hunks overlapping those ranges, grouped by file — no eyeballing, same slice every time. (For findings that cite code *beyond* the diff, the slicer won't capture it — read that region from the file and add it manually. This is expected for the file-scoped agents #1/#2/#4, whose whole-file review can flag an omission at an unchanged line, and for #3/#7/#8 by their nature.)
- The relevant `CLAUDE.md` paths
- The finding-list (each `{file, line_range, description, reasoning}`)
- The learnings file contents
- This rubric (verbatim), instructing it to **return one integer per finding, keyed by finding**, scoring each independently of the others in the batch:

**Read `references/scoring-and-routing.md`** for the rubric to pass verbatim (the 0-100 anchors, the Dismissed/Accepted adjustments) and for the two agents that score on a different basis — #7 structural on value-vs-risk, #9 intent on plausibility × impact-if-true. Neither is ever applied by score; at ≥40 they go to Step 8b, and below that they are report-only.

## Step 7: Apply Auto-Fixes (≥80)

For each ≥80 finding, in dependency order (same file → process top-to-bottom by line number to keep line refs valid):

1. Read the file
2. Apply the `suggested_fix` via Edit
3. If the suggested_fix is unclear or conflicts with current state, drop the finding to the 50-79 bucket so the user is asked

Mutation findings (Step 4c) are not applied by Edit here: the fixer subagent writes their tests, and `mutation-check.py verify` decides which of them count as applied (`references/mutation-testing.md`, *The fix path*). Do that before Step 9, so the tests that stay are the ones Step 9 runs.

## Step 8a: Risk profile — decide which 50-79 findings need a human

A 50-79 confidence score means *you* aren't sure, not necessarily that the *user's* input is required. Cheap-to-undo, low-blast-radius fixes don't deserve an interruption — just apply them and let the user override later if they object.

Before asking, classify each 50-79 finding on three dimensions. A finding goes to **auto-fix** when ALL of the following are low-risk; otherwise it goes to **ask-user**.

The three dimensions — **reversibility**, **blast radius**, **forward-binding** — and the hard rules that override the matrix are in **`references/scoring-and-routing.md`**. Read it before classifying.
**Bucket deterministically once each finding is classified.** After scoring (Step 6) and the risk classification above, assemble one JSON object per finding — `{id, agent, score, risk: "low"|"high", always_ask: bool, cost_recurrence, category, behavioral, observed_failure}`, with `agent` set to the exact ids the script matches (`7-structural`, `9-intent`, `5-security`, `5-security-authz`; anything else routes as an ordinary finding), and `always_ask: true` on an Agent #6 `Known-wrong expectation:` finding (rule: `references/scoring-and-routing.md`, *Known-wrong expectations*) — and route them with:

```bash
echo '<findings-json>' | python3 ~/.claude/skills/review-loop/bucket.py
```

**Four fields beyond the score, each closing a measured miscalibration:**

- **`cost_recurrence`: `"once"` | `"per-use"` | `"per-item"`.** Is the consequence paid once, or every time the system is used / per item it handles? Answer it about the *consequence*, never about the size of the fix. A recurring cost is never skipped on a low score — it floors to ask, because you are reading a diff and the diff cannot show you how often the operation runs. This exists because a cache-key change that re-rendered every prior artifact on each new opt-in was filed as a wording nit: one line, one file, soften the prose. The real cost was ~70 minutes of CI per rollout. The field is **required**, and an unrecognised value is **refused** rather than defaulted — neither a typo nor an omission may buy the cheaper routing. Omission was exempt at first, which ran the asymmetry backwards: mistyping `per_item` was refused while leaving the field out, which is what a serializer emits for a field you never filled in, routed as `once`.
- **`category`.** Set `"comment-accuracy"` for "this comment claims more than the code does". Counted apart from defects in the record and the report, because it is legitimate work but not defect-finding, and merging them makes a run look more productive than it was. **`"comment-accuracy"` together with a recurring `cost_recurrence` is refused as a contradiction** — a cost paid on every use is not a wording problem, and that pairing is precisely the mistake above. Decide which it is. The comments agent implies the category: a finding from `4-comments` with a recurring cost is refused whether or not you set `category`, since omitting the key is how the original mistake was filed.
- **`behavioral`: bool** — does the finding claim the program behaves wrongly, as opposed to being unclear, duplicated or badly named?
- **`observed_failure`: string** — for a `behavioral` finding, *the failure you watched happen before the fix existed*. A behavioral claim without one never auto-applies. One run "fixed" CRLF handling with a regex that already worked, and its verification, run only afterwards, passed exactly as it would have without the fix. **Construct the failing case and watch it fail first; a check that never saw the failure cannot tell a fix from a no-op.**

A contradiction refuses the whole batch, not just the offending finding — the one you described incorrectly is the one most worth looking at again.

It emits `{auto_fix, ask, skip}` applying the exact thresholds (≥80 → auto; 50-79 low-risk → auto, else ask; Agent #7/#9 and `always_ask` → ask at ≥40, report-only below; <50 → skip) so the routing can't drift between runs. The judgment stays yours — the *score* (Step 6) and the *risk* and *always_ask* flags (this step) — the script only combines them.

When auto-applying a 50-79 finding without asking, note it in the cycle commit message (Step 10's subject, then `(auto-applied low-risk: <one-line summary of each>)`) so the user sees what landed without their say-so.

If after Step 8a the ask-user bucket is empty, skip Step 8b entirely.

## Step 8b: Decide on recommendation, ask only what's left

For each ask-bucket finding, form your recommendation first: apply the fix, skip it, or which of several fixes. Then either act on it or ask.

**Why act unasked at all.** A transcript check on 2026-10-22 found about 45 Step 8b questions since late September that carried a "(Recommended)" option. Every one was answered as recommended; one of them was unclear, and the user asked for a clarification before taking the recommendation. The only overrides were on two questions that were not findings: a `/pilot` card proposing to skip a review, and a stuck CI runner. Questions with no recommendation were where the user actually chose. A question whose answer is always "as recommended" spends the user's attention and adds nothing.

**Still ask** — one batched AskUserQuestion, as below — when any of these holds:

- **No clear recommendation.** You would not pick the same option again on a re-read, or the choice turns on the user's intent or taste (which of several structural deletions to take, whether behaviour X was intended).
- **The suggested fix is unclear or conflicts with the current state** (Step 7, item 3).
- **A behavioral finding with no `observed_failure`** (`bucket.py` routes these to ask). It leaves this list only once you construct the failing case, watch it fail, and can state that failure as its `observed_failure` (Step 8a); then it is decided like any other finding.
- **A `CLAUDE.md` file or learnings entry says "always ask the user about X"** and the finding is about X. The user's own instruction outranks the acceptance rate above.
- **An authorization finding (`5-security-authz`).** A wrong authz fix looks exactly like a right one until real users are locked out.
- **A spec-conformance finding (Agent #11).** The spec is the user's; whether the code or the spec moves is theirs to say.
- **A known-wrong expectation**: Agent #6's `Known-wrong expectation:` findings and mutation fixers' `known-wrong` verdicts, asked even with a recommendation. Rule and reasons: `references/scoring-and-routing.md`, *Known-wrong expectations*.
- **Skipping any security, secret or SAST finding.** Applying one on recommendation is fine; dropping one is the user's call, and their skip is what writes the threat model's `Not an issue here` entry (Step 11).
- **Deferring a finding** (Step 2a's deferred list), or anything that would skip or clear a gate the run plan marked `run`.

**Otherwise act on the recommendation:**

- **Apply** → apply it as in Step 7 and record it for Step 10, which commits it separately from the cycle's other fixes so one `git revert` undoes it.
- **Skip** → leave it unapplied.
- List both in the Step 14 narrative under "Decided on recommendation" (`references/report-format.md`), one line each: the finding, what you did, why it was borderline.
- Write **no** learnings entry for them (Step 11): learnings record the user's verdicts, and these have none. A later run may raise a recommended skip again and will decide it again; that repeat is accepted, since writing it as a dismissal would record a verdict nobody gave. If the user reverses one — in this session or a later one that reads the report — write their verdict to learnings then.

**Agents #7 and #9.** Their "never auto-applied" means the *score* never applies them. Step 8b may settle either on a clear recommendation. For #9 that means the intent statement or the code itself decides the answer: an UNHANDLED failure path with an obvious guard, or a requirement the intent states outright. A #9 finding whose answer turns on what the author meant is asked.

For each question that remains, start the `question` field with 🔀 (it is a decision that is the user's to make) and offer:

- Option "Apply fix" — apply the suggested fix
- Option "Skip" — record as a dismissal in learnings
- Option "Skip and remember as a dismissal pattern" — record with broader pattern wording

Apply approved fixes the same way as Step 7.

The framing matters as much as the routing — the user is making a judgment call you couldn't make, on code they may know shallowly. **Read `references/scoring-and-routing.md`** ("Framing the question") before writing the `question` field.

## Step 9: Test Run

Run the detected test command. Stream output. If exit code is non-zero:

1. Stop the loop immediately
2. Report the failing tests with their output
3. Tell the user: "Tests failed after this cycle's fixes. Last commit is `<sha>`. Investigate, fix, and re-invoke."
4. Do not auto-revert — let the user decide whether to revert or fix forward

## Step 10: Commit the Cycle

Stage the files changed this cycle by lint --fix, auto-fixes and user-approved fixes — not the fixes applied on recommendation — and commit with a conventional commit message summarizing the cycle. Fixes applied on recommendation (Step 8b) get a **second commit** right after it, so one `git revert` undoes them: this works when they touch files no other fix this cycle touched (no interactive `git add -p` here), and subject it `fix(review): cycle <N> — applied on recommendation` (same scope rule as below). When they share a file with another fix, make one commit, say so in its message, and use the report's combined-commit line. When the recommendation fixes are the cycle's only changes, skip the empty first commit: the recommendation commit is the cycle's only commit. Both commits come after Step 9's tests pass; on a test failure neither is made.

```bash
git add <changed-files>
git commit -m "fix(review): cycle <N> — <short summary of categories addressed>"
```

`review` is the default scope only. If the repo restricts scopes (commitlint `scope-enum`, a CONTRIBUTING rule), use an allowed one instead, e.g. `fix(api): review cycle <N> — …`.

Summary should mention the agent categories whose findings drove the cycle (e.g. "security + bug scan + CLAUDE.md").

Before committing, note `git rev-parse HEAD`: the tip this cycle reviewed. That sha, not the commit you are about to make, is the previous-cycle marker, so the next cycle's review scope (Step 4 loop, step b) and its mutation base (Step 4c) cover exactly this cycle's fix commits, the recommendation commit included. A marker taken after committing would be the next cycle's `HEAD`, and `<marker>...HEAD` would be empty: the fixes would go unreviewed and unmutated. If the cycle made no commit (nothing to fix), the marker is that same sha, since nothing landed after it.

**Then record the cycle in the run record — every cycle, including the one that applied nothing:**

```bash
~/.local/bin/looper record cycle --run-id <run_id> --n <N> \
  --applied <fixes applied> --asked <questions put to the user> \
  --defect-findings <n> --comment-findings <n> \
  --agents <agents spawned this cycle> --width-reason "<field>=<value>" \
  [--tokens <observed subagent tokens>] [--analysis-changed]
```

`--width-reason` is the measurement that settled this cycle's fan-out width — `semantic_lines=129, 3 batches, no near_duplicates`. `looper record cycle` does not require it and an empty string is accepted, so nothing stops you omitting it; a cycle row with `width_reason: null` is a width nobody can account for later, which is the state Step 3b's rule exists to remove. Keep to the `<field>=<value>` shape: the reason goes through the same banned-reason funnel as every other free-text field, and prose phrasings like "same pattern as the first file" or "mirrors the existing" hard-exit there because they read as precedent arguments.

`--applied` counts every fix that landed this cycle: auto-fixes, user-approved fixes and fixes applied on recommendation. A mutation finding counts only when `verify` listed it as `killed`. `--asked` counts only the questions actually put to the user (or, headless, left open for them). A recommended skip counts in neither, so a cycle that settled everything on recommendation and applied nothing records `--applied 0 --asked 0`.

This is the only thing that answers "was the review finished, or did we stop?" — Step 14's push
checker derives convergence from these rows rather than being told, and **a run with no cycle rows
reads as *did not converge*.** The zero-fix cycle is the most important one to record, because it is
the row that proves the loop ran out of findings rather than out of budget.

Two counts, not one: a finding that a comment claims more than the code does is legitimate work but
it is not defect-finding, and counting them together makes a run look more productive than it was.
`--agents` is the cap's unit; `--tokens` is recorded but never enforced, so the proxy can be checked
against real spend later.

## Step 11: Capture Learnings

On the user's Step 8b answers (not findings Step 8b settled on recommendation), record learnings in `<store>/learnings.md` (two sections: **Dismissed**, **Accepted patterns**). It's re-shipped to every agent, so keep it a curated index, not a log.

**Also record every Agent #10 finding that survived** — including ones auto-fixed at Step 7, which never reach Step 8b. #10 is the only agent whose findings come from outside the repo (`gh` review history), and it runs at most once per branch, so an unrecorded #10 finding costs the same API calls to rediscover next time. Write it to **Accepted patterns** with its citation intact ("PR #1042, @jakecoble: don't call this from the request path"). This is how a repo's most-repeated human review feedback migrates from GitHub into the local learnings file, where Agents #1–#4 and #6 see it for free on every subsequent run.

**Security dismissals go to the threat model, not here.** When the user skips a *security* finding at Step 8b, write it under `## Not an issue here` in `<store>/threat-model.md` with today's date and a `[path @ sha]` pin. That file is the per-repo override channel for the vendored exclusion list, and it is the only section the security review reads for suppressions. A security dismissal in the learnings file is invisible to it.

Do the edits with `looper learn` — you judge match/novelty/section; the command does the dated surgery:

- Re-match of an existing entry → `~/.local/bin/looper learn bump <file> "<substring>"` (bumps its date to today — the freshness signal Step 2a depends on).
- Novel entry → `~/.local/bin/looper learn add <file> "<text, no date>" --section dismissed|accepted` (stamps today's date; creates the file/sections if missing; `--section` may come before or after the text).
- Cap fallback → `~/.local/bin/looper learn prune <file>` (evicts oldest non-PATTERN, dismissed first; PATTERN entries never auto-pruned).

`add` stamps the date itself. One ISO date opening the text (with the colon or spaces after it) is dropped so it is not written twice, but pass the text without one anyway; a date later in the text is kept as text.

A non-zero exit means nothing was written: show its stderr and never report the learning as recorded. A usage error exits 2; the refusals you will meet exit 1: `bump` matched no entry (`add` it instead), `bump` was given an empty match, which every entry contains, `add --section dismissed` refused a reason that cites precedent (reword it with a measurable reason, or drop it), and `add` refused text under 10 characters once trimmed (a learning that short is a probe or an empty argument, not an entry).

**Never probe `looper learn add` with dummy text** to see what it does: a text of 10 characters or more is written to the real learnings file as an entry, which is how a stray `x` once became one. Read `~/.local/bin/looper learn -h`, or point it at a file under the run dir.

For the entry shape, the dedup/promote judgment, the per-Step-8b-outcome mapping, and the cap/split fallbacks, **Read `references/learnings-format.md`**. When in doubt whether an entry is worth writing, don't — the file's value is being scannable, not exhaustive.

## Step 12: "Remember X" Requests During the Session

If the user says "remember X", "always check Y here", "this repo cares about Z", or similar at any point during the session, immediately append to `<store>/learnings.md` under the appropriate section (Dismissed for "stop flagging…", Accepted for "always flag…"). Acknowledge with one sentence. Do not derail the loop.

If what the user wants remembered is a **security** concern anchored to a location ("keep an eye on this", "this spot is sensitive", "don't let anything widen that"), write it under `## Watch this spot` in the threat model instead, with a `[path:line @ sha]` pin. Those entries *override* the vendored exclusion list: a finding landing on a watched location is reported even when a generic precedent would drop it. This is the channel that keeps a repo-specific risk (e.g. a Sentry depth limit that is load-bearing PII containment) from being filtered away as routine.

If the user explicitly says "remember globally" or "remember for all repos", offer to also write to `~/.claude/projects/-home-narthur/memory/` as a separate auto-memory entry.

## Step 13: Manual-Testing Evidence Gate

Runs **only after everything else passes** — a clean loop exit (auto-fix bucket empty, tests green, no unresolved high-risk findings). It is the last gate before Step 14's report/auto-push, and it runs **before the push whether or not a PR exists**. Testing needs no PR; only publishing the evidence does. On a fresh branch there is never a PR yet, because the push gate forces loop → push → PR, so a gate that waited for one would run before the merge only if Step 0c's backfill happened to run first, which nothing guarantees.

**Skip entirely** (say so in one line in the final report) only when **the diff changes no runtime functionality** — docs, comments, config, dependency bumps, CI-only changes, or pure refactors already pinned by tests. The gate is about *changed behavior*, and when in doubt, run it. A missing PR is not a reason to skip.

Otherwise the gate is active — **Read `references/evidence-gate.md`** and follow it: 13a (only when a PR exists: check it for sufficient existing evidence) → 13b (stand up the app and produce evidence yourself — playwright for UI, real requests for API/CLI — saving files to the run dir) → 13c (publish to the PR, or with no PR put the evidence in the narrative so it travels in the pending report; or on a found issue, clear the run's `evidence/` and the narrative's evidence section, fix, and restart the loop from cycle 1, capped at 2 restarts; or, when it can't test, record the gate as blocked. What a blocked gate or a defect at the cap does to the push is in `references/finish.md` §3, *Blocked evidence and measurement gates*).

## Step 13.5: Impact Measurement Gate

Runs **immediately after Step 13 passes** (or is recorded blocked), on the same clean-exit precondition, and like it **before the push whether or not a PR exists**. Step 13 proves the change works; this gate proves you'll be able to tell whether it *helped*. It is the last point where that's still fixable, because the fix is code in this PR — instrumentation added after merge has no pre-ship baseline to compare against.

**Skip entirely** (say so in one line in the final report) when any holds:

- **The diff changes no user-facing behavior** — same condition as Step 13, plus internal-only changes whose effect no user could experience. When in doubt, run it.
- **The repo has no measurement capability at all** — no product-analytics events, no metrics client, no telemetry, no queryable usage data. Don't invent a stack to satisfy the gate; that's a project decision, not a review finding. (Mirrors Agent #8's "skip if the project logs nothing".)

A missing PR is not a reason to skip: only posting the plan to the PR waits, in the pending report.

Otherwise the gate is active — **Read `references/measurement-gate.md`** and follow it: 13.5a (turn the Step 4b hypothesis into a five-line plan: effect, metric, baseline, window+threshold, guardrail) → 13.5b (verify in the code that each metric is actually emitted on the changed path, segmentable, flag-symmetric, and baseline-readable now) → 13.5c (publish the plan to the PR, or with no PR into the narrative for the pending report; **put it in a commit message so it survives in git**, and **file a Taskwarrior follow-up due at the window's end carrying the exact query**, both before the push; or on a gap, stop, instrument in this PR, and restart the loop from cycle 1 — sharing Step 13's 2-restart cap; or waive with a stated reason; or, when it can't verify, record the gate as blocked. What a blocked gate or a gap at the cap does to the push is in `references/finish.md` §3, *Blocked evidence and measurement gates*).

**A waiver is a real outcome, not a failure** — some changes genuinely can't be measured. It just has to be said out loud, with its reason, in the report and on the PR. What the gate exists to prevent is the silent version.

## Step 14: Final Report and Auto-Push

Five things, in this order — and the order is load-bearing, not cosmetic. Step 2 refuses the push
until step 1 has produced a report, and step 3 must come *after* step 2 because recording a
reviewed sha for a broken tree clears every later push of that tip permanently. **Read
`references/finish.md`** for the rules behind each — the reconcile's timing, the record-reviewed
honesty rule, and the full "when NOT to auto-push" spec.

0. **Close the run record** — every exit, including a cycle-limit or test-failure one:

   ```bash
   ~/.local/bin/looper record finish --run-id <from Step 0b> \
     --outcome clean|cycle-limit|asks-open|test-failure|blocked \
     --tier fast|full|partial \
     --executed '{"<gate>":{"status":"done|skipped|failed|n/a","reason":"..."}}' \
     --escalations '[{"gate":"...","reason":"..."}]' \
     --agents '[{"id":"2-bugs","model":"sonnet","status":"ok","findings":3}]' \
     --findings '{"auto_fix":N,"asked":N,"recommended_applied":N,"recommended_skipped":N,"skipped":N}' --asks <questions still owed to the user>
   ```

   **Close it only once the loop has exited**: after the last cycle's `record cycle` row, which
   on a clean exit is the zero-fix row of the cycle that reviewed the previous cycle's fixes. A
   cycle that applied fixes is never the last one on a clean exit: its fixes get their own review
   cycle first (Step 4, step b). `record finish` refuses `--outcome clean` while the cycle rows
   derive halted or capped, or the record cannot be read (a run with no cycle rows at all only
   gets a warning), and a finish is final, so a finish written early leaves that
   review unrecordable: on PinePeakDigital/taskratchet#1558 the second cycle found nothing, and
   the record and the PR's label still said `halted`.

   **Pick the outcome by what stopped the run, broken tree first.** A Step 9 failure is
   `test-failure`, and a tree you know is broken is `blocked`, even with asks still open: pass the
   open count as `--asks` anyway, and never let `asks-open` stand in for a broken tree, since
   `asks-open` pushes and gets stamped. (A gate that could not run is a gate status, not an outcome; a
   defect or measurement gap still open at the restart cap is the outcome `blocked`. Both are set out
   in `references/finish.md` §3, *Blocked evidence and measurement gates*.) With the tree sound, any question still owed to the
   user (interactive or not) is `asks-open`, even when the agent budget is also spent, and it derives
   `halted`, not `capped` (`unknown` if the run wrote no cycle rows); a spent budget with nothing owed is `cycle-limit`; nothing left at all is
   `clean`.

   **A finish is final.** `looper record finish` refuses, writes nothing and exits 1 on any of: an
   `--escalations` that is not a list of `{"gate":"…","reason":"…"}` objects with both strings
   non-blank (a non-empty object such as `{"security":"why"}` is refused; with nothing to escalate, pass `[]` or leave the flag out); `--outcome clean` with `--asks`
   above zero (unresolved asks are a halted run, not a clean one: pick the outcome as above); `--outcome clean` while the cycle rows derive halted or capped, or the record cannot be read (record the cycle that reviewed the last fixes first, or, when capped, `cycle-limit`); `--outcome asks-open` with no `--asks` above zero;
   a second finish for the same run id (a wrong finish is fixed by starting a new run, never by
   finishing again); and a row its own readers could not decode, which it checks before appending,
   so a refused finish leaves the run open rather than poisoned. Show its stderr and fix the input.

   **`--executed` lists only gates that have already run.** The finish comes before the report and
   the push decision on purpose (`push-check` refuses a run with no finish row, and the report
   renders the outcome and tier from it), so `record_reviewed`, which runs at step 3 below and only
   on `push: true`, has not run yet: never record it as `done` here. If the plan marked it `run`,
   account for it as `n/a` with the reason that it follows the push decision, whatever the run's
   convergence (`references/finish.md` explains why `n/a` and not `skipped`).

   When the repo opted in to the mutation pass (Step 4c), or any cycle's `run` returned `failed`
   (an unreadable package.json leaves opt-in unknown), add a `mutation` entry too, though the
   plan does not plan it: `done` when every cycle's `run` returned `ran` and every `verify` a cycle
   needed (one whose fixer returned a `test` verdict) returned `ran`, or `skipped` naming the cycle
   and the verdict's reason (or `no verdict written`) when any did not; a cycle with nothing to
   verify runs no `verify` and does not count against `done` (the exact entries are in
   `references/mutation-testing.md`, *Recording it*). A repo whose every run returned `absent`
   gets no entry.

   One `executed` entry per gate the plan marked `run` — **`finish` refuses and writes nothing if
   one is missing**, so account for each gate or record an escalation. If a planned gate genuinely
   went unrun, add `--allow-unaccounted`: the run is recorded, the gate is named as unaccounted, and
   the tier becomes `partial`. Use `n/a` — which does *not* force `partial` — when the gate had
   nothing to act on (no PR exists to post the report to, the repo has no telemetry); use `skipped` when you chose not to
   run one that could have run. A missing PR is not "nothing to act on" for the evidence or
   measurement gate: both run before the push regardless (Steps 13 and 13.5). Use `blocked` for one of
   those two that could not run, as `references/finish.md` §3, *Blocked evidence and measurement gates*, sets out. Every status but `done` needs a reason. `partial` is the tier when any planned agent
   failed or any planned gate went unexecuted. `looper record finish` derives that rather than accepting your
   claim, and it has to, because nothing downstream enforces it: the push gate never reads the tier
   and the PR label is keyed on `convergence`. The tier reaches the PR comment body and
   `looper stats`, so a laundered `full` is wrong exactly where a human would read it.
   The counts are disjoint: `auto_fix` is Step 7/8a auto-fixes, `asked` is questions put to the
   user, `recommended_applied` and `recommended_skipped` are findings Step 8b settled on
   recommendation (listed in the report), and `skipped` is the <50 bucket. `--asks` is only the
   questions still owed to the user; a recommended skip is settled, not owed. The two
   `recommended_*` counts are the denominators for checking whether acting on recommendations draws
   reversals: a reverted applied one shows up as a `Revert` of a commit found by
   `git log --grep='applied on recommendation'`, and a reversed skip as the user asking for it in a
   later turn.
   Non-interactive session (`AskUserQuestion` aborts in headless and AO worker runs): Step 8b
   applies unchanged, since acting on a recommendation never needed anyone present, and the report
   is where an absent user reverses it. Leave the findings Step 8b says to ask unapplied, list them
   in the PR as open questions, and, with the tree sound, record `--outcome asks-open` with that count as `--asks`;
   inside AO also `ao report --needs-input`. Never act on one of those because nobody is there to
   ask. **With the tree sound, `asks-open`, never `blocked`, is the outcome for a run that ended on open asks**: `blocked`
   means a broken tree, so push-check refuses it, and a refused run's tip is never stamped. The
   next run then measures its delta from the base branch and re-reviews everything (looper #41).
   When the user answers later, follow `references/finish.md` *Answers after the run*.

1. **Reconcile the PR description — clean exit only. Post the report on every terminal exit.**
   The two halves have different conditions and used to share one. *Reconciling* is clean-exit-only
   for a real reason: describing an unconverged tree as if it were final launders unfinished work
   into intent. *Posting* is the opposite — the less converged the run, the more the comment is
   load-bearing. With **no PR yet** both defer to `~/.claude/review-loop/run/<run_id>/pending-report.md`, and
   whoever opens the PR flushes them with `looper pr-flush` (`references/finish.md` §1), or the next
   run's Step 0c does. The evidence and measurement gates do not defer: they ran before this step,
   and their evidence and plan ride in the narrative, so the pending report carries them. The fast path and fast-path re-entry are included: a one-reviewer run
   still posts (or defers) its summary, labelled as a fast-path cycle.

   Publish it **from the record, not from memory**:

   Always write the narrative to `<run dir>/narrative.md` and pass the file. With no PR, Steps 13 and
   13.5 may already have put their `## Manual testing evidence` and `## Impact measurement` sections
   there: Read the file first, then write it back with the findings added and those sections kept.
   Dropping them loses the evidence write-up and the plan, which nothing else posts. On a retry,
   replace the earlier findings rather than adding a second copy. With no file yet, the Write tool
   is simplest.
   Without `--findings-file`, `pr-report` reads that same `<run dir>/narrative.md`, so a narrative
   written anywhere else is dropped; `--findings-file -` reads it from stdin
   instead, and stdin is read only when asked for, so an idle inherited pipe cannot hang the call.

   ```bash
   ~/.local/bin/looper pr-report --run-id <run_id> --findings-file <run dir>/narrative.md --post --label </dev/null
   ```

   It renders convergence, the disclosure, every gate with its reason, the cycle table, the sizing
   numbers and the roster from the run record, appends your narrative verbatim, labels the PR
   `review:<convergence>` and, from v0.2.9, `risk:high|medium|low` from the plan's logic, runtime-change and attacker-reachable answers
   (or removes any `risk:*` label when they give no level), and writes the pending-report file by itself when there is no PR — or
   when the post *fails*, so a transient GitHub error cannot destroy the report. It keeps that
   local copy after a *successful* post too, and labels the PR whenever one exists, even if the
   comment failed. Every call it makes to GitHub is REST (`gh api`), never `gh pr comment`,
   `gh pr edit` or `gh pr view`, which are GraphQL: some sandboxes refuse GraphQL while REST works.

   With a PR, it then reads the labels back. **Exit 4 means the report is safe but the PR's labels
   are not this run's, or could not be read, or the PR lookup did not answer: do not run `--post`
   again, unless stderr says there was no branch to look a PR up by (below).** Exit 1 is the only answer that means the report itself could not be kept.

   - When stderr says the PR lookup did not answer, the report was only kept, not posted, and no
     PR number is known, so there are no label commands to run. Say in the final report that the
     report and its labels wait for the next Step 0c.
   - When stderr says there was no branch to look a PR up by, nothing was posted, so re-run
     `pr-report` with `-branch` and the run's recorded branch (`~/.local/bin/looper record show
     --run-id <run_id> | jq -r .branch`). A recorded `HEAD` or empty branch leaves none to pass:
     name the kept file in the final report instead.
   - Otherwise a PR was found. When stderr says the comment FAILED, the report is not on the PR
     yet, so say that in the final report (the next Step 0c posts it). Stderr gives gh's reason
     for a failed read and lists the lone `gh api` commands that put the labels right; those are
     the fallback route, since the GraphQL route is the one that fails. Run them, then confirm as
     below.

   **Then confirm the labels, as a step of its own — on every terminal exit with a PR, after a
   Step 0c flush, and whenever a report reached a PR any other way, such as by hand.** The
   labels are the at-a-glance half of the report, and they were missed on
   PinePeakDigital/taskratchet#1558: `pr-report --post` failed on GraphQL, the report was posted
   by hand, and that comment carried no labels. Read them as a lone command:

   ```bash
   gh api 'repos/{owner}/{repo}/issues/<n>/labels?per_page=100' --jq '.[].name'
   ```

   It must list exactly one `review:*` label, `review:<convergence>` (`looper record convergence
   --run-id <run_id>` prints the word, and exits 1 when the run is not converged while still
   printing it; an exit with nothing on stdout means the word could not be read, so say so
   rather than guess the label), and the `risk:*` level `pr-report` owed: the one its pending note names
   (`label risk:<level> also owed`, or `no risk label`), which comes from Step 0b's answers. For
   a plan written by `looper plan` that is `high` when `--attacker-reachable` was yes, else
   `medium` when `--logic` or `--runtime-change` was yes, else `low`. For each one
   missing, and each other `review:*` or `risk:*` label standing, run a lone REST call, writing the
   colon as `%3A` in a removal's path:

   ```bash
   gh api -X POST 'repos/{owner}/{repo}/issues/<n>/labels' -f 'labels[]=review:<convergence>'
   ```

   ```bash
   gh api -X DELETE 'repos/{owner}/{repo}/issues/<n>/labels/review%3A<other>'
   ```

   Then read them again. If they still are not right, say so in the final report, naming the
   labels that are missing or extra, rather than reporting the PR labelled. A label miss does
   not hold up steps 2 and 3: carry on with `push-check` and `record-reviewed.sh`, since the push
   gate reads the report, not the labels.

   **This is not optional, and not on your honour.** Step 2 refuses the push until this run's
   report is actually present — in a PR comment or in the pending file, matched by the
   `<!-- review-loop:run=<id> -->` marker this command writes into every body. It checks the
   artifact, not a claim that one exists: an earlier version recorded a marker row written by the
   orchestrator's own toolchain, which a since-deleted `disclosed` subcommand satisfied with no
   report anywhere. Required on **every** terminal exit, not only the unconverged ones — the
   incident this redesign exists for was a *clean* exit on a fresh branch whose summary never
   reached the PR.

2. **Decide the push with the checker**, never by re-deriving the checklist:

   ```bash
   ~/.local/bin/looper push-check --run-id <run_id> \
     --gate-state <passed|skipped|blocked> [--unresolved-skip]
   ```

   **Its exit status is the decision**: 0 means push allowed, 3 means refused (the JSON with
   `reason` is still printed), and 1 or 2 means it could not decide (stdout empty, stderr says why).
   A non-zero exit never pushes, so chaining a command on it with `&&` is safe: before v0.2.10 a
   refusal exited 0, so a plain `push-check … && git push` would push on `push:false`. The two
   logged incidents piped push-check through `tail`, which hides any exit status. So run it on its own and read the JSON it printed either
   way: `reason` says what to do on a refusal, and on an allowed push whether the branch has no
   upstream yet (then the push is `git push -u origin <branch>`); `disclose` is the line the PR
   summary owes. And step 3's stamp comes between this and the push, so a bare `&& git push` skips
   it. Exit 1 or 2 is a tool failure, not a refusal: surface stderr and do not push.

   `--branch` and `--default-branch` are read from git when omitted: the current branch, and the
   branch `refs/remotes/origin/HEAD` names. A flag you pass wins. What git cannot name still refuses
   with "current or default branch unknown": a detached HEAD, or an origin/HEAD that was never set
   (a clone sets it; `git remote add` and a fetch do not, and `git remote set-head origin -a` does).
   Pass `--default-branch` explicitly in that second case.

   If its `reason` names a command (`run looper pr-report … --post first`), run it as `~/.local/bin/looper …` with `</dev/null`, not as written.

   **You do not tell it whether the loop converged — it reads that from the record.** There is no
   `--clean-exit` any more: the one question this command exists to answer used to be answered by
   the orchestrator asserting a flag, which is how a run recorded `clean` while its own author
   reported it had not converged. Convergence is derived from the `cycle` rows you recorded at
   Step 10, so **a run with no cycle rows reads as "did not converge"** — recording them is how
   the honest path stays the cheap one.

   **`--run-id` is required.** Both record-derived blockers — the recorded outcome, and the
   missing report — are reached through it, so omitting it used to switch both off while a
   *mistyped* id was correctly caught: the cheapest wrong spelling was the one that passed.

   **Not converging does not block the push.** A cap that strands commits only hands the decision
   back to the user. A `capped` or `halted` run pushes and the output carries `disclose` — the line
   the PR summary must say, verbatim, about how far the review got. Omitting it turns a disclosed
   push into a silent one, which is worse than the stall it replaced.

   **An evidence or measurement gate that could not run does not block the push either**; one
   still failing at its restart cap does. The rule is in `references/finish.md` §3, *Blocked evidence and measurement gates*.

   **A recorded `test-failure`, `blocked` or `abandoned` outcome does block**, and outranks a
   converged review: that is "the tree is broken", not "we stopped looking". `asks-open` is not
   one of them: it derives `halted` and pushes with the disclosure. Removing
   `--clean-exit` deleted the only channel by which a Step 9 test failure reached this decision, so
   for a while a known-broken tree pushed with the reason "converged, evidence gate ok".

   Push only on `push: true` (`git push`, or `git push -u origin <branch>` when `reason` says there
   is no upstream yet) — but record the sha first, per step 3. On `false`, surface `reason` and end
   the report with `Next step: <reason>; push when ready.` If the push itself fails, surface the
   error verbatim and continue — don't retry, don't force.

3. **Record the reviewed commit** — only once step 2 has said `push: true`, **whether or not this
   session pushes**. A session told not to push (a planner-builder builder) still runs steps 2 and
   3 and leaves the push to its caller. The stamp follows push-check's verdict, not the push, and it
   is the baseline the next run's delta is measured from: unstamped, the run after the user's fixes
   re-reviews the whole branch.

   ```bash
   ~/.claude/skills/review-loop/record-reviewed.sh
   ```

   This is the skill's completion stamp: it asserts the loop actually looked at this tip. Never
   hand-call it to clear the pre-push gate on a change the loop didn't examine — re-run the Step 3b
   fast path, or state the judgment with `record-skipped.sh "<reason>"`, which clears the gate
   while recording a *distinct* state that can't masquerade as a review.

   **After step 2, never before it.** Recording the sha first defeats step 2 entirely and
   permanently: `review-gate.sh`'s only test is `grep -qxF "$local_sha" reviewed-shas`, so stamping
   the tip of a `test-failure` run clears every later push of that commit, with no warning and no
   expiry. An earlier version of this step said "before the push decision", which cannot be obeyed
   anyway — the decision is what tells you whether to record.

   **Nor is it "clean exit only".** That reading is what stranded commits: `push-check` authorises
   a capped or halted push, the pre-push hook accepts only a tip listed in `reviewed-shas` or
   `skipped-shas`, and so the capped push the disclosure mechanism exists to permit was blocked at
   the hook. The two ways through were both wrong — `record-skipped.sh`, which would file a fully
   reviewed capped run as "judged beneath the loop" and corrupt the ratio `looper stats`
   reports, or `REVIEW_GATE_BYPASS=1`. The skipped-shas store records this happening twice: *"run
   29e0ce969725 hit its 3-cycle cap still applying 11 fixes, so it never converged and the tip was
   never stamped."* A capped run **was** reviewed; how far is the PR's job to say, not this
   store's.

4. **Emit the report** — the exact block is in `references/report-format.md`.

## Quick Reference

| Operation | Command |
| --- | --- |
| Status | `git status` |
| Stage | `git add <file>` |
| Commit | `git commit -m "..."` |
| Push (user-initiated) | `git push` |

| Bucket | Score | Risk profile (Step 8a) | Action |
| --- | --- | --- | --- |
| Ask user | ≥40 | structural finding from Agent #7 | Never auto-applied by score; Step 8b acts on a clear recommendation, else surfaced as a proposal |
| Auto-fix / Ask | by score | baseline smell from Agent #1 (name / duplication) | Routes on confidence like anything else — `always_ask: false`. Was always-ask until 2026-10-07; see `agent-roster.md` for why it changed and what still asks |
| Report-only | <40 | any always-ask finding (#7, #9, `always_ask`) | Listed in the report (#7 nits / #9 questions), not asked; never auto-applied |
| Auto-fix | ≥80 | (any) | Apply silently |
| Auto-fix | 50-79 | all three dimensions low-risk | Apply silently; note in commit message |
| Ask user | 50-79 | any dimension high-risk OR fix unclear OR `always ask` rule applies | Step 8b: act on a clear recommendation and report it; batch the rest via AskUserQuestion |
| Skip | <50 | (any) | Reported in final summary count only |
| Ask user | ≥80 | authorization finding (`5-security-authz`) | Never auto-apply — a wrong authz fix locks out real users |
| Auto-fix / Ask | ≥80 | security, non-authz | Stage-2 filter confidence ×10; normal risk profile |
| Skip | <80 | security (any) | **Listed line-by-line** in the report — no 50-79 band for security |
| Auto-fix | 80 (unscored) | mutation finding (Step 4c) | A fixer writes the test; counts as applied only once `verify` shows the mutant killed; the rest are listed in the report. A `known-wrong` verdict is asked instead (`scoring-and-routing.md`) |
| Ask user | ≥40 | known-wrong expectation from Agent #6 (`always_ask`) | Never auto-applied; see `scoring-and-routing.md`. Other Agent #6 findings route by score |
| Ask user | (unscored) | spec-conformance finding from Agent #11 | Bypasses Step 6; never auto-apply; own report section, each with its spec quote |
