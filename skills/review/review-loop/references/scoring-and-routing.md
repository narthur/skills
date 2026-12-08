# Scoring rubric (Step 6) and risk classification (Step 8a)

## Step 6 — the rubric passed verbatim to each Haiku scorer

> Score this finding 0-100 for confidence that it is a real, actionable issue in this PR.
>
> - **0**: Not confident at all. False positive that doesn't survive light scrutiny, or pre-existing issue not touched by this diff.
> - **25**: Somewhat confident. Might be real, might not. Couldn't verify.
> - **50**: Moderately confident. Real issue, but a nitpick or rare in practice.
> - **75**: Highly confident. Verified real, likely to bite in practice. Important to functionality, or directly named in CLAUDE.md.
> - **100**: Absolutely certain. Verified, will hit frequently, evidence is direct.
>
> If a finding matches anything in the learnings file's Dismissed section, score it 0.
> If it matches an Accepted pattern, raise that finding's score by 10 (cap at 100).
>
> Return a score for every finding in the batch, each keyed to its finding (e.g. by index or file:line), as an integer 0-100. Score each finding independently — do not let one finding's score anchor another's.

**Structural findings (Agent #7) score differently.** The rubric above is for verifiable defects; a simplification is subjective and will never be "verified true," so it would score low and get filtered out unfairly. For Agent #7 findings, score on *value vs. risk* instead: how much complexity the restructuring deletes (a whole layer/branch disappearing scores high; a cosmetic tidy scores low) balanced against how invasive the refactor is. Structural findings are **never auto-applied**, whatever the score. At or above the always-ask floor (40, `bucket.py`'s `ASK_FLOOR`) they are routed to ask-user (Step 8a); below it they are report-only — listed as nits in the final report (Step 14), not asked. The score also sets their ordering and whether they're surfaced as a blocker vs. a nit.

**Intent-reconciliation findings (Agent #9) score differently too.** These are questions about intent, not verified defects, so the confidence rubric would unfairly bury them. Score on *plausibility × impact-if-true*: how likely the gap is real given the intent, times how much it would matter if so. First apply the Dismissed-list check (a finding matching it scores 0) — this agent generates the most scope-expectation false positives, so that suppression carries the most weight here. Like #7, Agent #9 findings are never auto-applied, are routed to ask-user only at or above the always-ask floor (40), and below it are report-only; the score also orders them and sets blocker-vs-question framing in the final report. Surface them in the report as *questions*, kept separate from verified defects.

**Baseline smell findings (Agent #1) route on confidence like anything else.** Pass them to `bucket.py` with `always_ask: false` and let the score plus the Step 8a risk profile decide; documented-guidance findings are unaffected and score normally. They carried a blanket always-ask exemption until 2026-10-07 — see `agent-roster.md` for the reasoning and what changed it. Only the *blanket* exemption is gone: Step 8a still applies, so a rename or extraction that is hard to reverse or wide in blast radius — a published export, a name crossing a file boundary, anything callers elsewhere depend on — still asks on its own merits, and anything under 50 is still skipped.

**Known-wrong expectations: always asked, never auto-applied.** This paragraph, the two bullets under it and the paragraph after them are the full rule; every other mention points here. A known-wrong expectation is a test that expects output its author would call wrong (Agent #6's checklist item 1, `agent-roster.md`). It reaches routing two ways:

- **An Agent #6 finding whose description starts `Known-wrong expectation:`.** It is scored with the normal rubric. Pass it to `bucket.py` with `always_ask: true`, so it is asked at or above `ASK_FLOOR` (40) and report-only below it (`report-format.md` gives it its own line). Every other test-quality finding takes the normal rubric and Step 8a matrix.
- **A mutation fixer's `known-wrong` verdict** (Step 4c, `mutation-testing.md`): the only test that would kill the mutant expects wrong output, so the fixer wrote none. The verdict has no score and never goes through `bucket.py`. Add it to the ask-user bucket directly, so it is asked even when that bucket was otherwise empty. It never counts as applied.

Step 8b asks both kinds even when you hold a recommendation; say the recommendation in the question. Reason: deciding that today's behaviour is wrong, and filing the issue an `it.fails` test would link, is the user's call, and a reviewer can mistake intended behaviour for a flaw.

**Spec-conformance findings (Agent #11) are not scored at all.** They skip this rubric and Step 6 entirely. Each one is anchored to a quoted line of a written spec, so its severity is settled by its class (MISSING / UNASKED / WRONG), not by a confidence estimate — and scoring them on the same 0-100 scale as #1/#2/#4 would re-merge the very axis the agent exists to keep separate, letting a naming nit outrank a missed requirement. They are **always routed to ask-user**, never auto-applied, and reported in their own section (see `report-format.md`). The Dismissed-list check still applies.

**Security findings never reach this rubric.** The security review's Stage-2 false-positive filter is their scorer (confidence 1-10 → score ×10), and its floor is higher than the loop's general band: **nothing below 80 is actioned** — no 50-79 ask band for security, because upstream's 8/10 threshold is most of what buys the low false-positive rate. Sub-80 security findings are not lost, though: Step 14 lists each one, since a wrongly-dropped security finding is otherwise invisible to a non-expert forever. `bucket.py` enforces this via `SECURITY_AGENTS` / `SECURITY_FLOOR`. Details: `references/security-review.md`.

**Mutation findings (Step 4c) never reach this rubric either.** A surviving or uncovered mutant on a changed line is a measured fact, not a judgment, so it is not Haiku-scored: it enters `bucket.py` with the routing fields `mutation-check.py` emits on each finding. Its fix is a new or stronger test, which is low on all three Step 8a dimensions (a pure addition, test-only, binding nothing), so it routes to auto-fix. What keeps that honest is not the routing but the verify rerun: a mutation fix counts as applied only when the rerun shows that exact mutant `Killed`, and every mutant left unfixed is listed in the report. Details: `references/mutation-testing.md`.

## Step 8a — the three risk dimensions and the rules that override them

A finding goes to **auto-fix** when all three are low-risk; otherwise **ask-user**.

1. **Reversibility — how hard is this to roll back?**
   - *Low:* pure addition (new test, new doc, new helper that's only consumed once), or a localised edit (<20 lines, single file) with no API change.
   - *High:* deletes existing behavior, modifies a public type/export, touches >2 files, or changes anything in a migration / schema / generated code.

2. **Blast radius — what does this change affect?**
   - *Low:* internal to one file; or comment-only; or test-only.
   - *High:* any exported function's signature; any prop a sibling component reads; anything imported by ≥3 files.

3. **Forward-binding — does this lock in a future direction?**
   - *Low:* tactical fix that doesn't constrain later design (e.g. inlining a value, tightening a guard, adding a test).
   - *High:* introduces a new abstraction, dependency, naming convention, or architectural seam that other code will follow.

Plus five hard rules that override the matrix:

- **Structural finding (from Agent #7)** → never auto-apply. A behavior-preserving restructuring is inherently high-blast-radius and high-forward-binding; surface it as a proposal and let the user decide. This holds even if the Haiku score is ≥80. "Never auto-apply" means the score alone never applies it; Step 8b may still act on a clear recommendation and report it. In the 2026-10-22 transcript check, every structural question that carried a recommendation was answered as recommended; the one offered without a recommendation was where the user chose. Asked at ≥ `ASK_FLOOR` (40); below it, report-only rather than an interruption.
- **A known-wrong expectation** → never auto-apply. How it is asked: *Known-wrong expectations* above.
- **Suggested fix is unclear or conflicts with current state** → always ask. (Same as Step 7.)
- **A `CLAUDE.md` file or learnings entry explicitly says "always ask the user about X"** → never auto-apply; asked at ≥ `ASK_FLOOR` (40), report-only below.
- **An authorization finding (`agent: "5-security-authz"`)** → never auto-apply. `bucket.py` applies `SECURITY_FLOOR` (80) *before* the always-ask rules, so an authz finding the Stage-2 filter scored below 80 is report-only like any other security finding; at or above it, always ask. Adding or tightening an authz check is high-blast-radius by construction: the failure mode is locking legitimate users out of production, and it is the one class where an auto-applied wrong fix looks exactly like a right one. Injection fixes (parameterize a query) and data-exposure fixes (drop a field from a log payload) are mechanical and subtractive — those take the normal matrix.


## Framing the question for non-expert readers (Step 8b)

This applies only to the findings Step 8b still asks (its "Still ask" list). The user is choosing whether to apply a fix; they need enough context to decide without re-reading the diff. Every finding that reaches this point either had no clear recommendation or is one a rule reserves for the user; either way the call is theirs. When you do hold a recommendation on a reserved finding, say so in the question.

Before the options, write a short framing in the `question` field that covers:

1. **Why you're asking instead of auto-fixing** — name the specific Step 8a dimension(s) that pushed this finding into ask-user (e.g. "high blast radius — touches 4 files and changes an exported signature", "high forward-binding — introduces a new helper module other code will follow", "suggested fix conflicts with current state — needs human resolution", "learnings entry says always ask about X"). One short clause is enough. This tells the user *why their input is required*, not just what the finding is.
2. **What the code in question does**, in plain language — name the function/file, but explain its role without assuming the user remembers the architecture.
3. **What the reviewer is concerned about**, stated as the concrete risk (not the abstract category). "If the user signs out mid-fetch, the old friend list could overwrite the new one" beats "race condition in async state writes."
4. **Why it's borderline** — what makes the issue real, and what makes it possibly not worth fixing (e.g. "currently safe because X, but X isn't guaranteed forever").
5. **What changes if applied** — number of lines, whether tests change, whether behavior changes for any current user.

Write this for a reader who knows the codebase shallowly. Avoid jargon the user wouldn't have used themselves (UUID, predicate, idempotent, etc.) unless you also define it inline. If a term is load-bearing for the decision, define it in one phrase.

**If the user replies "I don't understand" / "explain more" / similar**, do not just re-ask. Step back and explain the finding from first principles in your text response — what the function does, what the situation is, what the answer is today, what the reviewer suggests, and a side-by-side trade-off (a short markdown table works well). Then re-issue the question with a tighter framing. The user should be able to act on the second ask without further questions.

**Do not surface uncertainty by making the user resolve it.** If your scorer landed at 50-79, that's because the finding is genuinely ambiguous. Frame it as "judgment call" rather than "I'm not sure" — the user is the decider, not the rubber-stamp.
