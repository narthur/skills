#!/bin/bash
# Self-check for ensure-husky-gate.sh: creates delegator in a husky repo, is
# idempotent, no-ops in non-husky repos, and won't clobber an existing hook.
set -euo pipefail
# Absolute: the tests cd into temp repos, so a $0-relative path breaks after the first cd.
script="$(cd "$(dirname "$0")" && pwd)/ensure-husky-gate.sh"
# ${TMPDIR:-/tmp}: a bare `mktemp -d` is refused under the sandbox, which made
# this test unrunnable there. Matches the other three test files in this dir.
tmp=$(mktemp -d "${TMPDIR:-/tmp}/ensure-husky-gate-test.XXXXXX")
trap 'rm -rf "$tmp"' EXIT

# --- husky repo missing the delegator → creates it, adds to exclude ---
hr="$tmp/husky"; mkdir -p "$hr"; cd "$hr"
git init -q
mkdir -p .husky/_
git config core.hooksPath .husky/_
"$script" >/dev/null
[ -f .husky/pre-push ] || { echo "FAIL: delegator not created"; exit 1; }
grep -q 'review-gate.sh' .husky/pre-push || { echo "FAIL: delegator missing gate call"; exit 1; }
grep -qxF '.husky/pre-push' .git/info/exclude || { echo "FAIL: not excluded"; exit 1; }
[ -x .husky/pre-push ] || { echo "FAIL: not executable"; exit 1; }
# post-rewrite carries a review record across a rebase; husky shadows the global
# hook for it exactly as it does for pre-push, so it needs its own delegator.
[ -f .husky/post-rewrite ] || { echo "FAIL: post-rewrite delegator not created"; exit 1; }
grep -q 'carry-review.sh' .husky/post-rewrite || { echo "FAIL: post-rewrite delegator missing carry call"; exit 1; }
grep -qxF '.husky/post-rewrite' .git/info/exclude || { echo "FAIL: post-rewrite not excluded"; exit 1; }
[ -x .husky/post-rewrite ] || { echo "FAIL: post-rewrite not executable"; exit 1; }

# --- the delegators run: absent script → no-op, present script → its verdict stands ---
# HOME is baked into the hook when it is written, so each case is its own repo. git runs a
# hook through husky's `sh -e`, and a non-zero exit from pre-push blocks the push.
run_hook() { echo "refs/heads/x" | sh -e ".husky/$1" origin url; }
no="$tmp/no-gate"; mkdir -p "$no/.husky/_" "$tmp/home-without"; cd "$no"
git init -q; git config core.hooksPath .husky/_
HOME="$tmp/home-without" "$script" >/dev/null
for h in pre-push post-rewrite; do
	run_hook "$h" || { echo "FAIL: $h fails when its global script is absent"; exit 1; }
done

hg="$tmp/home-with"; mkdir -p "$hg/.git-hooks"
yes="$tmp/with-gate"; mkdir -p "$yes/.husky/_"; cd "$yes"
git init -q; git config core.hooksPath .husky/_
HOME="$hg" "$script" >/dev/null
printf '#!/bin/sh\necho "$@" > "%s/args"\ncat > "%s/stdin"\n' "$tmp" "$tmp" > "$hg/.git-hooks/review-gate.sh"
chmod +x "$hg/.git-hooks/review-gate.sh"
run_hook pre-push || { echo "FAIL: pre-push fails when the gate passes"; exit 1; }
[ "$(cat "$tmp/args")" = "origin url" ] || { echo "FAIL: the gate did not get the hook's arguments"; exit 1; }
[ "$(cat "$tmp/stdin")" = "refs/heads/x" ] || { echo "FAIL: the gate did not get the pushed refs on stdin"; exit 1; }
printf '#!/bin/sh\nexit 7\n' > "$hg/.git-hooks/review-gate.sh"
rc=0; run_hook pre-push || rc=$?
[ "$rc" = 7 ] || { echo "FAIL: a refusing gate does not block the push (exit $rc)"; exit 1; }
cd "$hr"

# --- a hook this script wrote before the `if` is repaired; anything else is left alone ---
old_hook() {
	printf '%s\n' '#!/usr/bin/env sh' \
		"# Personal review-loop $1 (local, untracked). Delegates to the global" \
		'# script; no-ops if that is absent (e.g. on a teammate machine).' \
		"[ -x \"$2\" ] && \"$2\" \"\$@\""
}
or="$tmp/old-hook"; mkdir -p "$or/.husky/_"; cd "$or"
git init -q; git config core.hooksPath .husky/_
gate="$tmp/home-without/.git-hooks/review-gate.sh"
carry="$tmp/home-without/.claude/skills/review-loop/carry-review.sh"
old_hook gate "$gate" > .husky/pre-push
{ old_hook "review-record carry" "$carry"; echo "echo mine"; } > .husky/post-rewrite
cp .husky/post-rewrite "$tmp/edited"
HOME="$tmp/home-without" "$script" >/dev/null
run_hook pre-push || { echo "FAIL: an old generated hook was not repaired"; exit 1; }
cmp -s .husky/post-rewrite "$tmp/edited" || { echo "FAIL: rewrote a hook someone had edited"; exit 1; }
# Edits that keep the hook at four lines, or at four newlines, are still edits.
{ old_hook gate "$gate" | sed '$d'; echo "[ -x \"$gate\" ] && ./lint.sh && \"$gate\" \"\$@\""; } > "$tmp/chained"
{ old_hook gate "$gate" | sed -n 1,2p; echo "npm test || exit 1"; old_hook gate "$gate" | sed 1,2d; } > "$tmp/inserted"
printf '%s' "$(cat "$tmp/inserted")" > "$tmp/unterminated"
printf '%s' "$(old_hook gate "$gate")" > "$tmp/no-final-newline"
{ old_hook gate "$gate"; echo; } > "$tmp/blank-line-added"
for e in chained inserted unterminated no-final-newline blank-line-added; do
	cp "$tmp/$e" .husky/pre-push
	HOME="$tmp/home-without" "$script" >/dev/null
	cmp -s .husky/pre-push "$tmp/$e" || { echo "FAIL: rewrote a hook someone had edited ($e)"; exit 1; }
done
rm .husky/pre-push
# The first version of the script worded it differently and left $HOME unexpanded.
cat > .husky/pre-push <<'HOOK'
#!/usr/bin/env sh
# Personal review-loop gate (local, untracked). Delegates to the global gate;
# no-ops if the shared script is absent (e.g. on a teammate machine).
[ -x "$HOME/.git-hooks/review-gate.sh" ] && "$HOME/.git-hooks/review-gate.sh" "$@"
HOOK
HOME="$tmp/home-without" "$script" >/dev/null
HOME="$tmp/home-without" run_hook pre-push || { echo "FAIL: the first version's hook was not repaired"; exit 1; }
old_hook gate "$gate" > .husky/pre-push; cp .husky/pre-push "$tmp/tracked"
git add -f .husky/pre-push
HOME="$tmp/home-without" "$script" >/dev/null
cmp -s .husky/pre-push "$tmp/tracked" || { echo "FAIL: rewrote a tracked hook"; exit 1; }
# If git cannot say whether the hook is tracked, it is left alone.
echo corrupt > .git/index
HOME="$tmp/home-without" "$script" >/dev/null 2>"$tmp/warning" || true
cmp -s .husky/pre-push "$tmp/tracked" || { echo "FAIL: rewrote a hook when git could not read the index"; exit 1; }
grep -q "blocks every push" "$tmp/warning" || { echo "FAIL: left a broken hook without saying so"; exit 1; }
cd "$hr"

# --- idempotent: second run adds no duplicate exclude line, no change ---
before=$(md5 -q .husky/pre-push 2>/dev/null || md5sum .husky/pre-push)
"$script" >/dev/null
after=$(md5 -q .husky/pre-push 2>/dev/null || md5sum .husky/pre-push)
[ "$before" = "$after" ] || { echo "FAIL: not idempotent (hook changed)"; exit 1; }
[ "$(grep -cxF '.husky/pre-push' .git/info/exclude)" = "1" ] || { echo "FAIL: duplicate exclude line"; exit 1; }
# install_delegator treats both hooks identically, so both need the same checks —
# otherwise a regression in one is invisible while the other's checks stay green.
pr_before=$(md5 -q .husky/post-rewrite 2>/dev/null || md5sum .husky/post-rewrite)
"$script" >/dev/null
pr_after=$(md5 -q .husky/post-rewrite 2>/dev/null || md5sum .husky/post-rewrite)
[ "$pr_before" = "$pr_after" ] || { echo "FAIL: post-rewrite not idempotent"; exit 1; }
[ "$(grep -cxF '.husky/post-rewrite' .git/info/exclude)" = "1" ] || { echo "FAIL: duplicate post-rewrite exclude line"; exit 1; }

# --- non-husky repo → no-op ---
nr="$tmp/plain"; mkdir -p "$nr"; cd "$nr"
git init -q
"$script" >/dev/null
[ ! -e .husky/pre-push ] || { echo "FAIL: created a hook in a non-husky repo"; exit 1; }
[ ! -d .husky ] || { echo "FAIL: touched non-husky repo"; exit 1; }

# --- husky repo with a pre-existing custom hook → left untouched ---
er="$tmp/existing"; mkdir -p "$er/.husky"; cd "$er"
git init -q; git config core.hooksPath .husky/_; mkdir -p .husky/_
printf '#!/bin/sh\necho custom\n' > .husky/pre-push
printf '#!/bin/sh\necho custom-rewrite\n' > .husky/post-rewrite
"$script" 2>/dev/null || true
grep -q 'review-gate.sh' .husky/pre-push && { echo "FAIL: clobbered existing hook"; exit 1; }
grep -q custom .husky/pre-push || { echo "FAIL: lost existing hook content"; exit 1; }
# A team-owned post-rewrite must survive exactly as a team-owned pre-push does.
grep -q 'carry-review.sh' .husky/post-rewrite && { echo "FAIL: clobbered existing post-rewrite"; exit 1; }
grep -q custom-rewrite .husky/post-rewrite || { echo "FAIL: lost existing post-rewrite content"; exit 1; }

echo "ok"
