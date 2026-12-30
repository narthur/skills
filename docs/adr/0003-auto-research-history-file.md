# 0003: Verdicts are also written to a tracked history file

Date: 2026-12-30. Status: accepted.

## Context

`experiment.sh` keeps results only in commit trailers ("Results live only in git commit trailers"). `history` and `report` read those trailers from HEAD's history. No ADR or note records why the trailers were the only record.

A squash merge of a run PR therefore deletes the record from main. taskratchet PR #1627 (reduce-first-load-js run 1) was squash-merged on 2026-12-30, after the end-of-run warning to merge with a merge commit. GitHub also auto-deleted the branch. On main, the next run would not see that Nathan rejected two experiments (removing react-list, native tooltips) and could try them again.

GitHub cannot require a merge commit for some PRs only. Branch rulesets restrict merge methods per target branch, and taskratchet squash-merges all its other PRs into main.

## Decision

Nathan decided on 2026-12-30 that every recorded verdict is also appended as one line to a tracked file, so the record survives any merge method ("yes, change create-auto-research as described").

- The line is part of the commit that carries the verdict. For a reverted experiment it must survive the revert, so it lands with or after the revert commit, not in the commit being reverted.
- `history` and `report` read the file.
- The trailers stay. The keep/revert logic within a run still uses them.
- The end-of-run "merge with a merge commit" warning goes, since any merge method keeps the record.

### Implementation (2026-12-30)

These choices were made while building it, not by Nathan.

- **File:** `history.tsv` in the project skill's folder, next to `auto-research.conf`. `start` creates it. Columns: run, commit, verdict, subject, metrics, checks-adjusted, measured, samples, conf. Tabs and newlines inside a value become spaces. Lines starting with `#` are comments; the first line is a header.
- **Where each line lands:** a baseline's and a kept experiment's line is amended into the commit that carries the verdict. A reverted experiment's line is amended into its revert commit, so reverting the experiment never removes it. The amend is a second step after the trailers are recorded (`git revert` refuses a dirty index, so the reverted line cannot be staged earlier); if it fails, `experiment.sh` stops and says how to finish it by hand. `git add -f` stages the file even under a broad ignore rule.
- **Commit column:** a commit cannot contain its own hash, so baseline and kept lines record `-`. A reverted line records the reverted experiment's short hash. After a squash merge that commit is still reachable from the pull request (`refs/pull/<n>/head`).
- **Run column:** the run's branch name, `auto-research/<NAME>-<timestamp>`. `start` also writes it to a `Run:` trailer on the baseline commit, which `run` and `revert` read.
- **`report`** shows the newest run in the file: the highest run id among the baseline lines. Run ids end in the start time, so they sort by it; file order does not, since a merge can put an older run's lines last. It no longer needs the baseline commit, so it works on a branch the run was squash-merged into.
- **Conf column:** `git hash-object` of `auto-research.conf` at record time. `report` compares the run's baseline line with the current conf for its "conf changed" warning, which used to diff against the baseline commit.
- **Protected-file check:** `run` compares the skill folder and PROTECT against the baseline commit, leaving out `history.tsv`, since every verdict appends to it. Separately, `run` refuses (exit 3) an experiment whose own commit changes `history.tsv`.
- **Merge conflicts:** create-auto-research writes `.gitattributes` into the skill's folder with `history.tsv merge=union`, so a local merge or squash of a second run keeps both runs' lines. The test suite checks this with `git merge --squash`. Whether GitHub's merge button applies the union driver is not verified; if it does not, GitHub reports a conflict that a local merge resolves.

## Consequences

- Two runs on separate branches both append to the file. The union merge driver keeps both sides' lines in local merges; see above for GitHub.
- Records made before this change exist only in trailers. In line with ADR 0001 ("Preserving one run of history isn't worth the compat code"), there's no import step. An import would have to rebuild the run column and could not recover the commit hashes squash merges already discarded, so it was not trivial.
- `history` no longer lists records that exist only as trailers, such as taskratchet's and narthbugz's earlier runs.
- Projects that copied the runner before this change keep the old behaviour until they are synced. Syncing must also add `.gitattributes`.
