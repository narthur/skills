#!/usr/bin/env bash
# Self-check for template/experiment.sh. Builds a throwaway repo whose metric is
# the number in a file, then walks keep, noise-revert, guard-revert, re-profile
# hint, tampering, checks-adjusted, the report, and the state checks.
# Run both: bash test/test-experiment.sh
#           BASH_BIN=/bin/bash /bin/bash test/test-experiment.sh   (bash 3.2)
set -euo pipefail

src=$(cd "$(dirname "$0")/.." && pwd)/template/experiment.sh
bash_bin=${BASH_BIN:-bash}
repo=$(mktemp -d "${TMPDIR:-/tmp}/auto-research-test.XXXXXX")
cd "$repo"
fails=0
ok() { echo "ok   $1"; }
bad() { echo "FAIL $1"; fails=$((fails + 1)); }

git init --quiet -b main
git config user.email test@example.com
git config user.name test
git config core.hooksPath /dev/null  # skip global hooks
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1
d=.claude/skills/demo
mkdir -p "$d/scripts"
cp "$src" "$d/scripts/experiment.sh"
cat >"$d/scripts/measure.sh" <<'EOF'
echo "noise on stdout is ignored"
echo "score=$(cat score)"
echo "calls=$(cat calls)"
EOF
cat >"$d/auto-research.conf" <<'EOF'
NAME=demo
MAIN_METRIC=score
MAIN_DIRECTION=lower
RUNS=2
NOISE=1
GUARDS="calls:lower:0"
CHECK_CMD="test ! -f broken"
EOF
echo 10 >score
echo 5 >calls
git add -A && git commit --quiet -m init

ex() { "$bash_bin" "$d/scripts/experiment.sh" "$@"; }
experiment() { # $1 subject, then file=value pairs
  local subject=$1 kv
  shift
  for kv in "$@"; do echo "${kv#*=}" >"${kv%%=*}"; done
  git add -A && git commit --quiet -m "$subject"
}
code() { set +e; out=$(ex "$@" 2>&1); rc=$?; set -e; }

out=$(ex calibrate 3 2>/dev/null)
grep -q 'suggested: RUNS=1 NOISE=0' <<<"$out" && ok "calibrate: constant metric needs 1 run" || bad "calibrate: $out"

ex start >/dev/null
[ "$(git log -1 --format='%(trailers:key=Verdict,valueonly)')" = baseline ] && ok "start records baseline" || bad "start"

experiment "perf: score 10 to 8" score=8
code run
[ $rc -eq 0 ] && [ "$(cat score)" = 8 ] && ok "real gain kept" || bad "keep rc=$rc $out"

experiment "perf: score 8 to 7.5" score=7.5
code run
[ $rc -eq 1 ] && [ "$(cat score)" = 8 ] && ok "gain inside noise reverted" || bad "noise rc=$rc $out"

experiment "perf: score to 6 but more calls" score=6 calls=6
code run
[ $rc -eq 1 ] && grep -q 'guard calls regressed' <<<"$out" && [ "$(cat calls)" = 5 ] && ok "guard regression reverted" || bad "guard rc=$rc $out"

experiment "perf: tiny change" score=7.9
code run
[ $rc -eq 1 ] && grep -q 'HINT: re-profile' <<<"$out" && ok "3 failures in a row hint re-profile" || bad "hint rc=$rc $out"

experiment "perf: cheat" score=1
echo 'echo score=0; echo calls=0' >"$d/scripts/measure.sh"
git add -A && git commit --quiet --amend --no-edit
code run
[ $rc -eq 3 ] && ok "edited measure.sh refused" || bad "tamper rc=$rc $out"
git reset --quiet --hard HEAD~1

experiment "perf: score to 5, breaks a test" score=5 broken=1
code run
[ $rc -eq 4 ] && ok "failing check stops before measuring" || bad "checks rc=$rc $out"
git rm --quiet broken
git commit --quiet --amend --no-edit --trailer "Checks-adjusted: test mocked the old parser; output unchanged"
code run
[ $rc -eq 0 ] && ok "adjusted test, then kept" || bad "adjusted rc=$rc $out"

code run
[ $rc -eq 2 ] && ok "HEAD with a verdict is refused" || bad "rerun rc=$rc $out"

experiment "perf: hopeless" score=4 broken=1
code revert "broke checks: demo test"
[ $rc -eq 1 ] && [ ! -f broken ] && ok "revert REASON" || bad "revert rc=$rc $out"

out=$(ex report)
grep -q 'Checks adjusted, review these' <<<"$out" && grep -q 'score: 10 -> 5' <<<"$out" && ok "report flags adjusted, totals gain" || bad "report: $out"

n=$(ex history | wc -l | tr -d ' ')
[ "$n" = 7 ] && ok "history lists baseline + 6 experiments" || bad "history has $n rows"

tr_() { git log -1 --format="%(trailers:key=$1,valueonly,separator=%x3B)" "${2:-HEAD}"; }

code run
[ $rc -eq 2 ] && [ ! -f broken ] && ok "the revert commit is not a new experiment" || bad "run on revert rc=$rc $out"

git commit --quiet --allow-empty -m "perf: nothing"
code run
[ $rc -eq 2 ] && ok "empty experiment refused" || bad "empty rc=$rc $out"
git reset --quiet --hard HEAD~1

experiment "perf: one" score=4
experiment "perf: two" score=3
code run
[ $rc -eq 2 ] && ok "two commits since the last verdict refused" || bad "two commits rc=$rc $out"
git reset --quiet --hard HEAD~2

experiment "perf: needs a stray file" score=3
echo x >stray
code run
[ $rc -eq 2 ] && ok "untracked file refused" || bad "untracked rc=$rc $out"
rm stray

code run
[ $rc -eq 0 ] && [ "$(tr_ Verdict)" = kept ] && grep -q 'score=3' <<<"$(tr_ Metric)" && grep -q 'calls=5' <<<"$(tr_ Metric)" &&
  [ "$(tr_ Auto-Research)" = demo ] && ok "kept trailers recorded" || bad "kept trailers: $(git log -1 --format=%B)"

experiment "perf: small" score=2.5
code run
case "$(tr_ Verdict HEAD~1)" in "reverted (score gain 0.5 not past noise 1)") ok "reverted reason recorded" ;; *) bad "reason: $(tr_ Verdict HEAD~1)" ;; esac

experiment "perf: loosen noise" score=2
sed -i.bak 's/^NOISE=1$/NOISE=100/' "$d/auto-research.conf" && mv "$d/auto-research.conf.bak" "${TMPDIR:-/tmp}/conf.bak.$$"
git add -A && git commit --quiet --amend --no-edit
code run
[ $rc -eq 3 ] && ok "edited conf refused" || bad "conf tamper rc=$rc $out"
git reset --quiet --hard HEAD~1

experiment "perf: breaks measurement" score=x
code run
[ $rc -eq 5 ] && grep -q 'ignored measure.sh line' <<<"$out" && ok "missing metric is exit 5, odd line reported" || bad "missing rc=$rc $out"
code revert "measurement broke"
[ $rc -eq 1 ] && [ "$(cat score)" = 3 ] && ok "revert after exit 5" || bad "revert2 rc=$rc $out"

experiment "perf: malformed number" score=.
code run
[ $rc -eq 5 ] && ok "malformed number is exit 5" || bad "malformed rc=$rc $out"
code revert "malformed"

experiment "perf: inside noise" score=2.9
code run
git reset --quiet --hard HEAD~1   # as if the revert never ran
code run
r1=$rc o1=$out
experiment "perf: stacked" score=2
code run
[ $r1 -eq 2 ] && grep -q 'revert never happened' <<<"$o1" && [ $rc -eq 2 ] && ok "unfinished revert blocks the next run" || bad "unfinished revert r1=$r1 rc=$rc $o1 $out"
git reset --quiet --hard HEAD~1 && git revert --no-edit --quiet HEAD >/dev/null

sed -i.bak 's/^MAIN_DIRECTION=lower$/MAIN_DIRECTION=Lower/' "$d/auto-research.conf"
code history
[ $rc -eq 2 ] && grep -q 'MAIN_DIRECTION must be' <<<"$out" && ok "bad direction refused" || bad "direction rc=$rc $out"
mv "$d/auto-research.conf.bak" "$d/auto-research.conf"

git switch --quiet main
echo 1 >broken
code start
[ $rc -eq 4 ] && [ "$(git branch --show-current)" = main ] && ok "failed start leaves you on your branch" || bad "start fail rc=$rc branch=$(git branch --show-current)"
rm broken

echo "repo left at $repo"
[ $fails -eq 0 ] && echo "all passed" || { echo "$fails failed"; exit 1; }
