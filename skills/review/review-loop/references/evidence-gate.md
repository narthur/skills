# Manual-testing evidence gate — procedure (SKILL Step 13)

SKILL Step 13 holds the trigger and skip conditions. This file is the 13a→13b→13c procedure, run only when the gate is active.

The gate runs **before the push, whether or not a PR exists**. Only publishing the evidence needs a PR. With no PR yet, which is the normal case on a fresh branch since the push gate forces loop → push → PR, the evidence goes into the run's pending report and is posted when the PR appears (Step 0c). It used to skip here and defer the whole gate to Step 0c. In the planner/builder setup nothing ran that deferral: TaskRatchet #1515 merged untested.

## 13a: Check the PR for existing evidence (only when a PR exists)

With no PR there is nothing to check: go to 13b. With a PR, read its body and comments:

```bash
gh pr view --json body,comments
```

**Sufficient evidence** = artifacts demonstrating this PR's changed functionality actually working: screenshots/recordings of the changed UI states, command transcripts with real output (curl against a dev server, CLI invocations), or test-session notes with concrete inputs and observed outputs. A bare claim ("tested locally ✅") is **not** sufficient, and evidence must cover the *changes in this PR*, not the app generally. Evidence found → gate passes; go to Step 14.

## 13b: Do the manual testing yourself

No PR, or no sufficient evidence on it → produce it:

1. Stand up whatever the changes need locally, per repo convention (check CLAUDE.md / package.json scripts — e.g. `pnpm dev`; seed env/data as the repo's docs describe).
2. Exercise **each functional change the PR makes** — not a generic smoke test:
   - UI changes → the **playwright** skill: drive the changed flows and `playwright-cli screenshot` at the states that prove the new behavior.
   - API/CLI changes → real requests/invocations; capture the command and the actual response verbatim.
3. Save evidence as you go, into the run dir: screenshots and recordings to `~/.claude/review-loop/run/<run_id>/evidence/`, transcripts verbatim. Not the scratchpad: the files must outlive this session, because with no PR they are posted by whichever session flushes the pending report.

## 13c: Outcome

**Everything works** → publish the evidence, to the PR if one exists, otherwise into the pending report.

Write one `## Manual testing evidence` section either way: what was tested and how, transcripts in fenced blocks, the environment (local dev, commit SHA tested), and each screenshot or recording referenced by its path relative to the run dir, as `![alt](./evidence/after.png)`.

**No PR yet** → put that section in the findings narrative (`<run dir>/narrative.md`). Step 14's `looper pr-report --post` writes the narrative into `pending-report.md` in the same run dir, so the references resolve against the files in `evidence/`. Step 0c later posts the file with `--attach` for each one, and gh rewrites the references to the uploaded assets. The gate has passed; report it as `passed — evidence captured, posts with the pending report`.

**A PR exists** → post the section now:

1. Post one PR comment with a `## Manual testing evidence` section: what was tested and how, embedded screenshots/recordings, transcripts in fenced blocks, and the environment (local dev, commit SHA tested). Upload the images and videos with `gh pr comment`'s repeatable `--attach` flag (gh ≥ 2.99) — no external host:

   ```bash
   gh pr comment --body-file evidence.md \
     --attach './before.png#Empty state before the fix' \
     --attach './after.png#Rows rendered after the fix'
   ```

   Reference a file in the body as `![alt](./after.png)` and gh rewrites that reference to the uploaded asset URL; anything unreferenced is appended at the end. Alt text follows the path after `#` (videos render as a player and take none). Up to 50 files per command.
2. Gate passes → Step 14.

Only OAuth/PAT credentials can upload, and only on GitHub.com/GHEC. On GHES, or if the upload is rejected, fall back to the **surge-image-upload** skill (`~/.claude/skills/surge-image-upload/upload.sh <files>`) and embed the returned URLs.

**Testing finds a real issue** (broken behavior, error, regression). This is why the gate runs before the push: a bug found here is fixed while it is cheapest.

1. **Stop the review immediately** — post no evidence, push nothing.
2. Fix the issue and commit it (`fix(<scope>): <description>`).
3. **Restart the loop from Step 4, cycle 1** — the fix is new, unreviewed code and goes through the full review before the gate runs again.
4. Cap gate-triggered restarts at **2 per invocation**. At the cap, stop and report the unresolved issues. The tree is known broken, so finish with `--outcome blocked`, which push-check refuses: no auto-push.

**Can't test** (a required secret or service is unavailable, the dev environment won't come up) → **disclose it and let the push go ahead.** Don't fake or hand-wave evidence.

1. Record the gate at Step 14's finish as `"evidence_gate":{"status":"blocked","reason":"<what was attempted; what is missing>"}`, for example `"tried pnpm dev; checkout needs STRIPE_SECRET_KEY, which this environment lacks"`. The reason is the disclosure, so make it say what a person would need to provide.
2. Pass `--gate-state blocked` to push-check. It returns `push: true` with a `disclose` line carrying that reason, and the report renders the same line at its top. push-check refuses the push if the report lacks the line.
3. Report the gate as `blocked — <reason>`. In planner/builder, the planner relays it to the user.

The push is not blocked, because a hard block here would stall every branch whose local testing needs credentials the agent lacks, and would push agents toward faking evidence. It used to block, but that rule never fired: the gate never ran on a fresh branch.
