# 0004: The run procedure is a copied file, and Needs-approval is a template feature

Date: 2026-12-31. Status: accepted.

## Context

Nathan plans a blog post about `create-auto-research` and decided on 2026-12-31 to get the skill to "stable" first ("lets keep working on auto-research stuff with an eye to getting the skill to stable so I can publish a blog post about it"). Of the options for what "stable" means, he chose B ("agree, b"): fix the known template bugs, and settle the layout of what lands in a reader's repo before the post describes it.

Two things stood in the way.

- **The generated SKILL.md mixed two kinds of text.** `template/SKILL.md.tmpl` held the whole run procedure (the loop, what to do on each exit code, rejecting a kept experiment in review) next to the project's own metric, guards and rules. Each project got its own filled-in copy of the generic text. So a fix to that text reached a project only by hand-editing its SKILL.md, around whatever that project had added. `experiment.sh` did not have this problem: it is copied unchanged.
- **Needs-approval was a taskratchet-only convention.** For `reduce-first-load-js`, Nathan said a visible change, or dropping a dependency used in only a couple of places, "could be the right call. But it would need my consideration and approval." Its SKILL.md lets the agent try such a change if the commit carries the trailer `Needs-approval: <what changes>`, and step 5 holds a hand-written `git log` query to list those experiments, since `report` did not show the trailer. A squash merge drops the trailer, so after one the query finds nothing. ADR 0003 moved every other part of the record into `history.tsv` for this reason.

## Decision

### The procedure moves to `scripts/loop.md`, copied unchanged

Nathan agreed on 2026-12-31 ("sure") to a runner-owned markdown file next to `experiment.sh`. The reasons given with the recommendation: a readable file helps the post, and two copied files cost little more than one.

- `template/loop.md` lands at `.claude/skills/<name>/scripts/loop.md`. It holds how the keep rule works in outline, the rules every run follows, the loop, what to do on each `run` exit code, how to label a Needs-approval change, rejecting a kept experiment in review, and fetching commits after a squash merge.
- It has no placeholders, so every project's copy is byte-identical to the template. It names the skill's folder as `<skill>`, which the generated SKILL.md defines.
- The generated SKILL.md keeps only what is specific to the project: the metric and guards, the project's rules for measuring (side effects, PROTECT paths), which changes need approval, and the profiling command. It tells the agent to follow `scripts/loop.md`, and says it wins where the two differ, so a project can still override a step.

### Needs-approval is an optional trailer recorded in `history.tsv`

Nathan decided on 2026-12-31 ("Sure, template feature."). The reason given with the recommendation: any metric can be won by quietly changing what users see.

- The generated SKILL.md has an optional **Needs approval** section listing which kinds of change need a human's approval. create-auto-research asks for them in its Scan step; a project with none leaves the section out.
- The agent may try such a change, labelled with the trailer `Needs-approval: <what changes>`. `loop.md` describes this once for every project.
- `history.tsv` gets an 11th column, `needs-approval`, holding the trailer's value, so the label survives a squash merge.
- `report` lists kept experiments with the trailer first, before the Checks-adjusted ones, and marks their rows `needs approval`. It leaves out reverted experiments (nothing of theirs merges) and those rejected in review.
- A rejected one is given up with `experiment.sh reject`, as before.

### Implementation choices (2026-12-31, the builder's, not Nathan's)

- **A new column, not a reuse of `checks-adjusted`.** Readers of the 10-column files taskratchet and narthbugz already have keep working: awk reads an absent 11th field as empty, and `start` appends to an existing file without writing a second header. A rejected line leaves the column empty.
- **`history` prints the column too**, as its 7th, so the next run can see that an idea needed approval.
- **`history` says so on stderr when `history.tsv` does not exist**, instead of printing nothing, which read as "nothing tried before".
- **A failing `SETUP_CMD` now puts back any tracked file it changed** before the first swap in `run`, back on the experiment after a swap, and in `start`. Before, only a failure with the reference checked out restored anything, through the EXIT trap, although `help` and ADR 0002 said it always did (skills#40, item 1).

## Consequences

- A change to the procedure reaches a project by copying `loop.md` again, like `experiment.sh`. A project's SKILL.md changes only when its metric, rules or approvals do.
- Projects set up before this keep their long SKILL.md until synced. Syncing taskratchet and narthbugz is planned as separate PRs; taskratchet's hand-written Needs-approval query goes then.
- The trailer is still self-reported: nothing detects an unlabelled visible change. The taskratchet run showed this (one visible change carried no trailer). A screenshot guard was considered there and not chosen, as too slow per measurement.
- `report` still prints no commit hash for kept rows (their line is inside their own commit). `loop.md` gives `git log --oneline --grep='^Verdict: kept$'` to find the hash `reject` needs.
- Not covered: `reject` on kept lines seeded by hand without an id. Nathan left this out on 2026-12-31; only his two repos have such lines.

## Addendum: stacked runs (2026-12-31)

A review of this branch found that `report` lists Needs-approval experiments only for the newest run. If run 1 keeps one and isn't merged, and run 2 starts from run 1's branch, run 2's branch carries it but run 2's `report` doesn't list it, so it could merge unapproved. Three options were offered: no change, a `report` that lists every run on the branch, or a warning from `start` when it happens. Nathan chose the warning: "Let's do the middle option. I don't know what my workflow long-term will be."

- `start` warns on stderr, and goes on, when HEAD's `history.tsv` has kept Needs-approval experiments that are not rejected and not in `origin/HEAD`'s `history.tsv`. It names each one with its Needs-approval value. `report` is unchanged.
- It compares against `origin/HEAD`'s tip as last fetched, not the merge-base, so a run squash-merged there counts as merged. Lines match by id, or whole line for a seeded line without one.
- Without `origin/HEAD` the check is skipped, since every kept line ever merged would otherwise be listed. (The builder's choice, not Nathan's.)
