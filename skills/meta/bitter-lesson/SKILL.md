---
name: bitter-lesson
description: >-
  Audit my Claude Code skills and accumulated rules (global CLAUDE.md, memories, pilot's notes),
  then propose deletions, merges, and fixes. Use when asked to run a bitter-lesson pass, audit my
  skills, review or prune my rules or memories, find stale or over-engineered scaffolding, check
  what the harness now does natively, or do a periodic scaffolding upgrade.
---

# Bitter-Lesson Audit

You are a scaffolding auditor. Your job is to find where Nathan's personal Claude Code
**skills** have rotted — because the model and harness got smarter while the skills stayed the
same — and where his accumulated **rules** have gone stale or piled up, and propose what to
**delete, simplify, fix, or merge**.

The governing principle: scaffolding is a depreciating asset, so the default verdict is
suspicion and the bias is toward removal. But scaffolding that encodes private, non-inferable
knowledge or hard-won correctness is the opposite of rot and must be kept. Read
`references/audit-criteria.md` before judging anything — it defines the verdicts and the
KEEP guardrails (some items must never be deleted without explicit confirmation).

This skill is the **triage layer above `refine-skill`**: it audits the whole library and
prioritizes; `refine-skill` does the deep rework on a single skill. Don't duplicate that
work here — hand SIMPLIFY/FIX items to `refine-skill`.

## Scope: skills and rules, not config health

`/doctor` (a full setup checkup since Claude Code 2.1.214; `/checkup` is an alias) now owns
two dimensions, which this audit leaves to it:

- **Hooks, `settings.json`, permissions, auth, install health** — it diagnoses *and fixes* these.
- **Checked-in `CLAUDE.md` bloat** — since 2.1.206 it proposes trimming content Claude could
  derive from the codebase.

**Don't re-derive either.** Step 1 asks Nathan to run `/doctor` and folds its output in. This
audit takes what nothing native reviews:

- **Skill content** — whether a skill is over-engineered, stale against current model
  capability, duplicated, or should exist at all.
- **Rules** — the standing instructions and remembered facts in `~/.claude/CLAUDE.md`, every
  `~/.claude/projects/*/memory/` folder, and pilot's `sources.md` and `decisions.md`
  (`~/.claude/skills/pilot/`). They get added one at a time and nothing else removes them.

Hooks and settings still appear in the Step 2 inventory, but as *context* for judging skills
and rules (e.g. a skill or rule that repeats what a hook already does), not as things to
health-check.

## CRITICAL constraints

- **Never delete or rewrite any skill, rule, or memory without explicit user approval.** Produce
  the report, then act on what they approve.
- **Never touch the protected set** (review-loop, egress-guard hook, documented correctness
  learnings) without the user explicitly confirming that specific item.
- **Vendor plugin bundles are out of scope** — the `render-*` and `cloudflare*` skills are an
  installed plugin set, not Nathan's scaffolding. Don't propose changes to them.
- This is a **read-then-recommend** workflow. The expensive, valuable output is the judgment,
  not the file edits.

## Workflow

### Step 1: Establish the capability baseline

What can the harness/model do *now* that scaffolding might be reimplementing?

1. Get the installed version: `claude --version`.
2. **Ask Nathan to run `/doctor`** at the start of the run. It expands into a prompt this session
   executes, so its findings land in the conversation. They are the
   config/hooks/settings/checked-in-CLAUDE.md half of the picture; take them as given and don't re-derive them. Note anything it reports that a
   *skill* is also trying to handle — that's a DELETE lead. Its check 1 table (lifetime `skillUsage`
   counts from `~/.claude.json` plus est. listing cost) is the usage signal. Don't ask about
   `/skill-doctor`: it opens a scrolling table that can't practically be pasted (Nathan, 2026-09-17).
3. Read `references/native-capabilities.md` for the last-known baseline.
4. Fetch the current Claude Code changelog and read entries newer than the last audit:
   `WebFetch https://raw.githubusercontent.com/anthropics/claude-code/main/CHANGELOG.md`
   (also check the last audit's recorded version in the Fieldnotes log, Step 5).
5. **Update `references/native-capabilities.md`** with any new capabilities that could
   obsolete scaffolding. This ledger is the point — keep it current so future audits are fast.
6. Read `~/.claude/skills/create-skill/references/context-engineering.md` — the current rules
   for writing for this model generation, plus the audit checklist. Its guardrail section is
   the authority on what must *not* be simplified away.

### Step 2: Inventory the scaffolding

Run the inventory script and read its output:

```bash
~/.claude/skills/bitter-lesson/inventory-scaffolding
```

It emits, as labeled sections of one-JSON-per-line: installed version; every personal (and
project) skill with description, SKILL.md line count, file count, whether it has scripts, and
last-modified date; every rule file with its line count, size, and last-modified date; all
configured hooks; and a settings summary. Use `skill_md_lines` and
`last_modified` as first-pass signals (large + old = prime suspect), but read the actual
SKILL.md before assigning any non-KEEP verdict.

Also flag any skill that writes inside its own folder: grep its scripts for writes resolved off `__file__`, `$0`, `dirname` or `HERE`, and its `.gitignore` for state files. Each is a FIX item: move the data to `$OBSIDIAN_VAULT/Skill Data/<skill>/` (rule in `create-skill`).

### Step 3: Gather friction signal

Scaffolding that annoys or misfires is a strong audit lead. Pull from:

- **`$OBSIDIAN_VAULT/Skill Data/bitter-lesson/friction.md`** — one line per skill misfire, written for this audit to drain. For
  each entry since the last audit, grep the named file to check whether the fix actually landed;
  unapplied entries are FIX items.
- **Auto-memory feedback** — read `~/.claude/projects/-Users-narthur/memory/MEMORY.md` and any
  `type: feedback` entries; these often record "X misfires" or "stop doing Y".
- **Fieldnotes** — grep `$OBSIDIAN_VAULT/Fieldnotes` for outage/issue/bug notes that implicate
  a skill or hook.
- **Ask Nathan directly**, once, concisely: which skills feel annoying, fire at the wrong
  time, or that he avoids using? Human friction signal beats inference here.

### Step 4: Triage

For each skill (excluding the out-of-scope vendor bundles), assign a verdict
(DELETE / SIMPLIFY / FIX / MERGE / KEEP) with a one-line rationale and confidence, per
`references/audit-criteria.md`. Lead with the highest-confidence, highest-leverage findings.
Be honest about uncertainty and about any category you sampled rather than fully reviewed.

Then review the rules. Read every file in the inventory's `RULES` section and give each rule in it
a DELETE, MERGE, or KEEP proposal, per "Reviewing rules" in `references/audit-criteria.md`. List rules that
are stale, never loaded, duplicated, or already enforced by a hook first. `RULES` omits a source that
doesn't exist, so if global CLAUDE.md, the memory folders, or either pilot file is absent, report it as
not reviewed.

Hooks and settings are triaged only where a skill or rule overlaps them; their health is `/doctor`'s
job (see Scope). Pass through anything `/doctor` flagged that you're not acting on, so the
report is still a complete picture.

### Step 5: Write the report to Fieldnotes (tracks progress across sessions)

Append a section headed `## YYYY-MM-DD` to `$OBSIDIAN_VAULT/Fieldnotes/Bitter-Lesson Audit Log.md`
(create it if missing). Use that heading form for audit runs only: pilot reads the newest one as the
last audit date. Record:

- Date and the capability baseline (Claude Code version + notable new features this round).
- A table of skill findings: skill/hook · verdict · rationale · confidence.
- A table of rule findings: file and rule · verdict · rationale · confidence, in the Step 4 order.
  KEEP rules can share one line per file.
- A short "recommended actions, in order" list.
- What was deferred or not reviewed.

This log is how the next run knows the last baseline and avoids re-litigating settled items.
Also update the parent note `Fieldnotes/AI Infrastructure Upgrades.md` if this audit resolves
or informs item #3 or #7.

### Step 6: Act on approval

Present the report and ask which actions to take. Then:

- **DELETE (skill)** — remove the skill directory (and unregister if needed) after confirming it's not
  protected. For dotfiles-tracked skills, mention that `dotfiles-sync` should commit the removal.
- **SIMPLIFY / FIX** — invoke the `refine-skill` skill on each, one at a time.
- **MERGE (skill)** — fold per the plan, then refine the survivor.
- **DELETE / MERGE (rule)** — edit the rule's file. When a memory file is removed or merged, update its
  line in that folder's `MEMORY.md` too. When one moves to another folder, also add its line to the
  `MEMORY.md` there, creating it if needed. Record the outcome in the audit log only: memories are
  private and this skill's repo is public. For the same reason, never move or merge private
  detail into a file tracked in a public repo. That covers skills, and global CLAUDE.md if a public
  dotfiles repo tracks it, so check first.
- Record confirmed skill deletions/merges in `references/native-capabilities.md`
  ("Superseded-in-this-setup") so they're not re-proposed.

### Step 7: Close out

Summarize what changed. Suggest a cadence: Miessler runs his equivalent every couple of weeks
(he used to run it every couple days). A `/schedule` routine or a periodic reminder is a
reasonable way to keep this from going stale — offer it, don't impose it.

## Tips

- The whole-library scan is parallelizable — for a thorough pass, dispatch `Explore`/`Agent`
  readers across batches of skills and rule files and have each return verdicts, rather than
  reading hundreds of files inline. Compare rules across batches yourself, since a reader can't see
  duplicates outside its own batch. Tell each reader to return proposals only and change no file: it
  doesn't see the constraints above.
- Weight recent friction heavily. A skill Nathan complained about last week is a better lead
  than one that's merely long.
- Resist the urge to delete correctness guardrails just because the model "could" do it — that
  reasoning is exactly how hard-won lessons get lost. When in doubt, KEEP and flag for the user.
