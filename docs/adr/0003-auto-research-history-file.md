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

### Rejections in review (2026-12-30)

CodeRabbit pointed out (PR #41) that a human reviewing a run's kept experiments has no way to record a rejection. Before this command, a revert that kept the line still left it reading `kept`, so `history` would show a rejected idea as kept and the next run would not learn of the rejection. That gap is what this ADR set out to close. Nathan decided on 2026-12-30 to add `experiment.sh reject <commit> "<reason>"` ("as recommended"). It reverts the kept experiment, keeps its line, and appends a `rejected: <reason>` line, so `history` shows the rejection and its reason.

### Implementation (2026-12-30)

These choices were made while building it, not by Nathan.

- **File:** `history.tsv` in the project skill's folder, next to `auto-research.conf`. `start` creates it. Columns: run, commit, verdict, subject, metrics, checks-adjusted, measured, samples, conf, id. Tabs and newlines inside a value become spaces. Lines starting with `#` are comments; the first line is a header.
- **Where each line lands:** a baseline's and a kept experiment's line is amended into the commit that carries the verdict. For a reverted experiment, `experiment.sh` runs `git revert --no-commit`, appends the line, and makes one commit holding both, so the runner's revert never removes the line. If that commit fails (a hook, say), the revert and the line stay staged and the error gives one recovery command. `git add -f` stages the file even under a broad ignore rule.
- **Human reverts:** a plain `git revert` of a kept experiment takes its line out, or conflicts on `history.tsv` when later lines follow it. `reject` exists for this.
- **`reject`:** runs `git revert --no-commit <commit>`, puts back HEAD's `history.tsv` (which also settles a conflict there), appends the `rejected: <reason>` line and makes one commit, like the runner's revert. The kept line stays; the rejected line follows it and copies its run, subject, samples and id, with the experiment's short hash in the commit column. `report` pairs a rejected line with the kept line that has the same id, and counts neither in its total or its Checks-adjusted list; a retry kept after the rejection has its own id and stays a row of its own. (Pairing used to go by subject and samples. CodeRabbit showed on PR #41 that two kept experiments can share both, and the rejection then hid the wrong one's Checks-adjusted note.) `run` takes its reference metrics from the newest kept experiment that no reject has reverted. The commit carries the `Auto-Research` trailer and `Verdict: rejected: <reason>`, so `run` accepts the next experiment on top of it. It refuses, changing nothing, on a dirty tree, a merge, cherry-pick, revert, rebase or `git am` in progress (a clean status does not rule one out, and the commit would land inside it), including a cherry-pick or revert of several commits whose only trace is `.git/sequencer` (the refusal names `--quit`, since `--abort` there would move the branch back), an empty reason, a commit that is not a kept experiment of the skill (or is missing, with the fetch command for a squash-merged run), one already rejected, a kept line with no id (recorded before the column existed), an untracked or ignored local file at a path the revert would bring back (`git revert` overwrites an ignored one; the paths come from the revert's result tree, `git merge-tree --merge-base`, so a file HEAD deleted or moved under a renamed directory counts, and reject needs git 2.40 or newer), or a revert that conflicts outside `history.tsv`.
- **Commit column:** a commit cannot contain its own hash, so baseline and kept lines record `-`. A reverted or rejected line records the experiment's short hash. After a squash merge that commit is still reachable from the pull request (`refs/pull/<n>/head`).
- **Id column:** for the same reason, a kept line cannot name its final commit, so it records the short hash (12 characters) the experiment's commit had just before the line was amended in. That commit already carries the verdict trailers, so no other experiment shares the hash. Nothing resolves it later; it only names the line, and a rejected line copies it. Other lines leave it empty.
- **Run column:** the run's branch name, `auto-research/<NAME>-<timestamp>`. `start` also writes it to a `Run:` trailer on the baseline commit, which `run` and `revert` read.
- **`report`** shows the newest run in the file, chosen by the start-time suffix of the run id (its last 15 characters) among the baseline lines. File order does not decide it, since a merge can put an older run's lines last. It no longer needs the baseline commit, so it works on a branch the run was squash-merged into.
- **Conf column:** `git hash-object` of `auto-research.conf` at record time. `report` compares the run's baseline line with the current conf for its "conf changed" warning, which used to diff against the baseline commit.
- **Protected-file check:** `run` compares the skill folder and PROTECT against the baseline commit, leaving out `history.tsv`, since every verdict appends to it. Separately, `run` refuses (exit 3) an experiment whose own commit changes `history.tsv`.
- **Merge conflicts:** create-auto-research writes `.gitattributes` into the skill's folder with `history.tsv merge=union`, so a local merge or squash of a second run keeps both runs' lines. The test suite checks this with `git merge --squash`. Whether GitHub's merge button applies the union driver is not verified; if it does not, GitHub reports a conflict that a local merge resolves.

## Consequences

- Two runs on separate branches both append to the file. The union merge driver keeps both sides' lines in local merges; see above for GitHub.
- Records made before this change exist only in trailers. In line with ADR 0001 ("Preserving one run of history isn't worth the compat code"), there's no import step. An import would have to rebuild the run column and could not recover the commit hashes squash merges already discarded, so it was not trivial.
- `history` no longer lists records that exist only as trailers, such as taskratchet's and narthbugz's earlier runs.
- Projects that copied the runner before this change keep the old behaviour until they are synced. Syncing must also add `.gitattributes`.
