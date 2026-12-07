# Manual-testing evidence gate — procedure (SKILL Step 13)

SKILL Step 13 holds the trigger and skip conditions. This file is the 13a→13b→13c procedure, run only when the gate is active.

The gate runs **before the push, whether or not a PR exists**. Only publishing the evidence needs a PR. With no PR yet, which is the normal case on a fresh branch since the push gate forces loop → push → PR, the evidence goes into the run's pending report and is posted when the PR appears (Step 0c). A gate that waited for the PR would run before the merge only if Step 0c's procedure ran first, and nothing guarantees that.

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

Write one `## Manual testing evidence` section either way: what was tested and how, transcripts in fenced blocks, the environment (local dev, commit SHA tested), and each screenshot or recording referenced by its absolute path, `~` expanded, as `![alt](/Users/<you>/.claude/review-loop/run/<run_id>/evidence/after.png)`.

**No PR yet** → put that section in the findings narrative (`<run dir>/narrative.md`). Step 14's `looper pr-report --post` writes the narrative into `pending-report.md` in the same run dir. Step 0c later posts the file with an `--attach` of the same absolute path for each one, and gh rewrites the references to the uploaded assets. A relative `./evidence/…` would match only when gh resolves it against the body file's directory, and older gh resolves it against wherever the command runs. The gate has passed; report it as `passed — evidence captured, posts with the pending report`.

**A PR exists** → post the section now:

1. Post one PR comment with a `## Manual testing evidence` section: what was tested and how, embedded screenshots/recordings, transcripts in fenced blocks, and the environment (local dev, commit SHA tested). Upload the images and videos with `gh pr comment`'s repeatable `--attach` flag (gh ≥ 2.99) — no external host:

   ```bash
   gh pr comment --body-file evidence.md \
     --attach './before.png#Empty state before the fix' \
     --attach './after.png#Rows rendered after the fix'
   ```

   Reference a file in the body as `![alt](./after.png)` and gh rewrites that reference to the uploaded asset URL; anything unreferenced is appended at the end. Alt text follows the path after `#` (videos render as a player and take none). Up to 50 files per command.
2. Gate passes → Step 14. Report it as `passed — evidence captured & posted (<comment link>)`.

Only OAuth/PAT credentials can upload, and only on GitHub.com/GHEC. On GHES, or if the upload is rejected, fall back to the **surge-image-upload** skill (`~/.claude/skills/surge-image-upload/upload.sh <files>`) and embed the returned URLs.

**Testing finds a real issue** (broken behavior, error, regression). This is why the gate runs before the push: a bug found here is fixed while it is cheapest.

1. **Stop the review immediately** — post no evidence, push nothing.
2. Clear the run's evidence: `rm -rf ~/.claude/review-loop/run/<run_id>/evidence`. Those files show the tree before the fix, and Step 0c attaches every file in that directory, so a screenshot left there would be posted as evidence for code it never ran. Delete the `## Manual testing evidence` section from `<run dir>/narrative.md` too, since it cites the files just removed. The gate captures fresh evidence, and writes the section afresh, when it runs again after the restart.
3. Fix the issue and commit it (`fix(<scope>): <description>`).
4. **Restart the loop from Step 4, cycle 1** — the fix is new, unreviewed code and goes through the full review before the gate runs again.
5. Cap gate-triggered restarts at **2 per invocation**. A defect still open at the cap does not push: `references/finish.md` §3, *Blocked evidence and measurement gates*, says how to record it.

**Can't test** (a required secret or service is unavailable, the dev environment won't come up) → don't fake or hand-wave evidence. Record the gate as blocked and let the push go ahead with a disclosure, as `references/finish.md` §3, *Blocked evidence and measurement gates*, sets out.
