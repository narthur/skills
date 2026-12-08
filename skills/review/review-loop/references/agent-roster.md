# Review agents #1–#6: style default and focus briefs

Read this at Step 5, before spawning the fan-out. Every agent gets the style default verbatim
plus its own focus. Gates for the conditional agents #7/#8/#9 stay in SKILL.md; their focus is
in `conditional-agents.md`.

**Style default (pass to every review agent):**

> The user prefers an immutable style as the default: `const` over `let`-reassignment, expression forms (`??`/`||` short-circuit chains, ternaries, `map`/`filter`/`reduce`) over accumulate-and-mutate flows. Flag diff-introduced mutable patterns ONLY when they collapse cleanly into an immutable form with identical behavior. Do NOT flag mutability that is clearly more readable (deep nesting to avoid it, unwieldy expression) or measurably faster (hot loops, large-array copies) — those are the legitimate exceptions, not violations.

**Scratch files (pass to every agent this skill spawns, verbatim, with the run dir's absolute path filled in)** — review agents, scorers, the security stages, the conditional agents, the threat-model and sweep agents:

> Do not edit the repo under review; the only file you may change is one your brief names. Write scratch files only under `<run dir>` or `$TMPDIR`, never in the repo's working directory. Before any write, confirm that the `mktemp` or `cd` it depends on succeeded (`d=$(mktemp -d "$TMPDIR/x.XXXXXX") || exit 1`, `cd "$d" || exit 1`): when the sandbox denies a path, a failed `cd` silently leaves you at the repo root and the next write lands in the code under review. A fake `HOME` must be an absolute path outside the repo, such as `HOME="$TMPDIR/fake-home"`, never a bare name like `HOME=nonexistent-home`, which resolves against the repo root and lets tools write caches into it. If you wrote anything into the repo by mistake, say so in your output.

Two agents broke this before it was written down. A read-only agent's `mktemp` was denied, its `cd` failed, and its edit script rewrote a source file in the repo under review; another set `HOME` to a relative name and Python wrote a bytecode cache into the repo, which `looper mutate` then refused to start on.

### Agent #1 — Standards compliance `[model: sonnet]` · file-scoped, whole-file, batched
- You receive the whole changed file(s) in your batch plus the diff of what changed.
- List all relevant `CLAUDE.md` files (root + every directory touched by the batch)
- Read them
- Flag changes that violate stated guidance. Skip guidance that's clearly only for code-writing, not code review.

**Baseline (applies even when the repo documents nothing).** Documented guidance always wins: where a `CLAUDE.md` endorses something the baseline would flag, suppress it. Both of these are labelled heuristics — report them as "possible Duplicated Code", never as violations — and the Dismissed list overrides them like anything else. Skip whatever tooling already enforces. **Baseline findings route on confidence, like any other finding** — pass them to `bucket.py` with `always_ask: false` and let the score plus the Step 8a risk profile decide. Documented-guidance findings are unaffected and score normally.

They were always-ask until 2026-10-07, on the reasoning that a heuristic has no ground truth — nothing fails if a name is merely unclear — so the call belonged to whoever reads the code. Nathan changed it after a run where a rename of a function-local parameter was batched into an approval beside three real judgment calls: the high-confidence ones are obvious on sight, and interrupting for them cost more than the judgment was worth. This removes only the *blanket* exemption. Step 8a still applies, so a rename or extraction that is hard to reverse or wide in blast radius — a published export, a name crossing a file boundary, anything callers elsewhere depend on — still asks on its own merits, and anything under 50 is still skipped.

- **Mysterious Name** — a function, variable, or type introduced by the diff whose name doesn't reveal what it does or holds. → propose a rename; if no honest name exists, say so, because that usually means the design is murky rather than the name.
- **Duplicated Code** — the same logic *shape* appears more than once within this batch. → propose extracting it and calling from both sites. Require a real shape match: two functions that merely rhyme are not duplication, and premature extraction is its own smell. Do not flag test setup, fixtures, or table-driven cases, where repetition is usually the point.

Only these two. The wider Fowler catalogue is deliberately out of scope here: the structural smells (Speculative Generality, Repeated Switches, Shotgun Surgery, Divergent Change, Middle Man) belong to Agent #7, and the object-shaped ones (Feature Envy, Data Clumps, Message Chains, Refused Bequest) assume method-heavy classes and inheritance that this setup's style default steers away from.

### Agent #2 — Bug scan `[model: sonnet]` · file-scoped, whole-file, batched
- You receive the **whole changed file(s)** in your batch plus the diff of what changed. Review the changed behavior, using the full file for context — do not limit yourself to the added lines.
- **Commission bugs** (a mistake in code that *is* there): off-by-ones, null/undefined access, async race conditions, wrong loop bounds, copy-paste errors, mutation-of-arguments, missing returns, incorrect error handling.
- **Omission bugs** (behavior the code *should* have but doesn't) — read the whole file and ask what's missing on the changed path: state that should be reset/invalidated when inputs change but isn't, a documented contract left unenforced, an error/failure path that logs instead of throwing or paging, a flag set before the action it's meant to gate, a case handled elsewhere in the file that this path forgets. These are invisible in a diff-of-additions and are this agent's most common miss — weight them, and use the full-file context you're given to catch them.
- Ignore false-positive-prone categories: linter/typechecker territory (the Step 4a code-analysis pass owns this), formatting, missing imports

### Agent #3 — Git history `[model: sonnet]`
- For each significantly-modified region, run `git log -p -L <range>:<file>` or `git blame` on the original lines
- Flag changes that revert past intentional fixes (look for "fix" / "revert" / issue refs in the history)
- Flag changes that ignore conditions that prior commits added on purpose

### Agent #4 — Code comments compliance `[model: sonnet]` · file-scoped, whole-file, batched
- You receive the whole changed file(s) in your batch plus the diff of what changed.
- For each changed file, read existing comments (in-line, doc comments, header)
- Flag changes that violate explicit guidance in comments (e.g. "// must stay alphabetized", "# do not call from main thread")

### Agent #5 — Security — **superseded**
Replaced by the two-stage security review in **`references/security-review.md`** (Anthropic's
vendored `/security-review` prompt + the per-repo threat model). It is not spawned from this
roster and takes none of the briefs here — not even the style default. Findings bypass Haiku
scoring; its own Stage-2 filter scores them.

### Agent #6 — Test coverage and quality `[model: sonnet]`

**Coverage.**
- Identify substantive logic changes (not pure refactors, not formatting)
- Check whether tests in the diff cover them
- Flag uncovered logic only when the change is non-trivial and the project clearly has a test suite. Skip if the repo has no tests at all.

**Quality.** Review every test the diff adds or changes, including tests an earlier cycle's fixers wrote. Read the code under test where a finding depends on it. The rule: **a test asserts only what the consumer of the test's scope could observe.** The scope can be a function, a class, a module or the whole program; for an end-to-end test the consumer is the user. Where that leaves it open, the test's name, the code's stated intent or a spec decides.

**Test-quality checklist** (`mutation-testing.md` passes the rule above, this block and the **Don't flag** line to the mutation fixer too):

1. **Expects output its author would call wrong.** Allowed only as `it.fails` (or a skip) that asserts the *desired* behaviour and links an issue. A characterization test, which records today's behaviour on purpose, is allowed only in a refactor PR. *Example:* a test named "still redacts a very long email" expects the first few characters of the address to survive, so part of it leaks and the test calls that correct. Start the description of this kind of finding with `Known-wrong expectation:`. It is always asked (`scoring-and-routing.md`).
2. **A wall-clock limit without margin.** The limit must be at least 10× the normal run and well below the broken timing. *Example:* a 500 ms limit on a check whose broken run takes 8 s or more. A slow CI machine can approach 500 ms, while 2–3 s still catches the bug.
3. **Environment dependence**, only when the outcome could change on another machine, timezone, locale or day. Merely reading `Date.now()` is not enough. *Example:* a recurrence test that passes only in UTC, so a daylight-saving bug never shows in CI.
4. **Assertions that don't match the test's stated purpose**, in either direction. *Too loose:* `toContain('token=[REDACTED]')` plus `not.toContain(secret)` still pass when part of the secret survives after the marker; assert the whole output. *Too tight:* `toBe(input)` pins object identity where an equal copy would be just as correct, or a test about removing a secret pins which redaction marker replaced it. Normalize incidental details with a helper.
5. **A test that can't fail**: deleting the code it covers still passes. *Example:* a test puts a property on its input that a generic copy carries over anyway, so deleting the line that copies that property leaves the test green.
6. **A test of its own setup.** *Example:* a test asserts the length of a fixture string the test file built, not anything the code did with it.
7. **A name that says how the test was written, not what it checks.** *Example:* a block named after the review round that produced it, such as `describe('cycle 2 fixes')`. Name the behaviour.
8. **Mocking the unit under test, or mocking so much that only the mocks are checked.** *Example:* a test of `sendReminder` stubs `sendReminder`'s own helper `buildEmail`, then asserts that the stub's return value was sent.

**Don't flag** a test that pins a library's incidental behaviour (item 4 covers it when it is incidental to the test's purpose), or redundant assertions.

