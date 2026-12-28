#!/bin/bash
# Self-heal: ensure a husky repo has the untracked delegators that hand control to
# the global review hooks. Husky's local core.hooksPath shadows the global hooks,
# so without these neither fires here.
#
#   pre-push     -> ~/.git-hooks/review-gate.sh          (blocks unreviewed pushes)
#   post-rewrite -> the skill's own carry-review.sh       (carries a record across a rebase)
#
# carry-review.sh is referenced at its versioned home in the skill rather than
# copied into ~/.git-hooks, which is untracked in either dotfiles repo.
#
# No-op unless this is a husky repo lacking a delegator, or holding an untracked one
# that an older version of this script wrote, which it replaces. Never modifies any
# other existing hook (it may be tracked and team-owned) — just warns. Called by review-loop at
# Step 0.
set -euo pipefail

hp=$(git config --get core.hooksPath 2>/dev/null || true)
case "$hp" in
	*.husky*) ;;      # husky points core.hooksPath into .husky/_
	*) exit 0 ;;      # not a husky repo — the global hook already runs
esac

root=$(git rev-parse --show-toplevel 2>/dev/null) || exit 0
[ -d "$root/.husky" ] || exit 0

# ponytail: --git-common-dir, not "$root/.git" — in a worktree that's a file, and
# mkdir -p on it dies with "Not a directory". The exclude is repo-wide anyway.
excl="$(git rev-parse --path-format=absolute --git-common-dir)/info/exclude"
mkdir -p "$(dirname "$excl")"

# stale_delegator <hook file> <script path> <what it does>: is this exactly what an older
# version of this script wrote? Their last line was `[ -x script ] && script`, which exits
# 1 when the script is absent, and a non-zero pre-push blocks every push. Compared whole,
# never by pattern: a match is deleted, so it must not match a hook someone has edited.
stale_delegator() {
	[ -f "$1" ] || return 1
	local second="#!/usr/bin/env sh
# Personal review-loop $3 (local, untracked). Delegates to the global
# script; no-ops if that is absent (e.g. on a teammate machine).
[ -x \"$2\" ] && \"$2\" \"\$@\""
	# The first version wrote only pre-push, with $HOME unexpanded.
	local first='#!/usr/bin/env sh
# Personal review-loop gate (local, untracked). Delegates to the global gate;
# no-ops if the shared script is absent (e.g. on a teammate machine).
[ -x "$HOME/.git-hooks/review-gate.sh" ] && "$HOME/.git-hooks/review-gate.sh" "$@"'
	# cmp, not "$(cat)": command substitution drops trailing newlines.
	printf '%s\n' "$second" | cmp -s - "$1" || printf '%s\n' "$first" | cmp -s - "$1"
}

# install <hook-name> <absolute script path> <what it does>
install_delegator() {
	local name="$1" script="$2" what="$3"
	local hook="$root/.husky/$name"

	if stale_delegator "$hook" "$script" "$what"; then
		# Replace only on a clear "untracked": otherwise it may be team-owned.
		local tracked
		if tracked=$(git -C "$root" ls-files -- ".husky/$name" 2>/dev/null) && [ -z "$tracked" ]; then
			rm "$hook"
		else
			echo "review-gate: left $hook alone (tracked, or git could not say), but it fails without $script, and a failing pre-push blocks every push" >&2
		fi
	fi

	if [ -f "$hook" ]; then
		grep -qF "$(basename "$script")" "$hook" && return 0   # already delegating — done
		echo "review-gate: $root/.husky/$name exists without the $what line; add it by hand if you want it here" >&2
		return 0
	fi

	{
		echo '#!/usr/bin/env sh'
		echo "# Personal review-loop $what (local, untracked). Delegates to the global"
		echo '# script; no-ops if that is absent (e.g. on a teammate machine).'
		echo "if [ -x \"$script\" ]; then \"$script\" \"\$@\"; fi"
	} > "$hook"
	chmod +x "$hook"

	# Keep it out of git tracking/status via the repo-local exclude.
	grep -qxF ".husky/$name" "$excl" 2>/dev/null || echo ".husky/$name" >> "$excl"
	echo "review-gate: added untracked .husky/$name delegator in $root"
}

install_delegator pre-push     "$HOME/.git-hooks/review-gate.sh" gate
install_delegator post-rewrite "$HOME/.claude/skills/review-loop/carry-review.sh" "review-record carry"
