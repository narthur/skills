# 0002: SETUP_CMD brings untracked state in line with each tree

Date: 2026-12-28. Status: accepted.

## Context

`run` measures the reference and the experiment in pairs by checking out the reference's tracked files over the experiment and back. Untracked state the measurement depends on, such as `node_modules` or a gitignored generated client, does not follow the swap.

- In narthbugz, an experiment that removed `nock` failed with exit 5 on the reference side: the reference imports nock, which was no longer installed. The workaround was to install the baseline's lockfile by hand before `run`, so both sides shared a `node_modules` that had nock. As a result, the measured gain covered the code change but not the smaller install.
- A fresh checkout failed `start` because `CHECK_CMD` needed a gitignored generated client. narthbugz first put a "run codegen before start" rule in its generated SKILL.md, and later added a `postinstall`.

## Decision

Nathan decided on 2026-12-28 to add an optional `SETUP_CMD` to `auto-research.conf`, choosing it over installing a superset of both sides' dependencies once ("A sounds better to me, since that also addresses the setup issue").

- `run` executes `SETUP_CMD` after every swap, both into the reference and back, before measuring. Each side is then measured with its own dependencies.
- `start` and `run` also execute it before `CHECK_CMD`, so a fresh checkout works without project-specific rules. (`calibrate` no longer exists; ADR 0001 removed it.)
- Its time is not part of any measurement.
- Empty means no setup, which is the current behaviour.
- The create-auto-research procedure asks what a fresh checkout needs, and writes the answer into `SETUP_CMD`.

## Rejected

- **Superset install once before the pairs.** It's faster, but both sides share one `node_modules`, so a dependency removal is measured only for its code change.
- **Running setup only when the swap touches a lockfile or manifest.** It needs a pattern setting. pnpm's offline install is nearly instant when nothing changed, so the saving does not pay for the setting. Revisit this if a project's setup is slow.

## Consequences

- Each pair costs two extra `SETUP_CMD` runs, so the command must be idempotent and fast. For package managers, that means an offline install from a warm cache (`pnpm install --frozen-lockfile --offline`).
- After a revert, or a setup that failed mid-pair, untracked state can be the other tree's until the next `start` or `run`, which runs setup first. The mid-pair exit-6 message and `help` say so.
- A `SETUP_CMD` that fails, or that leaves different state on the two sides for reasons other than the trees, makes the run unreliable. A failing `SETUP_CMD` stops the run with exit 6, records nothing, and restores the tracked files.
- `SETUP_CMD` is part of the conf, so changing it mid-run is refused like any other conf edit.
