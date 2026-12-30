# Bitter-Lesson Audit Criteria

The governing idea (Richard Sutton's Bitter Lesson, applied to personal scaffolding):
**as the model and harness get smarter, the specific ways you told them to do things get
dumber.** Scaffolding is a depreciating asset. Every skill, rule, hook, and setting is a
standing liability — context cost, a maintenance burden, and a place for stale assumptions
to hide. The default verdict is therefore *suspicion*, and the bias is toward **deleting and
simplifying**, not preserving.

But not everything is depreciating. Scaffolding that encodes **private, non-inferable
knowledge** (your credentials, your project specifics, your idiosyncratic preferences,
hard-won correctness lessons) is exactly what the model *can't* derive on its own and should
be kept. The audit is the act of separating the two.

## Verdicts

Assign each skill/hook one verdict plus a one-line rationale and a confidence (high/med/low).
Rules use only DELETE, MERGE, and KEEP (see "Reviewing rules"):

- **DELETE** — the harness or model now does this natively, OR it's unused, OR it duplicates
  another skill. Net liability.
- **SIMPLIFY** — still useful, but over-engineered: too much hot-path prose, scripts that
  reimplement now-native tools, step-by-step procedures the model would now infer. Hand to
  the `refine-skill` skill.
- **FIX** — useful and correctly scoped, but contains stale facts: dead API flags, renamed
  files, removed commands, wrong model IDs/prices. Correct it (don't hedge).
- **MERGE** — overlaps materially with another skill; fold them.
- **KEEP** — earns its place. Encodes private knowledge or hard-won correctness. Leave alone.

## DELETE heuristics (the core of the bitter-lesson pass)

A skill is a DELETE candidate when a native capability has caught up. Check each against the
current capability baseline in `native-capabilities.md`:

- Reimplements a tool the harness now ships (custom web search vs native WebSearch/WebFetch;
  custom fan-out vs the Agent tool / Workflow; a bespoke scheduler vs `/loop` & `/schedule`;
  manual planning ritual vs Plan mode).
- Spells out a procedure the model now reliably does unprompted (e.g. "how to write a good
  commit message", "how to read a stack trace"). If the SKILL.md is mostly generic best
  practice with no private specifics, it's scaffolding the model has outgrown.
- **Unused.** No evidence of invocation in memory, Fieldnotes, or recent transcripts, and the
  user doesn't recognize needing it. Dead weight.
- Duplicate / superseded (e.g. a v1 left behind after a v2; note the existing
  `coderabbit-review-loop` → `review-loop` supersession already documented in its own
  description).

## SIMPLIFY heuristics

- SKILL.md is long (rough flag: >200 lines) AND much of it is situational — move to
  `references/`. Every line in SKILL.md loads on every invocation.
- Inline command sequences always run the same way — extract to a script.
- A script reimplements something now native — replace the script call with the native tool.
- Defensive hedging ("you might want to consider possibly…") — make it direct or cut it.

## Reviewing rules

A rule is one standing instruction or remembered fact: a section or bullet in `~/.claude/CLAUDE.md`,
a memory file, or an entry in pilot's `sources.md` or `decisions.md`. When only part of a rule is
wrong, propose deleting that part and keeping the rest.

List these first:

- **Stale → DELETE.** What it describes was abandoned, removed, or fixed. Check the thing itself (the
  file, job, tool, or decision); age alone is not evidence. Memories sometimes record that another
  rule is stale. Example: a memory says a tool was uninstalled, but global CLAUDE.md still tells every
  session to run it. An entry that exists to record that something is dead or was declined is not
  stale: KEEP it while it stops the thing from being tried or suggested again.
- **Never loads → MERGE.** A project's memories load only for sessions in that project's path, so if the
  project moved or was removed, they load nowhere. The folder is named after the path with every
  non-alphanumeric character turned into `-`, so don't decode the name: `-Users-me-code-my-app` could be
  `code/my-app`, `code/my.app`, or `code/my/app`. Treat it as never loading only when no existing directory
  encodes to that name; if unsure, KEEP and say so. Propose moving each rule that still holds to where
  it will load: the memory folder for the project's current path, or global CLAUDE.md if the project is gone
  and the rule applies elsewhere. DELETE the rest. If the new home is tracked in a public repo, which
  global CLAUDE.md can be, don't propose moving a rule that holds private detail there: KEEP it and say why.
- **Duplicated → MERGE, or DELETE the redundant copy.** Another rule or a skill already says it.
  Example: two memories in one folder recording the same build quirk under different file names. Name
  the survivor and any detail it must absorb. A project's memories load only for that project, so
  copies in two folders are redundant only if the survivor loads everywhere the rule is needed.
- **Enforced by a hook → DELETE.** Read the hook and confirm that it is registered in `settings.json`
  and covers the whole rule. The 2026-06-19 audit found a guard hook that existed but wasn't
  registered.

Then the rest: DELETE what the model does unprompted or what no longer affects any decision, MERGE
narrow rules that are instances of one broader rule, and KEEP what the next section protects.

## What protects a skill or rule from deletion (KEEP)

- **Credentials / connection details** the model can't know (DB DSNs, API endpoints, account
  IDs, org-specific config).
- **Idiosyncratic preference** — your conventions, not the model's defaults (e.g. your CRM
  format, your Fieldnotes conventions, `voice`'s dated corrections). Note this protection is
  strong but not absolute: `caveman` held it for two audits and Nathan still chose deletion in
  2026-09 once the native "Concise" output style covered it and the log showed no use. Surface
  the overlap and let him decide rather than assuming either way.
- **Hard-won correctness** — guardrails that exist because something broke. These are the
  *opposite* of bitter-lesson rot: they're institutional memory. Examples in this setup:
  `review-loop`, the egress-guard hook, the CodeRabbit one-review-per-PR learning. **Never
  delete these without explicit user confirmation**, even if they look like "the model could
  do this now."
- **Vendor doc bundles** (the `render-*` and `cloudflare*` plugin skills) — these are an
  installed plugin set, not your scaffolding. Out of scope; don't propose changes.

## Confidence calibration

- Be willing to recommend deletion at *medium* confidence — the user approves before anything
  is deleted, so a wrong-but-flagged candidate costs only a moment of their attention.
- But surface uncertainty honestly. Don't present a low-confidence guess as a clear win.
- If you bounded the audit (sampled, skipped a category), say so — silent truncation reads as
  "I reviewed everything" when you didn't.
