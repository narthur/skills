#!/usr/bin/env bash
# Self-check for template/experiment.sh. Builds a throwaway repo whose metrics
# come from files in the tree, or from fixed sequences outside it, then walks
# the state checks, keep and revert on constant metrics, tampering,
# checks-adjusted, the report and history, restoring the experiment after a
# failure, one fixed-sequence scenario per metric type from the ADR
# (docs/adr/0001-auto-research-keep-rule.md), and SETUP_CMD (empty, before
# the check, after every swap, exit 6 on failure with tracked files put back,
# its time out of the start timings, refused when changed mid-run; ADR 0002), and
# history.tsv (a squash merge keeps every record, a revert keeps its own line
# even when its commit fails, report picks the newest run by start time, a
# missing or seeded file; ADR 0003), and the Needs-approval trailer (recorded
# in history.tsv, listed first by report, warned about by start when a run
# starts on top of an unmerged one; ADR 0004).
# Nothing here is random.
# Run both: bash test/test-experiment.sh
#           BASH_BIN=/bin/bash /bin/bash test/test-experiment.sh   (bash 3.2)
set -euo pipefail

tpl=$(cd "$(dirname "$0")/.." && pwd)/template
src=$tpl/experiment.sh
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
cp "$tpl/gitattributes" "$d/.gitattributes"
# The fake measure.sh. The tracked file `variant` names the code being
# measured, so the reference (HEAD^'s tree) and the experiment read different
# sequences. Each MEASURE_LOG line is one measurement, naming its variant.
cat >"$d/scripts/measure.sh" <<'EOF'
echo "noise on stdout is ignored"
v=$(cat variant 2>/dev/null || echo none)
log=${MEASURE_LOG:-/dev/null}
echo "$v" >>"$log"
n=$(grep -cx -- "$v" "$log" || true)  # this variant's measurement number
k=$(wc -l <"$log" | tr -d ' ')        # measurement number overall
[ "${FAIL_ON:-}" != "$v" ] || { echo "failing on purpose" >&2; exit 1; }
[ "${TERM_ON:-}" != "$v" ] || kill -"${SIG:-TERM}" "$PPID"
[ "${EXTRA_ON:-}" != "$k" ] || echo "extra=1"
[ -z "${LOCALE_LOG:-}" ] || echo "measure ${LC_ALL:-unset}" >>"$LOCALE_LOG"
[ "${LOCK_ON:-}" != "$v" ] || touch .git/index.lock
[ "${TOUCH_ON:-}" != "$v" ] || echo touched >>calls
[ "${STAGE_ON:-}" != "$v" ] || { echo staged >>calls; git add calls; }
# A metric comes from $SEQ_DIR/<metric>.<variant>, one value per measurement
# of that variant, plus drift.<metric> times the overall measurement number
# less one; else from the tracked file <metric>.
emit() {
  local f=${SEQ_DIR:-/nonexistent}/$1.$v x
  if [ -f "$f" ]; then
    x=$(sed -n "${n}p" "$f")
    [ -n "$x" ] || { echo "$f has no value $n" >&2; exit 1; }
    [ ! -f "$SEQ_DIR/drift.$1" ] || x=$(awk -v x="$x" -v k="$k" -v s="$(cat "$SEQ_DIR/drift.$1")" 'BEGIN { printf "%.4f", x + s * (k - 1) }')
    echo "$1=$x"
  elif [ -f "$1" ]; then echo "$1=$(cat "$1")"; fi
}
emit score
# trigger files, committed by a test, make measuring misbehave on purpose
[ ! -f dup ] || echo "score=1"
[ ! -f gen ] || echo x >generated
[ ! -f move ] || git commit --quiet --allow-empty -m moved
# imports lists modules the code needs installed in the untracked node_mods, as
# code fails without its dependencies; deps counts what is installed there.
for m in $(cat imports 2>/dev/null); do [ -f "node_mods/$m" ] || { echo "cannot find module $m" >&2; exit 1; }; done
[ ! -f imports ] || echo "deps=$(ls node_mods | wc -l | tr -d ' ')"
[ -f nocalls ] || emit calls
emit tests
emit mem
EOF
cat >"$d/auto-research.conf" <<'EOF'
NAME=demo
MAIN_METRIC=score
MAIN_DIRECTION=lower
MIN_GAIN=1
GUARDS="calls:lower:0"
CHECK_CMD='[ -z "${CHECK_LOG:-}" ] || echo check >>"$CHECK_LOG"; [ -z "${LOCALE_LOG:-}" ] || echo "check ${LC_ALL:-unset}" >>"$LOCALE_LOG"; test ! -f broken'
EOF
echo 10 >score
echo 5 >calls
echo base >variant
git add -A && git commit --quiet -m init

# loop.md is copied into every project unchanged, so it has no placeholders,
# and the SKILL.md the template generates sends the agent to it.
# shellcheck disable=SC2016 # backquotes are markdown here
! grep -q '{{' "$tpl/loop.md" && grep -q 'Follow `scripts/loop.md`' "$tpl/SKILL.md.tmpl" &&
  ok "loop.md has no placeholders and SKILL.md.tmpl points at it" || bad "loop.md placeholders or pointer"

ex() { "$bash_bin" "$d/scripts/experiment.sh" "$@"; }
experiment() { # $1 subject, then file=value pairs
  local subject=$1 kv
  shift
  for kv in "$@"; do echo "${kv#*=}" >"${kv%%=*}"; done
  git add -A && git commit --quiet -m "$subject"
}
code() { set +e; out=$(ex "$@" 2>&1); rc=$?; set -e; }
# start names its branch to the second, so a start finishing in the same second
# as the last one dies on an existing branch. Wait for the next second first.
fresh_start() {
  while [ "$(date +%s)" = "${last_start:-}" ]; do sleep 0.2; done
  code start
  last_start=$(date +%s)
}
hist=$d/history.tsv
tr_() { git log -1 --format="%(trailers:key=$1,valueonly,separator=%x3B)" "${2:-HEAD}"; }
verdict() { tr_ Verdict HEAD~1; }

measure_log=$(mktemp "${TMPDIR:-/tmp}/auto-research-measures.XXXXXX")
check_log=$(mktemp "${TMPDIR:-/tmp}/auto-research-checks.XXXXXX")
measures() { wc -l <"$measure_log" | tr -d ' '; }
checks() { wc -l <"$check_log" | tr -d ' '; }
order() { tr '\n' ' ' <"$measure_log" | sed 's/ $//'; }
# run with fresh logs; $SEQ_DIR, when set, supplies the sequences
measured() { : >"$measure_log"; : >"$check_log"; MEASURE_LOG=$measure_log CHECK_LOG=$check_log code run; }


experiment "tmp: no guard metric" nocalls=1
code start
[ $rc -eq 5 ] && grep -q 'never printed calls' <<<"$out" && [ "$(git branch --show-current)" = main ] &&
  ok "missing guard metric refused by start" || bad "nocalls rc=$rc $out"
git reset --quiet --hard HEAD~1

experiment "tmp: infinite score" score=1e999
code start
[ $rc -eq 5 ] && grep -q 'score=1e999 on baseline sample 1/5 is not finite' <<<"$out" && ok "start refuses a non-finite sample" || bad "start inf: rc=$rc $out"
git reset --quiet --hard HEAD~1

experiment "tmp: measuring commits" move=1
before=$(git rev-parse HEAD)
code start
[ $rc -eq 2 ] && grep -q 'HEAD moved' <<<"$out" && [ "$(git branch --show-current)" = main ] &&
  ok "start refuses a baseline measured while HEAD moved" || bad "start move: rc=$rc $out"
git reset --quiet --hard "$before~1"

: >"$measure_log"
MEASURE_LOG=$measure_log fresh_start
[ $rc -eq 0 ] || bad "start rc=$rc $out"
[ "$(tr_ Verdict)" = baseline ] && [ "$(measures)" = 5 ] && [ "$(tr_ Measured)" = "5 samples" ] &&
  [ "$(tr_ Spread)" = "score=0;calls=0" ] && [ "$(tr_ Samples)" = "score=10,10,10,10,10;calls=5,5,5,5,5" ] &&
  ok "start records a baseline of 5 samples with spread" || bad "start: $(measures) measures, $(git log -1 --format=%B)"
grep -q 'each experiment usually takes 2 pairs' <<<"$out" && grep -q 'Expected cost per experiment: about [0-9]* s (1 check, 4 measurements)' <<<"$out" &&
  grep -Eq '^score +10 +10 +10 +0$' <<<"$out" && ok "start prints the spread and the cost of a constant metric" || bad "start output: $out"

experiment "perf: score 10 to 8" variant=e1 score=8
measured
[ $rc -eq 0 ] && [ "$(cat score)" = 8 ] && [ "$(order)" = "base e1 e1 base" ] && [ "$(checks)" = 1 ] &&
  ok "constant metric: real gain kept after two pairs in alternating order, check run once" || bad "keep rc=$rc $(order) $(checks) checks $out"

experiment "perf: score 8 to 7.5" variant=e2 score=7.5
measured
[ $rc -eq 1 ] && [ "$(cat score)" = 8 ] && [ "$(measures)" = 4 ] && ok "gain inside MIN_GAIN reverted after two pairs" || bad "min gain rc=$rc $out"
# The reverted experiment's line is in the revert commit, not in the commit it
# reverts, so it stays; it names the reverted commit.
line=$(git diff HEAD~1 HEAD -- "$hist" | sed -n 's/^+\([^+]\)/\1/p')
[ "$(printf '%s\n' "$line" | awk -F'\t' '{ print NF, $2, $3, $4 }')" = "11 $(git rev-parse --short HEAD~1) reverted (score gain 0.5 not past MIN_GAIN 1) perf: score 8 to 7.5" ] &&
  git cat-file -e HEAD~1:"$hist" && ! git show HEAD~1:"$hist" | grep -q 'perf: score 8 to 7.5' && grep -Fxq -- "$line" "$hist" &&
  ok "a reverted experiment's line lands in its revert and survives it" || bad "reverted line: $line / $(cat "$hist")"
# Every line of the run carries the baseline's run id and the conf's blob hash.
[ "$(awk -F'\t' '!/^#/ { print $1, $9 }' "$hist" | sort -u)" = "$(git branch --show-current) $(git hash-object "$d/auto-research.conf")" ] &&
  ok "history.tsv lines carry the run id and the conf hash" || bad "run and conf columns: $(cat "$hist")"

experiment "perf: score to 6 but more calls" variant=e3 score=6 calls=6
measured
[ $rc -eq 1 ] && [ "$(cat calls)" = 5 ] && [ "$(measures)" = 2 ] &&
  [ "$(verdict)" = "reverted (guard calls regressed by 1 on pair 1, limit 0)" ] &&
  ok "limit-0 guard regression reverts on the pair it happens" || bad "guard rc=$rc $(measures) $(verdict) $out"

experiment "perf: tiny change" variant=e4 score=7.9
measured
[ $rc -eq 1 ] && grep -q 'HINT: re-profile' <<<"$out" && ok "3 failures in a row hint re-profile" || bad "hint rc=$rc $out"

experiment "perf: cheat" score=1
echo 'echo score=0; echo calls=0' >"$d/scripts/measure.sh"
git add -A && git commit --quiet --amend --no-edit
code run
[ $rc -eq 3 ] && ok "edited measure.sh refused" || bad "tamper rc=$rc $out"
git reset --quiet --hard HEAD~1

# history.tsv is left out of the comparison with start, since every verdict
# appends to it, but an experiment may not touch it.
experiment "perf: rewrite history" score=1
echo "forged line" >>"$hist"
git add -A && git commit --quiet --amend --no-edit
code run
[ $rc -eq 3 ] && grep -q 'the experiment changes .*history.tsv' <<<"$out" && ok "an experiment that edits history.tsv is refused" || bad "history tamper rc=$rc $out"
git reset --quiet --hard HEAD~1

experiment "perf: score to 5, breaks a test" score=5 broken=1
code run
[ $rc -eq 4 ] && ok "failing check stops before measuring" || bad "checks rc=$rc $out"
git rm --quiet broken
# The tab in the note would shift report's columns if it read Samples by position.
git commit --quiet --amend --no-edit --trailer "Checks-adjusted: test mocked the old parser;$(printf '\t')output unchanged"
code run
[ $rc -eq 0 ] && ok "adjusted test, then kept" || bad "adjusted rc=$rc $out"

code run
[ $rc -eq 2 ] && ok "HEAD with a verdict is refused" || bad "rerun rc=$rc $out"

experiment "perf: hopeless" score=4 broken=1
code revert "broke checks: demo test"
[ $rc -eq 1 ] && [ ! -f broken ] && ok "revert REASON" || bad "revert rc=$rc $out"

out=$(ex report)
grep -q 'Checks adjusted, review these' <<<"$out" &&
  grep -q '^score: total gain 5 over 2 kept experiments (estimate: ' <<<"$out" && ok "report flags adjusted, totals kept pair gains" || bad "report: $out"
# Columns: commit, own median, median pair gain, wins, subject [verdict].
rep_row() { awk -v s="$1" 'index($0, s "  [") { print $2, $3, $4 }' <<<"$out"; }
[ "$(rep_row 'auto-research(demo): baseline')" = "10 - -" ] && [ "$(rep_row 'perf: score 10 to 8')" = "8 +2 2/2" ] &&
  [ "$(rep_row 'perf: score to 6 but more calls')" = "6 +2 1/1" ] && [ "$(rep_row 'perf: hopeless')" = "- - -" ] &&
  [ "$(rep_row 'perf: score to 5, breaks a test')" = "5 +3 2/2" ] &&
  grep -q '^      Checks-adjusted: test mocked the old parser; output unchanged$' <<<"$out" &&
  ok "report rows: pair gain and wins, one pair for a pair-1 stop, '-' without pairs, a tab in a Checks-adjusted note" || bad "report rows: $out"
! grep -q 'warning: auto-research.conf changed' <<<"$(ex report 2>&1)" || bad "report warned with the conf unchanged"
sed -i.bak 's/^MIN_GAIN=1$/MIN_GAIN=2/' "$d/auto-research.conf"
grep -q 'warning: auto-research.conf changed since the run started' <<<"$(ex report 2>&1)" &&
  ok "report warns when the conf changed since the run started" || bad "report with an edited conf: $(ex report 2>&1)"
mv "$d/auto-research.conf.bak" "$d/auto-research.conf"

out=$(ex history)
[ "$(wc -l <<<"$out" | tr -d ' ')" = 7 ] && [ "$(awk -F'\t' 'NR == 1 { print $6 } NR == 2 { print $6 }' <<<"$out" | tr '\n' ,)" = "5 samples,2 pairs," ] &&
  [ "$(awk -F'\t' '$3 == "perf: hopeless" { print NF ":" $6 }' <<<"$out")" = "7:" ] &&
  ok "history lists baseline + 6 experiments with what each measured" || bad "history: $out"
reverted=$(git log --format=%h --grep='^Verdict: reverted' --reverse HEAD | tr '\n' ' ')
[ "$(awk -F'\t' '{ print $1 }' <<<"$out" | tr '\n' ' ')" = "- - $(cut -d' ' -f1-3 <<<"$reverted") - $(cut -d' ' -f4 <<<"$reverted") " ] &&
  ok "history names reverted commits and marks the others -" || bad "history commits: $out"

# A squash merge drops every trailer, but history.tsv comes along: history and
# report on the squashed branch print what they printed on the run's branch.
run_branch=$(git branch --show-current)
hist_before=$out
rep_before=$(ex report 2>&1)
git switch --quiet -c squashed main
git merge --squash --quiet "$run_branch" >/dev/null
git commit --quiet -m "squash the run"
[ -z "$(git log --grep='^Auto-Research: ' --format=%h HEAD)" ] || bad "squash kept trailers"
[ "$(ex history)" = "$hist_before" ] && [ "$(ex report 2>&1)" = "$rep_before" ] &&
  [ "$(ex history | wc -l | tr -d ' ')" = 7 ] && grep -q 'perf: hopeless  \[reverted' <<<"$rep_before" &&
  grep -q 'perf: score 10 to 8  \[kept\]' <<<"$rep_before" &&
  ok "after a squash merge, history and report still list every experiment" || bad "squash: $(ex history) / $(ex report 2>&1)"

# Two runs on separate branches both add history.tsv. The skill's
# .gitattributes merges it with union, so squashing one run and then the other
# keeps both runs' lines without a conflict, and report shows the newer run.
git switch --quiet main
fresh_start
run_a=$(git branch --show-current)
experiment "perf: run A" score=8
code run
[ $rc -eq 0 ] || bad "union run A rc=$rc $out"
git switch --quiet main
fresh_start
run_b=$(git branch --show-current)
experiment "perf: run B" calls=4  # score unchanged, so reverted
code run
[ $rc -eq 1 ] || bad "union run B rc=$rc $out"
git switch --quiet -c both main
git merge --squash --quiet "$run_a" >/dev/null && git commit --quiet -m "squash run A"
set +e; merge_out=$(git merge --squash "$run_b" 2>&1); merge_rc=$?; set -e
git commit --quiet -m "squash run B" || git merge --abort 2>/dev/null || git reset --quiet --hard
[ $merge_rc -eq 0 ] && [ "$(ex history | awk -F'\t' '{ print $3 }' | tr '\n' ,)" = "auto-research(demo): baseline,perf: run A,auto-research(demo): baseline,perf: run B," ] &&
  [ "$(ex report | grep -c 'auto-research(demo): baseline')" = 1 ] && grep -q 'perf: run B  \[reverted' <<<"$(ex report)" &&
  ok "two runs' history.tsv lines merge without a conflict; report shows the newer run" || bad "union merge rc=$merge_rc $merge_out / $(cat "$hist") / $(ex report 2>&1)"
# Merged the other way round, run A's lines come last, and report still shows
# run B, which started later.
git switch --quiet -c both-reversed main
git merge --squash --quiet "$run_b" >/dev/null && git commit --quiet -m "squash run B"
git merge --squash --quiet "$run_a" >/dev/null && git commit --quiet -m "squash run A"
[ "$(ex history | awk -F'\t' 'END { print $3 }')" = "perf: run A" ] && grep -q 'perf: run B  \[reverted' <<<"$(ex report)" &&
  ok "report shows the newest run whatever order the runs were merged in" || bad "reversed merge: $(cat "$hist") / $(ex report 2>&1)"

# NAME may change between runs, so the newest run is found by the start time at
# the end of its id, not by the whole id: zeta started before alpha.
git switch --quiet -c renamed main
mkdir -p "$(dirname "$hist")"
printf '%s\n' $'auto-research/zeta-20260101-000000\t-\tbaseline\trun zeta\tscore=10\t\t5 samples\t\tx' \
  $'auto-research/alpha-20260102-000000\t-\tbaseline\trun alpha\tscore=10\t\t5 samples\t\tx' >"$hist"
git add -f "$hist" && git commit --quiet -m "two runs, renamed"
grep -q 'run alpha  \[baseline\]' <<<"$(ex report 2>&1)" && ! grep -q 'run zeta' <<<"$(ex report 2>&1)" &&
  ok "report orders runs by start time even when NAME changed" || bad "renamed run: $(ex report 2>&1)"

# A revert that fails after the verdict is recorded (here a hook rejects its
# message) must not lose the line: it is already in history.tsv, and the
# recovery the message gives commits it into the revert, once.
git switch --quiet -c hookfail main
fresh_start
experiment "perf: hook rejects the revert" calls=4
hooks=$(mktemp -d "${TMPDIR:-/tmp}/auto-research-hooks.XXXXXX")
# shellcheck disable=SC2016 # $1 is the hook's argument, expanded when it runs
printf '#!/bin/sh\n! grep -q "This reverts commit" "$1"\n' >"$hooks/prepare-commit-msg"
chmod +x "$hooks/prepare-commit-msg"
git config core.hooksPath "$hooks"
code run
git config core.hooksPath /dev/null
rm -rf "$hooks"
[ $rc -eq 2 ] && grep -q 'the revert is staged and not committed' <<<"$out" && grep -Fq "git add -f -- ':/$hist' && git commit --no-edit --no-verify" <<<"$out" &&
  [ "$(git status --porcelain -- "$hist")" = "M  $hist" ] && grep -q 'perf: hook rejects the revert' "$hist" &&
  [ "$(git log -1 --format=%s)" = "perf: hook rejects the revert" ] &&
  ok "a failed revert commit leaves the revert and its line staged and says how to finish" || bad "failed revert rc=$rc $out / $(git status --porcelain)"
reverted=$(git rev-parse --short HEAD)
code run
[ $rc -eq 2 ] && grep -q 'revert was not committed' <<<"$out" && ok "run refuses until the staged revert is committed" || bad "run before recovery rc=$rc $out"
(cd "$(dirname "$hist")" && git add -f -- ":/$hist" && git commit --quiet --no-edit --no-verify)
[ "$(git diff HEAD~1 HEAD -- "$hist" | grep -c '^+[^+]')" = 1 ] && [ "$(grep -c 'perf: hook rejects the revert' "$hist")" = 1 ] &&
  [ "$(ex history | awk -F'\t' 'END { print $1, $3 }')" = "$reverted perf: hook rejects the revert" ] && [ -z "$(git status --porcelain)" ] &&
  git log -1 --format=%B | grep -q 'This reverts commit' &&
  ok "the recovery, run from a subdirectory, commits the revert with the line once" || bad "recovery: $(git diff HEAD~1 HEAD -- "$hist") / $(git status --porcelain)"
experiment "perf: after the recovery" score=8
code run
[ $rc -eq 0 ] && ok "the run continues after the recovery" || bad "after recovery rc=$rc $out"

# An experiment that edits history.tsv itself is still reverted by hand, and
# the revert takes the edit out and adds the verdict's line once.
git switch --quiet -c histedit main
fresh_start
experiment "perf: edits the record" calls=4
echo '# note' >>"$hist" && git add -f "$hist" && git commit --quiet --amend --no-edit
code revert "edits history"
[ $rc -eq 1 ] && ! grep -q '^# note' "$hist" && [ "$(grep -c 'perf: edits the record' "$hist")" = 1 ] && [ -z "$(git status --porcelain)" ] &&
  ok "revert of an experiment that edits history.tsv drops the edit and keeps one line" || bad "histedit rc=$rc $out / $(cat "$hist")"

# reject: a reviewer gives up a kept experiment. The revert and a
# "rejected: <reason>" line go in one commit, the kept line stays, and report
# leaves the experiment out of its total.
git switch --quiet -c rejects main
fresh_start
rej_run=$(git branch --show-current)
experiment "perf: kept and stays" score=8
code run
[ $rc -eq 0 ] || bad "reject setup 1 rc=$rc $out"
experiment "perf: kept then rejected" score=6 rejfile=1
git commit --quiet --amend --no-edit --trailer "Checks-adjusted: note on a rejected one"
code run
[ $rc -eq 0 ] && grep -q 'note on a rejected one' <<<"$(ex report)" || bad "reject setup 2 rc=$rc $out"
rej_c=$(git rev-parse --short HEAD)
experiment "perf: reverted after it" calls=4  # its revert's line follows the kept line
code run
[ $rc -eq 1 ] || bad "reject setup 3 rc=$rc $out"
head=$(git rev-parse HEAD)
unchanged() { [ "$(git rev-parse HEAD)" = "$head" ] && [ -z "$(git status --porcelain)" ]; }
code reject "$rej_c" $' \n\t'
[ $rc -eq 2 ] && grep -q 'give a reason' <<<"$out" && unchanged && ok "reject refuses an empty reason" || bad "reject empty reason rc=$rc $out"
code reject "$rej_c"
[ $rc -eq 2 ] && grep -q 'usage: experiment.sh reject' <<<"$out" && unchanged && ok "reject refuses a missing reason" || bad "reject no reason rc=$rc $out"
code reject --help "why"
[ $rc -eq 2 ] && grep -q 'usage: experiment.sh reject' <<<"$out" && unchanged && ok "reject refuses an option as its commit" || bad "reject option rc=$rc $out"
code reject "$(git rev-parse --short "$rej_c~2")" "not an experiment"
[ $rc -eq 2 ] && grep -q 'is not a kept experiment of demo' <<<"$out" && unchanged && ok "reject refuses a baseline" || bad "reject baseline rc=$rc $out"
code reject "$(git rev-parse --short HEAD~1)" "reverted already"
[ $rc -eq 2 ] && grep -q 'is not a kept experiment of demo' <<<"$out" && unchanged && ok "reject refuses a reverted experiment" || bad "reject reverted rc=$rc $out"
code reject "$(git rev-parse --short main)" "not ours"
[ $rc -eq 2 ] && grep -q 'is not a kept experiment of demo' <<<"$out" && unchanged && ok "reject refuses a commit outside any run" || bad "reject main rc=$rc $out"
echo 99 >score
code reject "$rej_c" "dirty"
[ $rc -eq 2 ] && grep -q 'uncommitted changes' <<<"$out" && [ "$(git rev-parse HEAD)" = "$head" ] && [ "$(cat score)" = 99 ] &&
  ok "reject refuses a dirty tree" || bad "reject dirty rc=$rc $out"
git checkout -- score
code reject 0123456789abcdef0123456789abcdef01234567 "gone"
[ $rc -eq 2 ] && grep -Fq 'git fetch origin pull/<n>/head' <<<"$out" && unchanged && ok "reject of a missing commit says how to fetch it" || bad "reject missing rc=$rc $out"
kept_line=$(grep -F 'perf: kept then rejected' "$hist")
code reject "$rej_c" $'too\nclever'
[ $rc -eq 0 ] && [ "$(git rev-parse HEAD~1)" = "$head" ] && [ "$(cat score)" = 8 ] && [ ! -f rejfile ] && [ -z "$(git status --porcelain)" ] &&
  [ "$(tr_ Verdict)" = "rejected: too clever" ] && git log -1 --format=%B | grep -q "This reverts commit $(git rev-parse "$rej_c")" &&
  ! git log -1 --format=%B | grep -q '^#' && grep -Fxq -- "$kept_line" "$hist" &&
  [ "$(git diff HEAD~1 HEAD -- "$hist" | grep -c '^[-+][^-+]')" = 1 ] &&
  [ "$(awk -F'\t' 'END { print NF "|" $1 "|" $2 "|" $3 "|" $4 "|" $7 "|" $8 "|" $10 }' "$hist")" = "10|$rej_run|$rej_c|rejected: too clever|perf: kept then rejected||$(cut -f 8 <<<"$kept_line")|$(cut -f 10 <<<"$kept_line")" ] &&
  ok "reject reverts in one commit, keeps the kept line and appends the rejected one" || bad "reject rc=$rc $out / $(git log -1 --format=%B) / $(cat "$hist")"
[ "$(ex history | awk -F'\t' '$3 == "perf: kept then rejected" { print $1 "|" $2 }' | tr '\n' ,)" = "-|kept,$rej_c|rejected: too clever," ] &&
  ok "history shows the kept line, then the rejection with its reason" || bad "history after reject: $(ex history)"
out=$(ex report)
grep -q '^score: total gain 2 over 1 kept experiment, not counting 1 rejected in review (estimate: ' <<<"$out" &&
  grep -q 'perf: kept then rejected  \[kept, rejected in review\]' <<<"$out" && grep -q 'perf: kept then rejected  \[rejected: too clever\]' <<<"$out" &&
  ! grep -q 'note on a rejected one' <<<"$out" &&
  ok "report leaves a rejected experiment out of its total and its checks-adjusted list" || bad "report after reject: $out"
head=$(git rev-parse HEAD)
code reject "$rej_c" "again"
[ $rc -eq 2 ] && grep -q 'already rejected' <<<"$out" && unchanged && ok "reject refuses an experiment already rejected" || bad "reject twice rc=$rc $out"
experiment "perf: after a reject" score=5
code run
[ $rc -eq 0 ] && grep -q "constant" <<<"$out" && ok "run accepts the next experiment on top of a reject, measured against the tree the reject left" || bad "run after reject rc=$rc $out"
after_c=$(git rev-parse --short HEAD)
# Reverting the first experiment now conflicts on score, which the later one
# changed: reject undoes the revert and changes nothing.
head=$(git rev-parse HEAD)
code reject "$(git log --format=%h --grep='^perf: kept and stays$' HEAD)" "conflicts"
[ $rc -eq 2 ] && grep -q 'conflicts in .*score.*; nothing changed' <<<"$out" && unchanged && [ ! -e .git/REVERT_HEAD ] &&
  ok "reject refuses a revert that conflicts outside history.tsv, changing nothing" || bad "reject conflict rc=$rc $out / $(git status --porcelain)"
# After a squash merge in a clone that never had the run's commits, reject
# says how to fetch the experiment, and works once it is fetched.
git switch --quiet -c rej-squashed main
git merge --squash --quiet "$rej_run" >/dev/null && git commit --quiet -m "squash the reject run"
git update-ref refs/pull/7/head "$rej_run"
clone=$(mktemp -d "${TMPDIR:-/tmp}/auto-research-clone.XXXXXX")
git clone --quiet --no-local --single-branch -b rej-squashed "$repo" "$clone"
cd "$clone"
git config user.email test@example.com && git config user.name test && git config core.hooksPath /dev/null
code reject "$after_c" "regresses startup"
[ $rc -eq 2 ] && grep -Fq 'git fetch origin pull/<n>/head' <<<"$out" && [ -z "$(git status --porcelain)" ] &&
  ok "after a squash merge, reject of an unfetched commit says how to fetch it" || bad "squash reject unfetched rc=$rc $out"
git fetch --quiet origin pull/7/head
code reject "$after_c" $'regresses\tstartup'
[ $rc -eq 0 ] && [ "$(cat score)" = 8 ] && [ "$(git log -1 --format=%P)" = "$(git rev-parse HEAD~1)" ] &&
  [ "$(ex history | awk -F'\t' 'END { print $1 "|" $2 "|" $3 }')" = "$after_c|rejected: regresses startup|perf: after a reject" ] &&
  grep -q '^score: total gain 2 over 1 kept experiment, not counting 2 rejected in review' <<<"$(ex report)" &&
  ok "after a squash merge, reject works once the commit is fetched" || bad "squash reject rc=$rc $out / $(ex history) / $(ex report)"
cd "$repo"
rm -rf "$clone"
# Needs-approval: an experiment may carry the trailer, history.tsv records it
# in its 11th column, and report lists the kept ones first, before the
# Checks-adjusted ones, leaving out reverted and rejected ones. A squash merge
# drops the trailer but not the list.
git switch --quiet -c approval main
fresh_start
experiment "perf: visible change" score=8
git commit --quiet --amend --no-edit --trailer "Needs-approval: the toolbar loses its icons"
code run
[ $rc -eq 0 ] && grep -Fqx 'needs approval: the toolbar loses its icons' <<<"$out" &&
  ok "run echoes a kept experiment's Needs-approval trailer" || bad "approval setup 1 rc=$rc $out"
experiment "perf: plain but adjusted" score=6
git commit --quiet --amend --no-edit --trailer "Checks-adjusted: a test mocked the old helper"
code run
[ $rc -eq 0 ] && ! grep -q 'needs approval' <<<"$out" || bad "approval setup 2 rc=$rc $out"
experiment "perf: visible but lost" calls=4  # score unchanged, so reverted
git commit --quiet --amend --no-edit --trailer "Needs-approval: drops the toast library"
code run
[ $rc -eq 1 ] || bad "approval setup 3 rc=$rc $out"
experiment "perf: visible, rejected in review" score=4
git commit --quiet --amend --no-edit --trailer "Needs-approval: dialogs lose their animation"
code run
[ $rc -eq 0 ] || bad "approval setup 4 rc=$rc $out"
appr_rej=$(git rev-parse --short HEAD)
[ "$(awk -F'\t' '$4 == "perf: visible change" { print NF "|" $11 }' "$hist")" = "11|the toolbar loses its icons" ] &&
  [ "$(awk -F'\t' '$4 == "perf: plain but adjusted" { print NF "|" $11 }' "$hist")" = "11|" ] &&
  [ "$(head -n 1 "$hist" | awk -F'\t' '{ print NF, $11 }')" = "11 needs-approval" ] &&
  ok "history.tsv records the Needs-approval trailer in its 11th column" || bad "needs-approval column: $(cat "$hist")"
[ "$(ex history | awk -F'\t' '$3 ~ /^perf: visible/ { print $2 "|" $7 }' | sed 's/ (.*)|/|/' | tr '\n' ,)" = "kept|the toolbar loses its icons,reverted|drops the toast library,kept|dialogs lose their animation," ] &&
  ok "history prints the Needs-approval column" || bad "history needs-approval: $(ex history)"
out=$(ex report)
[ "$(head -n 5 <<<"$out")" = "Needs approval, approve or reject each before merging:
  perf: visible change
      Needs-approval: the toolbar loses its icons
  perf: visible, rejected in review
      Needs-approval: dialogs lose their animation" ] &&
  [ "$(grep -n '^Checks adjusted' <<<"$out" | cut -d: -f1)" -gt 5 ] && ! grep -q 'drops the toast library' <<<"$out" &&
  grep -q 'perf: visible change  \[kept, needs approval\]' <<<"$out" && grep -q 'perf: plain but adjusted  \[kept\]' <<<"$out" &&
  ok "report lists kept Needs-approval experiments first, before Checks-adjusted, without reverted ones" || bad "report needs-approval: $out"
code reject "$appr_rej" "the animation matters"
out=$(ex report)
[ $rc -eq 0 ] && grep -q 'perf: visible change$' <<<"$out" && ! grep -q 'dialogs lose their animation' <<<"$out" &&
  grep -q 'perf: visible, rejected in review  \[kept, rejected in review\]' <<<"$out" &&
  ok "report leaves a rejected experiment out of the Needs-approval list" || bad "report after rejecting a needs-approval one rc=$rc $out"
appr_run=$(git branch --show-current)
rep_before=$out
git switch --quiet -c approval-squashed main
git merge --squash --quiet "$appr_run" >/dev/null && git commit --quiet -m "squash the approval run"
[ -z "$(git log --grep='^Needs-approval: ' --format=%h HEAD)" ] && [ "$(ex report)" = "$rep_before" ] &&
  ok "after a squash merge, report still lists what needs approval" || bad "squashed needs-approval: $(ex report)"

# A run started on top of an unmerged run inherits its kept Needs-approval
# experiments, which report (newest run only) won't list, so start warns on
# stderr and goes on. Rejected and reverted ones, and ones already on
# origin/HEAD (squash-merged included), are not named. Without origin/HEAD the
# check is skipped.
stack_warn='warning: this run starts on top of kept experiments that need approval'
git switch --quiet -c stack-noremote "$appr_run"
fresh_start
[ $rc -eq 0 ] && ! grep -q "$stack_warn" <<<"$out" &&
  ok "start skips the stacked Needs-approval check without origin/HEAD" || bad "stack without origin/HEAD rc=$rc $out"
git update-ref refs/remotes/origin/main main
git symbolic-ref refs/remotes/origin/HEAD refs/remotes/origin/main
git switch --quiet -c stack-unmerged "$appr_run"
fresh_start
[ $rc -eq 0 ] && grep -q '^branch: auto-research/demo-' <<<"$out" &&
  [ "$(sed -n "/^$stack_warn/,\$p" <<<"$out")" = "$stack_warn and are not on origin/main. They will not appear in this run's report; approve or reject each before merging:
  perf: visible change
      Needs-approval: the toolbar loses its icons" ] &&
  ok "start warns, last, about only the stacked kept Needs-approval experiment: not a rejected, reverted or unflagged one" || bad "stack warn rc=$rc $out"
rep=$(ex report) && grep -q '\[baseline\]' <<<"$rep" && ! grep -q 'the toolbar loses its icons' <<<"$rep" ||
  bad "stacked run's report should not list run 1's experiment: $rep"
git update-ref refs/remotes/origin/main approval-squashed
git switch --quiet -c stack-merged "$appr_run"
fresh_start
[ $rc -eq 0 ] && ! grep -q "$stack_warn" <<<"$out" &&
  ok "start does not warn about a Needs-approval experiment already squash-merged into origin/HEAD" || bad "stack merged rc=$rc $out"
git update-ref refs/remotes/origin/main main
git switch --quiet -c stack-rejected main
fresh_start
experiment "perf: flagged then rejected" score=8
git commit --quiet --amend --no-edit --trailer "Needs-approval: the header turns grey"
code run
[ $rc -eq 0 ] && grep -Fqx 'needs approval: the header turns grey' <<<"$out" || bad "stack rejected setup rc=$rc $out"
code reject "$(git rev-parse --short HEAD)" "grey is wrong"
[ $rc -eq 0 ] || bad "stack rejected reject rc=$rc $out"
fresh_start
[ $rc -eq 0 ] && ! grep -q "$stack_warn" <<<"$out" &&
  ok "start does not warn about a stacked Needs-approval experiment rejected in review" || bad "stack rejected rc=$rc $out"
# Seeded lines without an id match origin/HEAD's by the whole line.
seeded_line() { printf '%s\t' auto-research/demo-20240101-000000 - kept "$1" 'score=9;calls=5' '' '' '' x ''; printf '%s\n' "$2"; }
git switch --quiet -c stack-seeded-default main
mkdir -p "$(dirname "$hist")"
{ printf '%s\n' $'# run\tcommit\tverdict\tsubject\tmetrics\tchecks-adjusted\tmeasured\tsamples\tconf\tid\tneeds-approval'
  seeded_line "perf: seeded and merged" "a merged colour"; } >"$hist"
git add -f "$hist" && git commit --quiet -m "seed merged"
git update-ref refs/remotes/origin/main HEAD
git switch --quiet -c stack-seeded
seeded_line "perf: seeded, not merged" "a pending colour" >>"$hist"
git add -f "$hist" && git commit --quiet -m "seed pending"
fresh_start
[ $rc -eq 0 ] && [ "$(sed -n "/^$stack_warn/,\$p" <<<"$out" | tail -n +2)" = "  perf: seeded, not merged
      Needs-approval: a pending colour" ] &&
  ok "start matches seeded lines without an id against origin/HEAD by the whole line" || bad "stack seeded rc=$rc $out"
git symbolic-ref --delete refs/remotes/origin/HEAD
git update-ref -d refs/remotes/origin/main

# A history.tsv seeded by hand before the 11th column existed (10 columns, a
# baseline line without samples, a kept line without an id): start appends to
# it without a second header, history and report read both kinds of line, and
# report shows only the newer run.
git switch --quiet -c seeded main
mkdir -p "$(dirname "$hist")"
printf '%s\n' $'# run\tcommit\tverdict\tsubject\tmetrics\tchecks-adjusted\tmeasured\tsamples\tconf\tid' \
  $'auto-research/demo-20250101-000000\t-\tbaseline\told baseline\tscore=12;calls=5\t\t\t\tx\t' \
  $'auto-research/demo-20250101-000000\t-\tkept\tperf: old kept\tscore=11;calls=5\t\t\t\tx\t' \
  $'auto-research/demo-20250101-000000\tabc1234\treverted (broke tests)\tperf: old reverted\t\t\t\t\tx\t' >"$hist"
git add -f "$hist" && git commit --quiet -m "seed history"
out=$(ex report)
grep -q 'old baseline  \[baseline\]' <<<"$out" && grep -q 'perf: old kept  \[kept\]' <<<"$out" && ! grep -q 'Needs approval' <<<"$out" &&
  ok "report reads a seeded 10-column history.tsv" || bad "seeded report: $out"
fresh_start
experiment "perf: new and visible" score=8
git commit --quiet --amend --no-edit --trailer "Needs-approval: a new colour"
code run
[ $rc -eq 0 ] || bad "seeded setup rc=$rc $out"
[ "$(grep -c '^#' "$hist")" = 1 ] &&
  [ "$(ex history | awk -F'\t' '{ print $1 "|" $3 "|" $7 }' | tr '\n' ,)" = "-|old baseline|,-|perf: old kept|,abc1234|perf: old reverted|,-|auto-research(demo): baseline|,-|perf: new and visible|a new colour," ] &&
  ok "start and run append to a seeded history.tsv, and history reads old and new lines" || bad "seeded history: $(cat "$hist")"
out=$(ex report)
! grep -q 'old baseline' <<<"$out" && grep -q 'perf: new and visible  \[kept, needs approval\]' <<<"$out" &&
  grep -q '^      Needs-approval: a new colour$' <<<"$out" &&
  ok "report shows the newer run after a seeded one" || bad "seeded report after a run: $out"
# A seeded kept line with a Needs-approval value but no samples is marked in
# its row, as it is in the list above the table.
git switch --quiet -c seeded-approval main
mkdir -p "$(dirname "$hist")"
printf '%s\n' $'# run\tcommit\tverdict\tsubject\tmetrics\tchecks-adjusted\tmeasured\tsamples\tconf\tid\tneeds-approval' \
  $'auto-research/demo-20250101-000000\t-\tbaseline\tseeded baseline\tscore=12;calls=5\t\t\t\tx\t\t' \
  $'auto-research/demo-20250101-000000\t-\tkept\tperf: seeded visible\tscore=11;calls=5\t\t\t\tx\t\ta seeded colour' >"$hist"
git add -f "$hist" && git commit --quiet -m "seed approval"
out=$(ex report)
grep -q 'perf: seeded visible  \[kept, needs approval\]' <<<"$out" && grep -q '^      Needs-approval: a seeded colour$' <<<"$out" &&
  ok "report marks a seeded Needs-approval row without samples" || bad "seeded approval report: $out"

# A rejection pairs with its kept row by id, so a retry kept after it with the
# same subject and samples has an id of its own and its Checks-adjusted note
# still shows.
git switch --quiet -c retry main
fresh_start
experiment "perf: tried twice" score=6
code run
[ $rc -eq 0 ] || bad "retry setup 1 rc=$rc $out"
code reject HEAD "first try"
[ $rc -eq 0 ] || bad "retry setup 2 rc=$rc $out"
experiment "perf: tried twice" score=6 retried=1
git commit --quiet --amend --no-edit --trailer "Checks-adjusted: note on the retry"
code run
[ $rc -eq 0 ] || bad "retry setup 3 rc=$rc $out"
out=$(ex report)
[ "$(ex history | awk -F'\t' '$3 == "perf: tried twice" { n++ } END { print n }')" = 3 ] &&
  [ "$(grep -c 'perf: tried twice' "$hist")" = 3 ] && [ "$(awk -F'\t' '$4 == "perf: tried twice" { print $8 }' "$hist" | sort -u | wc -l | tr -d ' ')" = 1 ] &&
  grep -q '^      Checks-adjusted: note on the retry$' <<<"$out" && grep -q 'perf: tried twice  \[kept, rejected in review\]' <<<"$out" &&
  grep -q 'perf: tried twice  \[kept\]$' <<<"$out" && grep -q '^score: total gain 4 over 1 kept experiment, not counting 1 rejected in review' <<<"$out" &&
  ok "a rejection pairs with its own kept row, not a retry kept after it" || bad "retry: $out / $(cat "$hist")"

# A rejection names its kept line by id, so of two kept experiments with the
# same subject and samples, rejecting the first leaves the second, and its
# Checks-adjusted note, alone. Fixed sequences give both the same 11/8 pairs:
# the reference reads 11, off the recorded median, so neither is decided as
# constant; variant a reads 8 while the first is measured, then 11, 8, 8, 11
# for the second's reference-first and experiment-first pairs.
git switch --quiet -c twins main
fresh_start
twin_dir=$(mktemp -d "${TMPDIR:-/tmp}/auto-research-twins.XXXXXX")
printf '11\n%.0s' $(seq 1 20) >"$twin_dir/score.base"
printf '8\n%.0s' $(seq 1 20) >"$twin_dir/score.a"
: >"$measure_log"
experiment "perf: twin" variant=a
SEQ_DIR=$twin_dir MEASURE_LOG=$measure_log code run
[ $rc -eq 0 ] || bad "twins setup 1 rc=$rc $out"
twin1=$(git rev-parse --short HEAD)
{ printf '8\n%.0s' $(seq 1 "$(grep -cx a "$measure_log")"); printf '11\n8\n8\n11\n%.0s' $(seq 1 10); } >"$twin_dir/score.a"
experiment "perf: twin" twin2=1
git commit --quiet --amend --no-edit --trailer "Checks-adjusted: note on the second twin"
SEQ_DIR=$twin_dir MEASURE_LOG=$measure_log code run
[ $rc -eq 0 ] || bad "twins setup 2 rc=$rc $out / $(order)"
[ "$(awk -F'\t' '$4 == "perf: twin" { print $8 }' "$hist" | sort -u | wc -l | tr -d ' ')" = 1 ] &&
  [ "$(awk -F'\t' '$4 == "perf: twin" && $10 != "" { print $10 }' "$hist" | sort -u | wc -l | tr -d ' ')" = 2 ] ||
  bad "twins: expected two kept lines with the same samples and different ids: $(cat "$hist")"
code reject "$twin1" "first twin"
out=$(ex report)
[ -f twin2 ] && grep -q '^      Checks-adjusted: note on the second twin$' <<<"$out" &&
  [ "$(grep -c 'perf: twin  \[kept, rejected in review\]' <<<"$out")" = 1 ] && grep -q 'perf: twin  \[kept\]$' <<<"$out" &&
  [ "$(awk '/perf: twin  \[kept/ { print ($0 ~ /rejected in review/) ? "r" : "k" }' <<<"$out" | tr -d '\n')" = rk ] &&
  ok "a rejection names its kept line by id, not by subject and samples" || bad "twins: $out / $(cat "$hist")"
rm -rf "$twin_dir"

# reject's guards: an operation in progress, a local file the revert would
# overwrite, and a conflict list too long for a pipe. The first experiment adds
# keepme and many files with long names; the second deletes keepme and
# changes them all.
git switch --quiet -c reject-guards main
fresh_start
guards_run=$(git branch --show-current)
mkdir many
long=$(printf 'x%.0s' $(seq 1 70))
for i in $(seq 1 1200); do echo a >"many/$i-$long"; done
experiment "perf: adds many" score=8 keepme=tracked
code run
[ $rc -eq 0 ] || bad "guards setup 1 rc=$rc $out"
adds_c=$(git rev-parse --short HEAD)
for f in many/*; do echo b >"$f"; done
git rm --quiet keepme
experiment "perf: deletes keepme" score=6
code run
[ $rc -eq 0 ] || bad "guards setup 2 rc=$rc $out"
dels_c=$(git rev-parse --short HEAD)
head=$(git rev-parse HEAD)
# An empty merge left uncommitted keeps the status clean but leaves MERGE_HEAD.
git switch --quiet -c empty-side
git commit --quiet --allow-empty -m "empty side"
git switch --quiet "$guards_run"
git merge --quiet --no-commit --no-ff empty-side >/dev/null 2>&1 || true
git rev-parse --quiet --verify MERGE_HEAD >/dev/null || bad "guards: the merge left no MERGE_HEAD"
code reject "$dels_c" "mid-merge"
[ $rc -eq 2 ] && grep -q 'a merge is in progress' <<<"$out" && unchanged && git rev-parse --quiet --verify MERGE_HEAD >/dev/null &&
  ok "reject refuses while a merge is in progress, changing nothing" || bad "reject mid-merge rc=$rc $out"
git merge --abort
# A rebase stopped at an edit leaves no MERGE_HEAD, only its directory.
GIT_SEQUENCE_EDITOR="sed -i.bak s/^pick/edit/" git rebase --quiet -i HEAD~1 >/dev/null 2>&1 || true
[ -d .git/rebase-merge ] || bad "guards: the rebase did not stop"
code reject "$dels_c" "mid-rebase"
[ $rc -eq 2 ] && grep -q 'a rebase or git am is in progress (rebase-merge exists)' <<<"$out" && [ "$(git rev-parse HEAD)" = "$head" ] &&
  [ -z "$(git status --porcelain)" ] && [ -d .git/rebase-merge ] &&
  ok "reject refuses while a rebase is in progress, changing nothing" || bad "reject mid-rebase rc=$rc $out"
git rebase --abort
[ "$(git branch --show-current)" = "$guards_run" ] || bad "guards: rebase --abort left $(git branch --show-current)"
# Reverting an empty commit leaves REVERT_HEAD and a clean status.
git revert --quiet --no-commit empty-side
git rev-parse --quiet --verify REVERT_HEAD >/dev/null || bad "guards: the revert left no REVERT_HEAD"
code reject "$dels_c" "mid-revert"
[ $rc -eq 2 ] && grep -q 'a revert is in progress' <<<"$out" && unchanged && git rev-parse --quiet --verify REVERT_HEAD >/dev/null &&
  ok "reject refuses while a revert is in progress, changing nothing" || bad "reject mid-revert rc=$rc $out"
git revert --abort
# Picking several commits stops at the first empty one; a reset then clears
# CHERRY_PICK_HEAD but leaves the sequencer directory.
e1=$(git commit-tree "HEAD^{tree}" -p HEAD -m e1)
e2=$(git commit-tree "HEAD^{tree}" -p "$e1" -m e2)
git cherry-pick "$e1" "$e2" >/dev/null 2>&1 || true
git reset --quiet --hard
[ -d .git/sequencer ] && ! git rev-parse --quiet --verify CHERRY_PICK_HEAD >/dev/null || bad "guards: no bare sequencer left"
code reject "$dels_c" "mid-sequence"
[ $rc -eq 2 ] && grep -q 'sequence is left over (sequencer exists); finish it, or drop it with git cherry-pick --quit' <<<"$out" && unchanged && [ -d .git/sequencer ] &&
  ok "reject refuses while a cherry-pick sequence is left over, changing nothing" || bad "reject mid-sequence rc=$rc $out"
git cherry-pick --quit
# An ignored local file where the revert brings back keepme is not overwritten.
echo local >keepme
echo keepme >>.git/info/exclude
code reject "$dels_c" "ignored collision"
[ $rc -eq 2 ] && grep -q 'brings back keepme' <<<"$out" && [ "$(cat keepme)" = local ] && unchanged &&
  ok "reject refuses to overwrite an ignored file the revert would bring back" || bad "reject ignored collision rc=$rc $out / $(cat keepme)"
rm keepme
sed -i.bak '/^keepme$/d' .git/info/exclude && rm .git/info/exclude.bak
# Reverting the first conflicts on every file in many/, a list longer than a
# pipe holds; reject still undoes the revert.
code reject "$adds_c" "too many conflicts"
[ $rc -eq 2 ] && grep -q 'conflicts in .*many/.*; nothing changed' <<<"$out" && unchanged && [ ! -e .git/REVERT_HEAD ] &&
  [ -z "$(git ls-files --unmerged)" ] && ! grep -q 'too many conflicts' "$hist" &&
  ok "reject undoes a revert with a long conflict list, changing nothing" || bad "reject long conflicts rc=$rc $out / $(git status --porcelain | head -3)"
code reject "$dels_c" "now it can"
[ $rc -eq 0 ] && [ "$(cat keepme)" = tracked ] && [ -z "$(git status --porcelain)" ] &&
  ok "reject brings the deleted file back once nothing is in its way" || bad "reject after collision rc=$rc $out"

# A kept line recorded before history.tsv had the id column cannot be rejected:
# report could not tell which kept line the rejection names.
git switch --quiet -c no-id main
fresh_start
experiment "perf: before ids" score=8
code run
[ $rc -eq 0 ] || bad "no-id setup rc=$rc $out"
n=$(wc -l <"$hist")
awk -F'\t' -v OFS='\t' -v n="$n" 'NR == n { $10 = "" } 1' "$hist" >"$hist.new" && mv "$hist.new" "$hist"
git commit --quiet --amend --no-edit "$hist"
head=$(git rev-parse HEAD)
code reject HEAD "old line"
[ $rc -eq 2 ] && grep -q 'has no id' <<<"$out" && unchanged &&
  ok "reject refuses a kept line with no id, changing nothing" || bad "reject no id rc=$rc $out"

# The revert can write a path the experiment's own diff does not show: a file
# HEAD deleted after the experiment changed it, or one the experiment deleted
# under a directory HEAD renamed since.
git switch --quiet -c reject-moved main
mkdir old && echo stay >old/stay && echo gone >old/gone && echo v1 >modf
git add -A && git commit --quiet -m "moved setup"
fresh_start
git rm --quiet old/gone
experiment "perf: drops old/gone" score=8 modf=v2
code run
[ $rc -eq 0 ] || bad "moved setup rc=$rc $out"
moved_c=$(git rev-parse --short HEAD)
git mv old new && git rm --quiet modf && git commit --quiet -m "rename old, drop modf"
head=$(git rev-parse HEAD)
for p in new/gone modf; do
  echo local >"$p" && echo "$p" >>.git/info/exclude
  code reject "$moved_c" "moved"
  [ $rc -eq 2 ] && grep -q "brings back $p," <<<"$out" && [ "$(cat "$p")" = local ] && unchanged &&
    ok "reject refuses to overwrite an ignored $p the revert would write" || bad "reject moved $p rc=$rc $out / $(cat "$p")"
  rm -f "$p"
  { grep -vFx -- "$p" .git/info/exclude || true; } >.git/info/exclude.new && mv .git/info/exclude.new .git/info/exclude
done

# Before any run there is no history.tsv: history prints no records and says
# why on stderr, since an empty list would read as "nothing tried before";
# report refuses.
git switch --quiet main
[ ! -e "$hist" ] || bad "main already has $hist"
set +e; hout=$(ex history 2>/dev/null); herr=$(ex history 2>&1 >/dev/null); hrc=$?; set -e
[ $hrc -eq 0 ] && [ -z "$hout" ] && grep -q 'no records: .*history.tsv does not exist yet; start creates it' <<<"$herr" &&
  ok "history with no history.tsv prints no records and says so on stderr" || bad "history, no file rc=$hrc '$hout' '$herr'"
code report
[ $rc -eq 2 ] && grep -q 'no run recorded in .*history.tsv' <<<"$out" && ok "report with no history.tsv says no run is recorded" || bad "report, no file rc=$rc $out"

# A broad ignore rule must not keep history.tsv out of the verdict commits, and
# no byte in a subject (here a unit separator and a CR) can split a field.
git switch --quiet -c ignored main
echo '*.tsv' >.gitignore
git add .gitignore && git commit --quiet -m "ignore tsv"
fresh_start
experiment $'perf: odd\037sub\rject' calls=4
code run
[ $rc -eq 1 ] && git ls-files --error-unmatch "$hist" >/dev/null 2>&1 &&
  [ "$(awk -F'\t' 'END { print NF "|" $4 }' "$hist")" = "11|perf: odd sub ject" ] &&
  ok "history.tsv is committed under an ignore rule and a subject cannot split its fields" || bad "ignored/odd subject rc=$rc $out / $(cat -v "$hist")"
git switch --quiet "$run_branch"

code run
[ $rc -eq 2 ] && grep -q 'already settled' <<<"$out" && [ ! -f broken ] && ok "the revert commit is not a new experiment" || bad "run on revert rc=$rc $out"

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
[ $rc -eq 0 ] && [ "$(tr_ Verdict)" = kept ] && [ "$(tr_ Metric)" = "score=3;calls=5" ] && [ "$(tr_ Samples)" = "score=5/3,5/3;calls=5/5,5/5" ] &&
  [ "$(tr_ Measured)" = "2 pairs" ] && [ "$(tr_ Auto-Research)" = demo ] && ok "kept trailers recorded" || bad "kept trailers: $(git log -1 --format=%B)"

experiment "perf: small" score=2.5
code run
case "$(verdict)" in "reverted (score gain 0.5 not past MIN_GAIN 1)") ok "reverted reason recorded" ;; *) bad "reason: $(verdict)" ;; esac

experiment "perf: loosen MIN_GAIN" score=2
sed -i.bak 's/^MIN_GAIN=1$/MIN_GAIN=0/' "$d/auto-research.conf" && rm "$d/auto-research.conf.bak"
git add -A && git commit --quiet --amend --no-edit
code run
[ $rc -eq 3 ] && ok "edited conf refused" || bad "conf tamper rc=$rc $out"
git reset --quiet --hard HEAD~1

experiment "perf: breaks measurement" score=x
code run
[ $rc -eq 5 ] && grep -q 'ignored measure.sh line' <<<"$out" && grep -q 'never printed score' <<<"$out" && ok "missing metric is exit 5, odd line reported" || bad "missing rc=$rc $out"
[ "$(cat score)" = x ] && [ -z "$(git status --porcelain)" ] && ok "a failed measurement leaves the experiment checked out" || bad "after exit 5: score=$(cat score) $(git status --porcelain)"
code revert "measurement broke"
[ $rc -eq 1 ] && [ "$(cat score)" = 3 ] && ok "revert after exit 5" || bad "revert2 rc=$rc $out"

experiment "perf: malformed number" score=.
code run
[ $rc -eq 5 ] && grep -q 'ignored measure.sh line.*: score=\.$' <<<"$out" && ok "malformed number is exit 5" || bad "malformed rc=$rc $out"
code revert "malformed"
[ $rc -eq 1 ] || bad "malformed revert rc=$rc $out"

experiment "perf: flaky extra metric" score=2.9
: >"$measure_log"
EXTRA_ON=3 MEASURE_LOG=$measure_log code run
[ $rc -eq 5 ] && grep -q 'measure.sh printed calls extra score on pair 2/8, experiment but calls score on pair 1/8, experiment' <<<"$out" &&
  ok "a metric printed on only some measurements is exit 5" || bad "flaky metric rc=$rc $out"
code revert "flaky"
[ $rc -eq 1 ] || bad "flaky revert rc=$rc $out"
# The experiment's code may add an unjudged metric: each side is compared only
# with itself, so it is judged (score 2.9 is inside MIN_GAIN 1 of 3).
experiment "perf: adds an unjudged metric" score=2.9 mem=50
code run
[ $rc -eq 1 ] && ! grep -q 'measure.sh printed' <<<"$out" &&
  ok "an experiment that adds an unjudged metric is judged" || bad "added metric rc=$rc $out"

experiment "perf: inside MIN_GAIN" score=2.9  # kept score is 3, MIN_GAIN=1
code run
[ $rc -eq 1 ] || bad "inside MIN_GAIN rc=$rc $out"
git reset --quiet --hard HEAD~1   # as if the revert never ran
code run
r1=$rc o1=$out
experiment "perf: stacked" score=2
code run
[ $r1 -eq 2 ] && grep -q 'revert was not committed' <<<"$o1" && [ $rc -eq 2 ] && grep -q "HEAD^ was judged reverted" <<<"$out" && ok "unfinished revert blocks the next run" || bad "unfinished revert r1=$r1 rc=$rc $o1 $out"
git reset --quiet --hard HEAD~1 && git revert --no-edit --quiet HEAD >/dev/null

experiment "perf: precise" score=1.23456789012
code run
[ $rc -eq 0 ] && grep -q 'score=1.23456789012' <<<"$(tr_ Metric)" && ok "values are recorded as printed" || bad "precision rc=$rc $(tr_ Metric) $out"

experiment "perf: overflow" score=1e999
code run
[ $rc -eq 5 ] && grep -q 'score=1e999 on pair 1/8, experiment is not finite' <<<"$out" && ok "infinite sample is exit 5" || bad "inf rc=$rc $out"
code revert "overflow"
[ $rc -eq 1 ] || bad "inf revert rc=$rc $out"

# 16 significant digits, one past the 15 a double is guaranteed to hold. Gains
# are rounded to the printed decimals, so past that, float error shows in them.
experiment "perf: too precise" score=100000000000000.3
code run
[ $rc -eq 5 ] && grep -q 'score=100000000000000.3 on pair 1/8, experiment has more than 15 significant digits' <<<"$out" &&
  ok "a value with more than 15 significant digits is exit 5" || bad "precision limit rc=$rc $out"
code revert "too precise"
[ $rc -eq 1 ] || bad "precision revert rc=$rc $out"

experiment "perf: duplicate metric" score=0 dup=1
code run
[ $rc -eq 5 ] && grep -q 'printed twice' <<<"$out" && ok "metric printed twice is exit 5" || bad "dup rc=$rc $out"
code revert "dup"
[ $rc -eq 1 ] || bad "dup revert rc=$rc $out"

experiment "perf: generates a file" score=0 gen=1
code run
[ $rc -eq 2 ] && grep -q 'changed files during evaluation' <<<"$out" && [ -z "$(tr_ Verdict)" ] && ok "files left by measuring refused, nothing recorded" || bad "gen rc=$rc $out"
rm generated
code revert "gen"
[ $rc -eq 1 ] || bad "gen revert rc=$rc $out"

before=$(git rev-parse HEAD)
experiment "perf: moves HEAD" score=0 move=1
code run
[ $rc -eq 2 ] && grep -q 'HEAD moved during evaluation' <<<"$out" && ok "HEAD moved during evaluation refused" || bad "move rc=$rc $out"
git reset --quiet --hard "$before"

# The reference is measured by checking HEAD^'s tree out in place. Whatever
# goes wrong while it is out, the experiment's files must come back.
experiment "perf: adds and deletes files" variant=swap score=0 newfile=1
exp_tree=$(git rev-parse 'HEAD^{tree}')
refv=$(git show HEAD^:variant)
FAIL_ON=$refv code run
[ $rc -eq 5 ] && grep -q 'measure.sh exited 1 on pair 1/8, reference' <<<"$out" && [ -z "$(git status --porcelain)" ] &&
  [ "$(cat variant)" = swap ] && [ -f newfile ] && ok "a failure while measuring the reference restores the experiment" || bad "fail on ref rc=$rc $(git status --porcelain) $out"
TERM_ON=$refv code run
[ $rc -eq 143 ] && [ -z "$(git status --porcelain)" ] && [ "$(cat variant)" = swap ] && [ -f newfile ] && [ -z "$(tr_ Verdict)" ] &&
  ok "SIGTERM while measuring the reference restores the experiment" || bad "term on ref rc=$rc $(git status --porcelain) $out"
# A signal ignored when the suite started (run with & or nohup) cannot be
# trapped, so those cases are skipped rather than failed.
trappable() { "$bash_bin" -c "trap 'exit 7' $1; kill -$1 \$\$; sleep 1"; [ $? -eq 7 ]; }
for sig in INT:130 HUP:129; do
  if ! trappable "${sig%:*}"; then echo "skip SIG${sig%:*} restore: the signal was ignored when this suite started"; continue; fi
  SIG=${sig%:*} TERM_ON=$refv code run
  [ $rc -eq "${sig#*:}" ] && [ -z "$(git status --porcelain)" ] && [ "$(cat variant)" = swap ] && [ -f newfile ] &&
    ok "SIG${sig%:*} while measuring the reference restores the experiment" || bad "${sig%:*} on ref rc=$rc $(git status --porcelain) $out"
done
LOCK_ON=$refv code run
[ $rc -eq 2 ] && [ "$(grep -c 'could not restore' <<<"$out")" = 1 ] &&
  ok "a failed restore exits 2 and says so once" || bad "lock on ref rc=$rc $out"
rm -f .git/index.lock
git reset --quiet --hard HEAD
TOUCH_ON=$refv code run
[ $rc -eq 2 ] && grep -q 'changed tracked files while measuring the reference.*calls' <<<"$out" && [ "$(cat variant)" = swap ] &&
  [ "$(git diff HEAD --stat)" = "" ] && ok "a tracked file changed while measuring the reference is refused" || bad "touch on ref rc=$rc $(git status --porcelain) $out"
git checkout --quiet -- . 2>/dev/null || true
STAGE_ON=$refv code run
[ $rc -eq 2 ] && grep -q 'changed tracked files while measuring the reference.*calls' <<<"$out" && [ "$(cat variant)" = swap ] &&
  [ -z "$(git status --porcelain)" ] && ok "a tracked file staged while measuring the reference is refused" || bad "stage on ref rc=$rc $(git status --porcelain) $out"
# Killed (no trap runs) with the reference checked out: the next run must say
# so, not ask for the reference's files to be committed, and must clear once
# the experiment is restored as it says.
SIG=KILL TERM_ON=$refv code run
[ $rc -eq 137 ] && [ "$(cat variant)" = "$refv" ] || bad "kill on ref rc=$rc $out"
code run
[ $rc -eq 2 ] && grep -q 'stopped while the reference.s files were checked out' <<<"$out" && grep -q "git read-tree -u --reset $(git rev-parse HEAD)" <<<"$out" &&
  ok "a run killed while measuring the reference is reported, with the restore command" || bad "after kill rc=$rc $out"
code start
[ $rc -eq 2 ] && grep -q 'stopped while the reference.s files were checked out' <<<"$out" &&
  ok "start after a killed run reports it too" || bad "start after kill rc=$rc $out"
git read-tree -u --reset HEAD
[ "$(cat variant)" = swap ] || bad "restore after kill"
# Without a marker a later kill would go unnoticed, so run refuses to swap.
mkdir .git/auto-research-swap.tmp
code run
[ $rc -eq 2 ] && grep -q 'could not write' <<<"$out" && [ "$(cat variant)" = swap ] &&
  ok "a marker that cannot be written stops run before the swap" || bad "marker write rc=$rc $out"
rmdir .git/auto-research-swap.tmp
# A marker naming another commit (HEAD moved on after the kill) clears once the
# tracked files match HEAD: nothing of the reference is left.
echo 0000000000000000000000000000000000000000 >.git/auto-research-swap
[ "$(git rev-parse 'HEAD^{tree}')" = "$exp_tree" ] || bad "experiment tree changed"
code revert "swap tests"
[ $rc -eq 1 ] && [ ! -e .git/auto-research-swap ] && ok "a marker from a moved HEAD clears on a clean tree" || bad "swap revert rc=$rc $out"

sed -i.bak 's/^MAIN_DIRECTION=lower$/MAIN_DIRECTION=Lower/' "$d/auto-research.conf"
code history
[ $rc -eq 2 ] && grep -q 'MAIN_DIRECTION must be' <<<"$out" && ok "bad direction refused" || bad "direction rc=$rc $out"
mv "$d/auto-research.conf.bak" "$d/auto-research.conf"

sed -i.bak 's/^MIN_GAIN=1$/MIN_GAIN=-1/' "$d/auto-research.conf"
code history
[ $rc -eq 2 ] && grep -q 'MIN_GAIN must be a number, 0 or more' <<<"$out" && ok "negative MIN_GAIN refused" || bad "negative MIN_GAIN rc=$rc $out"
mv "$d/auto-research.conf.bak" "$d/auto-research.conf"

# A metric name is matched exactly: as a regular expression "call.s" would
# match the printed "calls=" line and then never be found when judged.
sed -i.bak 's/^GUARDS=.*/GUARDS="call.s:lower:0"/' "$d/auto-research.conf"
code history
[ $rc -eq 2 ] && grep -q "guard 'call.s:lower:0': the name must match" <<<"$out" && ok "a guard name that is not a metric name is refused" || bad "guard name rc=$rc $out"
mv "$d/auto-research.conf.bak" "$d/auto-research.conf"
sed -i.bak 's/^MAIN_METRIC=.*/MAIN_METRIC=sc.re/' "$d/auto-research.conf"
code history
[ $rc -eq 2 ] && grep -q "MAIN_METRIC 'sc.re': the name must match" <<<"$out" && ok "a MAIN_METRIC that is not a metric name is refused" || bad "main name rc=$rc $out"
mv "$d/auto-research.conf.bak" "$d/auto-research.conf"

git switch --quiet main
echo 1 >broken
code start
[ $rc -eq 4 ] && [ "$(git branch --show-current)" = main ] && ok "failed start leaves you on your branch" || bad "start fail rc=$rc branch=$(git branch --show-current)"
rm broken

# A failure streak counts only failures newer than the newest kept record:
# reverted, reverted, kept, reverted is a streak of 1, so no hint, though
# three failures sit on the branch. A fresh run, so no older failure counts.
git switch --quiet main
fresh_start
[ $rc -eq 0 ] || bad "streak start rc=$rc $out"
experiment "perf: streak 1" score=9.5
code revert "streak 1"
[ $rc -eq 1 ] || bad "streak 1 revert rc=$rc $out"
experiment "perf: streak 2" score=9.5
code revert "streak 2"
[ $rc -eq 1 ] || bad "streak 2 revert rc=$rc $out"
experiment "perf: streak kept" score=8
measured
[ $rc -eq 0 ] || bad "streak kept rc=$rc $out"
experiment "perf: streak 3" score=7.5
code revert "streak 3"
[ $rc -eq 1 ] && grep -q '^VERDICT: reverted' <<<"$out" && ! grep -q 'HINT' <<<"$out" && ok "failures older than the newest kept record don't count toward the hint" || bad "old failures hint rc=$rc $out"

# A long run: the trailer helpers must read git log to the end, or git log can
# die of SIGPIPE (exit 141) under pipefail, before measuring (ref_metrics) or
# after the verdict is recorded (streak_hint). Both helpers stop caring at the
# newest kept record, so the output after it must overflow a pipe buffer
# (64 KiB on Linux, often 16-64 KiB on macOS): 100 reverted records with
# about 1.5 KB reasons, about 150 KiB in all, sit under one kept record.
# fast-import makes them instantly.
git switch --quiet main
fresh_start
[ $rc -eq 0 ] || bad "long history start rc=$rc $out"
branch=$(git symbolic-ref HEAD)
metrics=$(git log -1 --format=%B | grep '^Metric: ')
pad=$(printf 'guard calls regressed by 1 on pair 1, limit 0; %.0s' $(seq 32))
for ((i = 1; i <= 101; i++)); do
  if [ $i -le 100 ]; then v="reverted (filler $i: $pad)"; else v=kept; fi
  printf 'commit %s\ncommitter test <test@example.com> 1700000000 +0000\ndata <<EOM\nperf: filler %d\n\nAuto-Research: demo\nVerdict: %s\n%s\nEOM\n' "$branch" "$i" "$v" "$metrics"
  [ $i -gt 1 ] || printf 'from %s^0\n' "$branch"
  echo
done | git fast-import --quiet
experiment "perf: after a long run" variant=long score=1
measured
[ $rc -eq 0 ] && [ "$(tr_ Verdict)" = kept ] && ok "a run with 101 records reads its trailers without SIGPIPE" || bad "long history rc=$rc $out"

# --- scenarios: one fixed sequence per metric type -------------------------
# The ADR's metric types: noisy timings, deterministic values, counts near
# zero, and drift. Each scenario's expected verdict and pair count was worked
# out by hand from the sign test; the comments give them.
git switch --quiet main
sed -i.bak -e 's/^MIN_GAIN=1$/MIN_GAIN=0/' -e 's/^GUARDS=.*/GUARDS="calls:lower:0 tests:higher:0 mem:lower:0.5"/' "$d/auto-research.conf"
rm "$d/auto-research.conf.bak"
echo 10 >tests
echo 100 >mem
git add -A && git commit --quiet -m "scenario conf"
seq_dir=$(mktemp -d "${TMPDIR:-/tmp}/auto-research-seq.XXXXXX")
export SEQ_DIR=$seq_dir
put() { local f=$1; shift; printf '%s\n' "$@" >"$SEQ_DIR/$f"; }

# Deterministic metric: bundle size drops by 1. Decided on two pairs.
fresh_start
[ $rc -eq 0 ] || bad "deterministic start rc=$rc $out"
experiment "perf: deterministic drop by 1" variant=det score=9
measured
[ $rc -eq 0 ] && [ "$(order)" = "base det det base" ] && [ "$(tr_ Measured)" = "2 pairs" ] &&
  ok "scenario 3: a deterministic metric that drops by 1 is kept after two pairs" || bad "scenario 3: rc=$rc $(order) $out"

# The same deterministic baseline, but the experiment's first sample is a lucky
# clean drop (9 -> 8) and its second differs: no shortcut, the full test runs.
# Gains 1 -.5 .5 -.2 .2: two losses in 5 pairs can never become significant.
put score.lucky 8 9.5 8.5 9.2 8.8 9.1 8.9 9.3
experiment "perf: lucky first sample" variant=lucky
measured
rm "$SEQ_DIR/score.lucky"
[ $rc -eq 1 ] && [ "$(measures)" = 10 ] && [ "$(verdict)" = "reverted (score gain not significant over 5 pairs (median gain 0.2, MIN_GAIN 0))" ] &&
  ok "a constant metric whose experiment samples differ is not decided on two pairs" || bad "lucky match: rc=$rc $(measures) $(verdict) $out"

# A count staying at 0: constant in the baseline, so two pairs; gain 0 is not past MIN_GAIN 0.
git switch --quiet main
experiment "tmp: zero count" score=0
fresh_start
[ $rc -eq 0 ] || bad "zero start rc=$rc $out"
experiment "perf: count stays at 0" variant=zero
measured
[ $rc -eq 1 ] && [ "$(order)" = "base zero zero base" ] && [ "$(verdict)" = "reverted (score gain 0 not past MIN_GAIN 0)" ] &&
  ok "scenario 4: a count staying at 0 is reverted after two pairs" || bad "scenario 4: rc=$rc $(order) $(verdict) $out"
out=$(ex report)
! grep -q 'total gain' <<<"$out" && [ "$(rep_row 'perf: count stays at 0')" = "0 0 0/2" ] &&
  ok "report has no total when nothing was kept" || bad "report, nothing kept: $out"
git switch --quiet main
git reset --quiet --hard HEAD~1

# A count near 0 that varied once in the baseline (0 0 1 0 0) then stays at 0
# on both sides: every difference is 0, so nothing can become significant and
# the run stops at the minimum of 5 pairs. Averaging would see 0.2 -> 0.
put score.base 0 0 1 0 0
put mem.base 100 100 100 100 100 100 100 100
: >"$measure_log"
MEASURE_LOG=$measure_log fresh_start
[ $rc -eq 0 ] && grep -q 'each experiment takes 5 to 8 pairs' <<<"$out" && grep -q '(1 check, 10 to 16 measurements)' <<<"$out" &&
  ok "start prints the pair range for a varying metric" || bad "near-zero start rc=$rc $out"
put score.base 0 0 0 0 0 0 0 0
put score.zero2 0 0 0 0 0 0 0 0
cp "$SEQ_DIR/mem.base" "$SEQ_DIR/mem.zero2"
experiment "perf: count near 0 stays at 0" variant=zero2
measured
[ $rc -eq 1 ] && [ "$(measures)" = 10 ] && [ "$(verdict)" = "reverted (score gain not significant over 5 pairs (median gain 0, MIN_GAIN 0))" ] &&
  ok "scenario 4b: a count near 0 that does not move is reverted after 5 pairs" || bad "scenario 4b: rc=$rc $(measures) $(verdict) $out"
git switch --quiet main

# Noisy timings. Reference sequence B, about 3.7 s with 0.19 s of spread; mem
# about 100 with 0.4 of spread over the first 5.
B="3.70 3.62 3.81 3.75 3.68 3.73 3.66 3.79"
M="100.2 99.8 100.1 99.9 100.0 100.3 99.7 100.0"
# shellcheck disable=SC2086
put score.base $B
# shellcheck disable=SC2086
put mem.base $M
: >"$measure_log"
MEASURE_LOG=$measure_log fresh_start
[ $rc -eq 0 ] || bad "noisy start rc=$rc $out"
noisy() { # $1 variant, $2 score sequence, $3 mem sequence (default: same as base)
  # shellcheck disable=SC2086
  put "score.$1" $2
  # shellcheck disable=SC2086
  put "mem.$1" ${3:-$M}
}

# No real change: gains .04 -.09 .12 .01 .04 -.05. After 6 pairs 2 losses can
# never become significant (8 pairs allow 1), so it stops at 6. The mean of
# the first 5 (3.688) is below the baseline mean (3.712), which averaging kept.
noisy s2 "3.66 3.71 3.69 3.74 3.64 3.78 3.63 3.70"
experiment "perf: no real change" variant=s2
measured
[ $rc -eq 1 ] && [ "$(measures)" = 12 ] && [ "$(verdict)" = "reverted (score gain not significant over 6 pairs (median gain 0.01, MIN_GAIN 0))" ] &&
  ok "scenario 2: noisy timing with no real change is reverted" || bad "scenario 2: rc=$rc $(measures) $(verdict) $out"

# Linear drift: every measurement 0.05 s slower than the one before, with no
# real change. Pairs alternate which side goes first, so the gains alternate
# -0.05 and 0.05 and it is reverted at 5.
noisy s5 "3.70 3.70 3.70 3.70 3.70 3.70 3.70 3.70"
put score.base 3.70 3.70 3.70 3.70 3.70 3.70 3.70 3.70
echo 0.05 >"$SEQ_DIR/drift.score"
experiment "perf: drift only" variant=s5
measured
rm "$SEQ_DIR/drift.score"
# shellcheck disable=SC2086
put score.base $B
[ $rc -eq 1 ] && [ "$(order)" = "base s5 s5 base base s5 s5 base base s5" ] && grep -q 'score gain not significant over 5 pairs' <<<"$(verdict)" &&
  ok "scenario 5: linear drift with no real change is reverted, measured in alternating pairs" || bad "scenario 5: rc=$rc $(order) $(verdict) $out"

# The twin: every measurement 0.05 s faster. Measuring the reference first in
# every pair would show a 0.05 gain on each and keep it; alternating reverts it.
noisy s5b "3.70 3.70 3.70 3.70 3.70 3.70 3.70 3.70"
put score.base 3.70 3.70 3.70 3.70 3.70 3.70 3.70 3.70
echo -0.05 >"$SEQ_DIR/drift.score"
experiment "perf: speeding drift only" variant=s5b
measured
rm "$SEQ_DIR/drift.score"
# shellcheck disable=SC2086
put score.base $B
[ $rc -eq 1 ] && [ "$(order)" = "base s5b s5b base base s5b s5b base base s5b" ] &&
  [ "$(verdict)" = "reverted (score gain not significant over 5 pairs (median gain 0.05, MIN_GAIN 0))" ] &&
  ok "scenario 5: speeding-up drift with no real change is reverted" || bad "scenario 5 twin: rc=$rc $(order) $(verdict) $out"

# A noisy guard clearly past its limit: mem 2 higher on every pair, limit 0.5.
# The main metric wins clearly (gains about 0.3), so the guard decides.
noisy s6b "3.41 3.30 3.51 3.47 3.37 3.44 3.36 3.48" "102.21 101.78 102.1 101.92 101.99 102.31 101.7 101.99"
experiment "perf: faster, much more mem" variant=s6b
measured
[ $rc -eq 1 ] && [ "$(measures)" = 10 ] && [ "$(verdict)" = "reverted (guard mem significantly worse than its limit 0.5 over 5 pairs (median loss 2))" ] &&
  ok "scenario 6: a guard clearly past its limit is reverted" || bad "scenario 6 past: rc=$rc $(measures) $(verdict) $out"

# A clear loser: about 0.3 s slower on every pair, so 5 losses after 5 pairs
# and it stops there instead of running to 8.
noisy s7a "4.01 3.90 4.11 4.07 3.97 4.04 3.96 4.08"
experiment "perf: clear loser" variant=s7a
measured
[ $rc -eq 1 ] && [ "$(measures)" = 10 ] && [ "$(tr_ Measured HEAD~1)" = "5 pairs" ] &&
  ok "scenario 7: a clear loser stops after 5 of 8 pairs" || bad "scenario 7 loser: rc=$rc $(measures) $(verdict) $out"
# Its gains are -.31 -.28 -.30 -.32 -.29: a negative median and no wins. Nothing
# on this run was kept, so the report has no total.
out=$(ex report)
[ "$(rep_row 'perf: clear loser')" = "4.01 -0.3 0/5" ] && ! grep -q 'total gain' <<<"$out" &&
  ok "report: a reverted experiment shows its negative pair gain and counts in no total" || bad "loser report: $out"

# Limit-0 guards on noisy runs: the first pair in which one got worse decides.
noisy s8 "3.41 3.30 3.51 3.47 3.37 3.44 3.36 3.48"
put calls.base 5 5 5 5 5 5 5 5
put calls.s8 5 6 5 5 5 5 5 5
experiment "perf: calls worse on pair 2" variant=s8
measured
[ $rc -eq 1 ] && [ "$(measures)" = 4 ] && [ "$(verdict)" = "reverted (guard calls regressed by 1 on pair 2, limit 0)" ] &&
  ok "a limit-0 guard that regresses on pair 2 stops there" || bad "limit-0 pair 2: rc=$rc $(measures) $(verdict) $out"
rm "$SEQ_DIR/calls.base" "$SEQ_DIR/calls.s8"

noisy s9 "3.41 3.30 3.51 3.47 3.37 3.44 3.36 3.48"
experiment "perf: fewer tests pass" variant=s9 tests=9
measured
[ $rc -eq 1 ] && [ "$(measures)" = 2 ] && [ "$(verdict)" = "reverted (guard tests regressed by 1 on pair 1, limit 0)" ] &&
  ok "a higher-is-better limit-0 guard stops on a drop" || bad "higher guard: rc=$rc $(measures) $(verdict) $out"

# A noisy guard within its limit: mem about 0.2 worse, plus one pair 2.0 worse.
# The mean of the first 5 is 0.56 worse, past the 0.5 limit, which averaging
# reverted; the sign test finds it not significantly worse and stops at 5. The
# main metric wins on every pair (gains about 0.3), so it is kept after 5 pairs.
noisy s6 "3.41 3.30 3.51 3.47 3.37 3.44 3.36 3.48" "100.4 100.05 100.25 101.9 100.2 100.4 100.0 100.2"
experiment "perf: faster, a little more mem" variant=s6
measured
[ $rc -eq 0 ] && [ "$(measures)" = 10 ] && grep -q '^guard mem: .*not significantly worse than its limit after 5 pairs$' <<<"$out" &&
  ok "scenario 6: a noisy guard within its limit passes" || bad "scenario 6 within: rc=$rc $(measures) $out"

# Borderline: gains .10 .20 -.05 .15 .12 .08 .06 -.03 against s6. One loss in
# the first 7 pairs stays open (8 pairs allow 1); the second, on pair 8,
# reverts it on the last pair. Averaging kept it (mean gain 0.08).
put score.s7b 3.31 3.10 3.56 3.32 3.25 3.36 3.30 3.51
cp "$SEQ_DIR/mem.s6" "$SEQ_DIR/mem.s7b"
experiment "perf: borderline" variant=s7b
measured
[ $rc -eq 1 ] && [ "$(measures)" = 16 ] && [ "$(tr_ Measured HEAD~1)" = "8 pairs" ] &&
  [ "$(verdict)" = "reverted (score gain not significant over 8 pairs (median gain 0.08, MIN_GAIN 0))" ] &&
  ok "scenario 7: a borderline case runs all 8 pairs" || bad "scenario 7 borderline: rc=$rc $(measures) $(verdict) $out"

# A real 0.2 s win against s6, with one 0.9 s spike on the experiment's side in
# pair 3. A rank test cannot keep it in 8 pairs (the spike takes the top
# rank); the sign test counts it as one loss and keeps it after 8.
put score.s1 3.22 3.08 4.21 3.29 3.16 3.25 3.16 3.27
cp "$SEQ_DIR/mem.s6" "$SEQ_DIR/mem.s1"
experiment "perf: real win with one spike" variant=s1
measured
[ $rc -eq 0 ] && [ "$(measures)" = 16 ] && [ "$(tr_ Verdict)" = kept ] && [ "$(tr_ Measured)" = "8 pairs" ] &&
  grep -q '^score: .*significant after 8 pairs$' <<<"$out" &&
  ok "scenario 1: a real win with one spike is kept" || bad "scenario 1: rc=$rc $(measures) $(verdict) $out"

# Drift between the baseline and the experiments, as in narthbugz run 2: the
# baseline is measured around 3.7, then everything runs about 5.5 slower. The
# experiment's own median (9.20) is far above the baseline's, yet it wins 7 of 8
# pairs. Gains .10 .15 -.10 .10 .13 .10 .12 .09: one loss in 8 is significant,
# kept at 8, lower median 0.10. The next experiment, against the first, gains
# .20 .15 .22 .19 .19: kept at 5, median 0.19. The report's total is 0.29.
git switch --quiet main
# shellcheck disable=SC2086
put score.base $B
: >"$measure_log"
MEASURE_LOG=$measure_log fresh_start
[ $rc -eq 0 ] || bad "drift report start rc=$rc $out"
put score.base 9.30 9.25 9.40 9.28 9.35 9.31 9.27 9.33
put score.dr1 9.20 9.10 9.50 9.18 9.22 9.21 9.15 9.24
cp "$SEQ_DIR/mem.base" "$SEQ_DIR/mem.dr1"
experiment "perf: wins its pairs after drift" variant=dr1
measured
[ $rc -eq 0 ] && [ "$(tr_ Measured)" = "8 pairs" ] || bad "drift report exp 1: rc=$rc $(measures) $out"
put score.dr2 9.00 8.95 9.28 8.99 9.03 9.00 9.00 9.00
cp "$SEQ_DIR/mem.base" "$SEQ_DIR/mem.dr2"
experiment "perf: wins again" variant=dr2
measured
[ $rc -eq 0 ] && [ "$(tr_ Measured)" = "5 pairs" ] || bad "drift report exp 2: rc=$rc $(measures) $out"
experiment "perf: given up" variant=dr3
code revert "not worth it"
# shellcheck disable=SC2086
put score.base $B
out=$(ex report)
[ "$(rep_row 'perf: wins its pairs after drift')" = "9.20 +0.1 7/8" ] && [ "$(rep_row 'perf: wins again')" = "9.00 +0.19 5/5" ] &&
  [ "$(rep_row 'perf: given up')" = "- - -" ] &&
  grep -q '^score: total gain 0.29 over 2 kept experiments (estimate: the sum of each kept experiment.s median pair gain)$' <<<"$out" &&
  ok "report: pair gains and wins survive drift since the baseline, total sums them" || bad "drift report: $out"

# Decimal values: 1.3 - 1.0 is 0.30000000000000004 in floating point, but a gain
# of exactly MIN_GAIN is a tie and must not be kept.
git switch --quiet main
sed -i.bak 's/^MIN_GAIN=0$/MIN_GAIN=0.3/' "$d/auto-research.conf" && rm "$d/auto-research.conf.bak"
echo 1.3 >score
echo dec0 >variant
git add -A && git commit --quiet -m "decimal conf"
fresh_start
[ $rc -eq 0 ] || bad "decimal start rc=$rc $out"
experiment "perf: gain of exactly MIN_GAIN" variant=dec score=1.0
measured
[ $rc -eq 1 ] && [ "$(verdict)" = "reverted (score gain 0.3 not past MIN_GAIN 0.3)" ] &&
  ok "a decimal gain of exactly MIN_GAIN is reverted" || bad "decimal tie: rc=$rc $(verdict) $out"

# A newline in a revert reason would end the Verdict trailer and lose the record.
experiment "perf: multi-line reason" variant=dec score=1.2
code revert $'two\nlines\tand a tab'
[ $rc -eq 1 ] && [ "$(verdict)" = "reverted (two lines and a tab)" ] &&
  [ "$(ex history | awk -F'\t' '$2 ~ /two lines/ { print NF ":" $2 }')" = "7:reverted (two lines and a tab)" ] &&
  ok "a revert reason with a newline or tab is recorded on one line" || bad "multi-line revert: rc=$rc $(verdict) $out"

# The two-pair shortcut needs the reference to match the record. Here the
# reference reads 1.4 against a recorded 1.3, so the full test runs: gains of
# 0.5, less MIN_GAIN 0.3, win 5 pairs of 5.
put score.dec0 1.4 1.4 1.4 1.4 1.4 1.4 1.4 1.4
experiment "perf: reference drifted" variant=refd score=0.9
measured
rm "$SEQ_DIR/score.dec0"
[ $rc -eq 0 ] && [ "$(measures)" = 10 ] && grep -q '^score: .*significant after 5 pairs$' <<<"$out" &&
  ok "a reference that no longer matches the record is not decided on two pairs" || bad "reference mismatch: rc=$rc $(measures) $out"

# Noisy, with MIN_GAIN 0.3, measured under a Swedish locale (needs sv_SE.UTF-8
# installed, as on macOS). Every pair gains exactly 0.2: shifted by MIN_GAIN
# all 5 are losses, so it is reverted at the minimum.
git switch --quiet main
# shellcheck disable=SC2086
put score.dec0 $B
: >"$measure_log"
MEASURE_LOG=$measure_log fresh_start
[ $rc -eq 0 ] || bad "noisy MIN_GAIN start rc=$rc $out"
put score.mg 3.50 3.42 3.61 3.55 3.48 3.53 3.46 3.59
experiment "perf: gain below MIN_GAIN" variant=mg
# Under a comma-decimal locale awk would read 3.70 as 3 and see no gain at all.
# CHECK_CMD and measure.sh must still see the caller's locale.
[ "$(LC_ALL=sv_SE.UTF-8 awk 'BEGIN { print "3.758" + 0 }')" != 3.758 ] ||
  echo "skip locale parsing: awk does not read decimals per sv_SE.UTF-8 here (locale missing, or an awk such as gawk that ignores it)"
locale_log=$(mktemp "${TMPDIR:-/tmp}/auto-research-locale.XXXXXX")
LOCALE_LOG=$locale_log LC_ALL=sv_SE.UTF-8 measured
[ "$(sort -u "$locale_log" | tr '\n' ,)" = "check sv_SE.UTF-8,measure sv_SE.UTF-8," ] &&
  ok "CHECK_CMD and measure.sh keep the caller's locale" || bad "caller locale: $(sort -u "$locale_log" | tr '\n' ,)"
[ $rc -eq 1 ] && [ "$(measures)" = 10 ] && [ "$(verdict)" = "reverted (score gain not significant over 5 pairs (median gain 0.2, MIN_GAIN 0.3))" ] &&
  ok "noisy gains below MIN_GAIN are reverted" || bad "noisy MIN_GAIN: rc=$rc $(measures) $(verdict) $out"

# Gains .3 .5 .5 .5 .5 .5: the first is exactly MIN_GAIN, a tie, and is
# dropped. 5 wins of 5 nonzero pairs is significant at pair 6; counting the
# tie as a loss would hold it to pair 8.
put score.tie 3.40 3.12 3.31 3.25 3.18 3.23 3.16 3.29
experiment "perf: one tie" variant=tie
measured
[ $rc -eq 0 ] && [ "$(measures)" = 12 ] && grep -q '^score: .*significant after 6 pairs$' <<<"$out" &&
  ok "a pair that ties MIN_GAIN is dropped from the sign test" || bad "tie dropped: rc=$rc $(measures) $out"
# Wins count pairs that beat MIN_GAIN, as the keep rule does, so they explain
# the verdict: "gain below MIN_GAIN" beat its reference in every pair, by 0.2,
# yet wins none and was reverted. The pair gain stays raw (+0.2). The tie with
# MIN_GAIN is no win either.
out=$(ex report)
[ "$(rep_row 'perf: gain below MIN_GAIN' | cut -d' ' -f2-)" = "+0.2 0/5" ] &&
  [ "$(rep_row 'perf: one tie' | cut -d' ' -f2-)" = "+0.5 5/6" ] &&
  grep -q '^wins: .*(MIN_GAIN subtracted' <<<"$out" && grep -q '^pair gain: .*(MIN_GAIN not subtracted)' <<<"$out" &&
  ok "report: wins count only pairs past MIN_GAIN; pair gain stays raw" || bad "MIN_GAIN report: $out"

# MAIN_DIRECTION=higher, and mem as a constant guard with limit 0.5.
git switch --quiet main
rm "$SEQ_DIR/score.dec0"
sed -i.bak 's/^MAIN_DIRECTION=lower$/MAIN_DIRECTION=higher/' "$d/auto-research.conf" && rm "$d/auto-research.conf.bak"
git add -A && git commit --quiet -m "higher conf"
fresh_start
[ $rc -eq 0 ] || bad "higher start rc=$rc $out"
experiment "perf: score up" variant=h1 score=2.0
measured
[ $rc -eq 0 ] && [ "$(measures)" = 4 ] && [ "$(tr_ Verdict)" = kept ] &&
  ok "higher: a constant score that rises past MIN_GAIN is kept" || bad "higher up: rc=$rc $(measures) $out"
experiment "perf: score down" variant=h2 score=1.5
measured
[ $rc -eq 1 ] && [ "$(verdict)" = "reverted (score gain -0.5 not past MIN_GAIN 0.3)" ] &&
  ok "higher: a constant score that falls is reverted" || bad "higher down: rc=$rc $(verdict) $out"
experiment "perf: a little more mem" variant=g1 score=2.5 mem=100.4
measured
[ $rc -eq 0 ] && [ "$(measures)" = 4 ] && [ "$(tr_ Verdict)" = kept ] &&
  ok "a constant guard within its nonzero limit passes on two pairs" || bad "guard within: rc=$rc $(measures) $out"
experiment "perf: much more mem" variant=g2 score=3.0 mem=101.4
measured
[ $rc -eq 1 ] && [ "$(measures)" = 4 ] && grep -q 'guard mem regressed by 1, limit 0.5' <<<"$(verdict)" &&
  ok "a constant guard past its nonzero limit reverts on two pairs" || bad "guard past: rc=$rc $(measures) $(verdict) $out"

# higher, noisy: every pair gains 0.5, less MIN_GAIN 0.3; kept at 5 pairs.
git switch --quiet main
# shellcheck disable=SC2086
put score.dec0 $B
: >"$measure_log"
MEASURE_LOG=$measure_log fresh_start
[ $rc -eq 0 ] || bad "higher noisy start rc=$rc $out"
put score.hn 4.20 4.12 4.31 4.25 4.18 4.23 4.16 4.29
experiment "perf: noisy score up" variant=hn
measured
[ $rc -eq 0 ] && [ "$(measures)" = 10 ] && grep -q '^score: .*significant after 5 pairs$' <<<"$out" &&
  ok "higher: noisy gains past MIN_GAIN are kept" || bad "higher noisy: rc=$rc $(measures) $out"
out=$(ex report)
[ "$(rep_row 'perf: noisy score up')" = "4.20 +0.5 5/5" ] && grep -q '^score: total gain 0.5 over 1 kept experiment (' <<<"$out" &&
  ok "report: a higher-is-better gain is positive" || bad "higher report: $out"

# Large decimal values: 9000000.3 - 8999999.7 is 0.6000000015 after rounding
# to 10 significant digits, which beat MIN_GAIN 0.6. The gain is exactly 0.6,
# a tie, so it is reverted.
git switch --quiet main
sed -i.bak 's/^MIN_GAIN=0.3$/MIN_GAIN=0.6/' "$d/auto-research.conf" && rm "$d/auto-research.conf.bak"
echo 8999999.7 >score
echo big0 >variant
echo tracked >.env
echo tracked >'g[x]'  # a file name git would read as a glob
mkdir sub && echo tracked >sub/f && echo tracked >sub/g
git add -A && git commit --quiet -m "large decimal conf"
fresh_start
[ $rc -eq 0 ] || bad "large decimal start rc=$rc $out"
experiment "perf: gain of exactly MIN_GAIN, large values" variant=big score=9000000.3
measured
[ $rc -eq 1 ] && [ "$(verdict)" = "reverted (score gain 0.6 not past MIN_GAIN 0.6)" ] &&
  ok "a large decimal gain of exactly MIN_GAIN is reverted" || bad "large decimal tie: rc=$rc $(verdict) $out"
# The experiment printed in exponent form carries two decimals (9000000.29),
# so the gain is 0.59; read as zero decimals it would round to 0.6 or 1.
experiment "perf: gain just under MIN_GAIN, exponent form" variant=bige score=9.00000029e6
measured
[ $rc -eq 1 ] && [ "$(verdict)" = "reverted (score gain 0.59 not past MIN_GAIN 0.6)" ] &&
  ok "an exponent-form value keeps its decimals" || bad "exponent decimals: rc=$rc $(verdict) $out"

# The experiment stops tracking .env and ignores it, and a local .env exists:
# checking the reference out would overwrite it, and restoring the experiment
# would delete it. run must refuse before touching it.
git rm --quiet .env
echo .env >>.gitignore
experiment "perf: untrack .env" variant=ign
echo secret >.env
code run
[ $rc -eq 2 ] && grep -q 'reference tracks .env' <<<"$out" && [ "$(cat .env 2>/dev/null)" = secret ] && [ "$(cat variant)" = ign ] &&
  ok "an ignored file where the reference tracks one is refused and kept" || bad "ignored collision rc=$rc $(cat .env 2>/dev/null) $out"
rm -f .env
code revert "ignored collision"
[ $rc -eq 1 ] || bad "ignored collision revert rc=$rc $out"
# A tracked file the experiment turns into a directory of tracked files is not
# a local file in the way: the checkout swaps it.
git rm --quiet .env
mkdir .env && echo x >.env/x
experiment "perf: .env becomes a directory" variant=dir
# An ignored file inside that directory would be deleted by the checkout.
echo .env/secret >>.git/info/exclude
echo secret >.env/secret
code run
[ $rc -eq 2 ] && grep -q 'reference tracks .env' <<<"$out" && [ "$(cat .env/secret 2>/dev/null)" = secret ] &&
  ok "an ignored file in a directory the reference replaces is refused and kept" || bad "ignored file in dir rc=$rc $out"
[ ! -d .env ] || rm -f .env/secret
measured
[ $rc -eq 1 ] && ! grep -q 'reference tracks' <<<"$out" && [ "$(verdict)" = "reverted (score gain 0 not past MIN_GAIN 0.6)" ] &&
  ok "a file that became a tracked directory is not refused" || bad "file to dir rc=$rc $out"
# The reference tracks g[x], the experiment tracks gx instead, and a local g[x]
# exists. Read as a glob, g[x] matches the tracked gx and not itself, so it
# would pass.
git rm --quiet -- ':(literal)g[x]'
echo x >gx
experiment "perf: g[x] becomes gx" variant=glob
printf '%s\n' 'g\[x\]' >>.git/info/exclude
echo mine >'g[x]'
code run
[ $rc -eq 2 ] && grep -Fq 'reference tracks g[x]' <<<"$out" && [ "$(cat 'g[x]' 2>/dev/null)" = mine ] &&
  ok "a reference path is matched literally, not as a glob" || bad "glob collision rc=$rc $(cat 'g[x]' 2>/dev/null) $out"
rm -f 'g[x]'
: >.git/info/exclude  # else the g[x] directory below is ignored too
code revert "glob collision"
[ $rc -eq 1 ] || bad "glob collision revert rc=$rc $out"
# g[x] becomes a directory of tracked files, and an ignored gx exists. Read as
# a glob, g[x] would find gx as an untracked file inside it and refuse.
git rm --quiet -- ':(literal)g[x]'
mkdir 'g[x]' && echo f >'g[x]/f'
experiment "perf: g[x] becomes a directory" variant=gdir
echo gx >>.git/info/exclude
echo mine >gx
measured
[ $rc -eq 1 ] && ! grep -q 'reference tracks' <<<"$out" && [ "$(cat gx)" = mine ] &&
  ok "a directory's untracked files are matched literally" || bad "glob dir rc=$rc $out"
rm -f gx
# The reference tracks sub/f and sub/g; the experiment drops them and an ignored local
# file sub sits where the reference's directory goes.
git rm --quiet -r sub
experiment "perf: drop sub" variant=anc
echo sub >>.git/info/exclude
echo mine >sub
before=$(git rev-parse HEAD)
code run
[ $rc -eq 2 ] && grep -q 'reference tracks sub,' <<<"$out" && [ "$(cat sub 2>/dev/null)" = mine ] &&
  [ "$(git rev-parse HEAD)" = "$before" ] && [ "$(cat variant)" = anc ] &&
  ok "a local file where the reference has a directory is refused and kept" || bad "ancestor collision rc=$rc $(cat sub 2>/dev/null) $out"

rm -f sub
code revert "ancestor collision"
[ $rc -eq 1 ] || bad "ancestor collision revert rc=$rc $out"
# The experiment turns the file mod into a submodule (a gitlink; the empty
# directory is an uninitialised submodule, so the tree is clean). The reference
# checkout would not switch it, so run refuses before measuring. mod joins the
# revert commit, which stays settled, so the reference tracks it.
echo m >mod
git add mod && git commit --quiet --amend --no-edit
git rm --quiet mod
mkdir mod
git update-index --add --cacheinfo "160000,$(git rev-parse HEAD),mod"
# A new submodule too, which diff.ignoreSubmodules=all would hide from a plain
# git diff (the type change it would not).
mkdir newsub
git update-index --add --cacheinfo "160000,$(git rev-parse HEAD),newsub"
experiment "perf: mod becomes a submodule" variant=submod
before=$(git rev-parse HEAD)
git config diff.ignoreSubmodules all
measured
[ $rc -eq 2 ] && grep -q 'the experiment changes submodule mod newsub,' <<<"$out" && [ "$(measures)" = 0 ] &&
  [ "$(git rev-parse HEAD)" = "$before" ] && [ -z "$(git status --porcelain)" ] &&
  ok "an experiment that changes a submodule is refused before measuring" || bad "submodule rc=$rc $(measures) $out"

# --- SETUP_CMD: untracked state per tree -----------------------------------
# deps is a tracked lockfile, node_mods the ignored install it makes. The
# experiment drops the dependency nock, which the reference still imports.
git switch --quiet main
git config --unset diff.ignoreSubmodules
unset SEQ_DIR
setup_conf() { # $1 = SETUP_CMD
  cat >"$d/auto-research.conf" <<EOF
NAME=demo
MAIN_METRIC=deps
MAIN_DIRECTION=lower
MIN_GAIN=0
GUARDS=""
SETUP_CMD='$1'
CHECK_CMD='[ -z "\${CHECK_LOG:-}" ] || echo check >>"\$CHECK_LOG"; for m in \$(cat imports); do test -f "node_mods/\$m"; done'
EOF
}
# Logs "setup", edits the tracked file .gitignore on the SETUP_TOUCH_AT-th setup
# when set, stages everything with SETUP_STAGE, takes the index lock with
# SETUP_LOCK, makes the tracked file deps stat-dirty with SETUP_RESTAT, fails
# on the SETUP_FAIL_AT-th, then installs deps.
# shellcheck disable=SC2016 # expanded by the runner's bash -c, not here
install_cmd='[ -z "${CHECK_LOG:-}" ] || echo setup >>"$CHECK_LOG"; sleep "${SETUP_SLEEP:-0}"; [ -z "${SETUP_TOUCH_AT:-}" ] || [ "$(grep -cx setup "$CHECK_LOG")" != "$SETUP_TOUCH_AT" ] || echo touched >>.gitignore; [ -z "${SETUP_STAGE:-}" ] || git add -A; [ -z "${SETUP_RESTAT:-}" ] || touch -t 200001010000 deps; [ -z "${SETUP_LOCK:-}" ] || touch .git/index.lock; [ -z "${SETUP_FAIL_AT:-}" ] || [ "$(grep -cx setup "$CHECK_LOG")" != "$SETUP_FAIL_AT" ] || exit 1; rm -rf node_mods; mkdir node_mods; for m in $(cat deps); do touch "node_mods/$m"; done'
log_line() { sed -n "$1p" "$check_log"; }
setup_count() { grep -cx setup "$check_log" || true; }

# Empty SETUP_CMD: nothing is set up, as before. With the experiment's
# dependencies installed, the reference cannot find nock: exit 5.
setup_conf ""
echo node_mods >>.gitignore
echo "a b nock" >deps
echo "a b nock" >imports
echo nodeps >variant
git add -A && git commit --quiet -m "setup conf, empty"
rm -rf node_mods && mkdir node_mods && touch node_mods/a node_mods/b node_mods/nock
: >"$check_log"
CHECK_LOG=$check_log fresh_start
[ $rc -eq 0 ] && [ "$(checks)" = 1 ] && [ "$(log_line 1)" = check ] && ! grep -q '^setup' <<<"$out" ||
  bad "empty SETUP_CMD start rc=$rc $(cat "$check_log") $out"
experiment "perf: drop nock, no setup" variant=nonock deps="a b" imports="a b"
rm node_mods/nock
measured
[ $rc -eq 5 ] && grep -q 'cannot find module nock' <<<"$out" && grep -q 'measure.sh exited 1 on pair 1/8, reference' <<<"$out" &&
  [ "$(checks)" = 1 ] && [ "$(log_line 1)" = check ] && ! grep -q '^setup' <<<"$out" && [ -z "$(tr_ Verdict)" ] &&
  ok "empty SETUP_CMD sets nothing up: the reference misses a dependency only the experiment dropped" || bad "empty SETUP_CMD rc=$rc $(cat "$check_log") $out"
code revert "no setup"
[ $rc -eq 1 ] || bad "no setup revert rc=$rc $out"

# With SETUP_CMD, a fresh checkout (no node_mods) starts: setup runs before
# the check, which needs the install, and its time is not counted.
git switch --quiet main
setup_conf "$install_cmd"
git add -A && git commit --quiet -m "setup conf"
rm -rf node_mods
: >"$check_log"
SETUP_SLEEP=1 CHECK_LOG=$check_log fresh_start
[ $rc -eq 0 ] && [ "$(log_line 1)" = setup ] && [ "$(log_line 2)" = check ] && [ "$(setup_count)" = 1 ] &&
  grep -q '\(^\|;\)deps=3\(;\|$\)' <<<"$(tr_ Metric)" &&
  ok "start runs SETUP_CMD before CHECK_CMD on a fresh checkout" || bad "setup start rc=$rc $(cat "$check_log") $(tr_ Metric) $out"
grep -Eq 'took about 0\.[0-9] s and the check 0\.[0-9] s; setup took 1\.[0-9] s' <<<"$out" &&
  grep -Eq 'Expected cost per experiment: about ([5-9]|[1-9][0-9]+) s \(1 check, 5 setups, 4 measurements\)' <<<"$out" &&
  ok "start leaves SETUP_CMD's time out of the measurement and check times, and counts it in the cost" || bad "setup time counted: $out"

# Each side is measured with its own install: 3 deps against 2, kept after two
# pairs. Setup runs before the check, then after each of the 4 swaps.
experiment "perf: drop nock" variant=nonock deps="a b" imports="a b"
measured
[ $rc -eq 0 ] && [ "$(tr_ Samples | cut -d';' -f1)" = "deps=3/2,3/2" ] && [ "$(log_line 1)" = setup ] && [ "$(log_line 2)" = check ] &&
  [ "$(setup_count)" = 5 ] && [ -f node_mods/a ] && [ -f node_mods/b ] && [ ! -e node_mods/nock ] && [ -z "$(git status --porcelain)" ] &&
  ok "SETUP_CMD after every swap measures a dependency removal on both sides" || bad "setup run rc=$rc $(setup_count) setups $(tr_ Samples) $out"

# A failing SETUP_CMD stops with exit 6 and records nothing: before the check
# (which never runs), on the reference (restored from the swap), and back on
# the experiment.
experiment "perf: drop b" variant=nob deps="a" imports="a"
for at in 1 2 3; do
  case $at in 1) where="the experiment" ;; 2) where="pair 1/8, reference" ;; 3) where="pair 1/8, back to the experiment" ;; esac
  : >"$check_log"
  SETUP_FAIL_AT=$at CHECK_LOG=$check_log code run
  [ $rc -eq 6 ] && grep -Fq "SETUP_CMD failed on $where; nothing recorded" <<<"$out" && [ -z "$(tr_ Verdict)" ] &&
    [ "$(cat variant)" = nob ] && [ -z "$(git status --porcelain)" ] && [ ! -e .git/auto-research-swap ] &&
    { [ $at != 1 ] || ! grep -qx check "$check_log"; } &&
    ok "a SETUP_CMD failing on $where records nothing and leaves the experiment checked out" ||
    bad "setup fail at $at rc=$rc $(cat variant) $(git status --porcelain) $(cat "$check_log") $out"
done
# A SETUP_CMD that edits a tracked file and then fails puts the tracked files
# back wherever it fails: before the first swap and back on the experiment
# itself, on the reference through the EXIT trap that restores the experiment.
for at in 1 2 3; do
  case $at in 1) where="the experiment" ;; 2) where="pair 1/8, reference" ;; 3) where="pair 1/8, back to the experiment" ;; esac
  : >"$check_log"
  SETUP_TOUCH_AT=$at SETUP_FAIL_AT=$at CHECK_LOG=$check_log code run
  [ $rc -eq 6 ] && grep -Fq "SETUP_CMD failed on $where; nothing recorded" <<<"$out" && [ -z "$(tr_ Verdict)" ] &&
    [ "$(cat variant)" = nob ] && [ -z "$(git status --porcelain)" ] && ! grep -qx touched .gitignore && [ ! -e .git/auto-research-swap ] &&
    { [ $at = 2 ] || grep -Fq "restored the tracked files it changed: .gitignore" <<<"$out"; } &&
    ok "a SETUP_CMD that edits a tracked file and fails on $where leaves the tracked files as they were" ||
    bad "setup touch+fail at $at rc=$rc $(git status --porcelain) $out"
done
# A SETUP_CMD that edits a tracked file on the reference is refused, and the
# experiment is restored.
: >"$check_log"
SETUP_TOUCH_AT=2 CHECK_LOG=$check_log code run
[ $rc -eq 2 ] && grep -q 'SETUP_CMD or measure.sh changed tracked files while measuring the reference' <<<"$out" &&
  [ -z "$(tr_ Verdict)" ] && [ "$(cat variant)" = nob ] && [ -z "$(git status --porcelain)" ] && [ ! -e .git/auto-research-swap ] &&
  ok "a SETUP_CMD that edits a tracked file on the reference records nothing" || bad "setup touch rc=$rc $(git status --porcelain) $out"
# Putting the tracked files back touches only the ones setup changed: a local
# edit to an assume-unchanged file, which the clean-tree check cannot see,
# survives.
git update-index --assume-unchanged deps
echo "a mine" >deps
: >"$check_log"
SETUP_TOUCH_AT=1 SETUP_FAIL_AT=1 CHECK_LOG=$check_log code run
[ $rc -eq 6 ] && [ "$(cat deps)" = "a mine" ] && ! grep -qx touched .gitignore &&
  ok "a SETUP_CMD failure leaves a local edit to an assume-unchanged file alone" ||
  bad "setup fail with assume-unchanged rc=$rc deps=$(cat deps) $out"
git update-index --no-assume-unchanged deps && git checkout -- deps .gitignore
# The restore runs no hooks: a failing post-checkout hook does not turn a
# restored file into a failed restore, and the reset does not run
# post-index-change, even with a tracked file's stat made stale (SETUP_RESTAT),
# which makes git diff write the index. git ignores that hook's status, so it
# logs instead, and only once setup has started: other commands in run write
# the index too.
hooks=$(mktemp -d "${TMPDIR:-/tmp}/auto-research-hooks.XXXXXX")
printf '#!/bin/sh\nexit 1\n' >"$hooks/post-checkout" && chmod +x "$hooks/post-checkout"
# shellcheck disable=SC2016 # $CHECK_LOG is expanded when the hook runs
printf '#!/bin/sh\n! grep -qx setup "$CHECK_LOG" || echo ran >>"%s/index-hook.log"\n' "$hooks" >"$hooks/post-index-change" && chmod +x "$hooks/post-index-change"
git config core.hooksPath "$hooks"
: >"$check_log"
SETUP_RESTAT=1 SETUP_TOUCH_AT=1 SETUP_FAIL_AT=1 CHECK_LOG=$check_log code run
git config --unset core.hooksPath
[ $rc -eq 6 ] && grep -Fq 'restored the tracked files it changed: .gitignore' <<<"$out" && ! grep -qx touched .gitignore &&
  ok "a failing post-checkout hook does not stop SETUP_CMD's changes being put back" || bad "setup restore with hook rc=$rc $out"
[ ! -s "$hooks/index-hook.log" ] && ok "the restore's reset runs no post-index-change hook" || bad "post-index-change ran: $(cat "$hooks/index-hook.log")"
rm -rf "$hooks"
# A plain SETUP_CMD failure that changed nothing does not touch the index, so
# a held index lock does not turn it into a failed restore.
touch .git/index.lock
: >"$check_log"
SETUP_FAIL_AT=1 CHECK_LOG=$check_log code run
rm -f .git/index.lock
[ $rc -eq 6 ] && grep -Fq 'SETUP_CMD failed on the experiment; nothing recorded' <<<"$out" &&
  ok "a SETUP_CMD failure that changed nothing ignores a held index lock" || bad "setup fail with lock rc=$rc $out"
# When the tracked files cannot be put back, the failure says so and how to
# recover.
: >"$check_log"
SETUP_TOUCH_AT=1 SETUP_LOCK=1 SETUP_FAIL_AT=1 CHECK_LOG=$check_log code run
[ $rc -eq 6 ] && grep -Fq 'after changing tracked files, and they could not be restored; nothing recorded. Run: git reset --hard HEAD' <<<"$out" &&
  ok "a SETUP_CMD failure whose changes cannot be put back says how to recover" || bad "setup restore fail rc=$rc $out"
rm -f .git/index.lock && git checkout -- .gitignore
# The same when the index resets but the checkout fails: a required smudge
# filter that fails.
git config filter.boom.clean cat && git config filter.boom.smudge false && git config filter.boom.required true
echo '.gitignore filter=boom' >>.git/info/attributes
: >"$check_log"
SETUP_TOUCH_AT=1 SETUP_FAIL_AT=1 CHECK_LOG=$check_log code run
git config --remove-section filter.boom && sed -i.bak '/filter=boom/d' .git/info/attributes && rm .git/info/attributes.bak && git checkout -- .gitignore
[ $rc -eq 6 ] && grep -Fq 'after changing tracked files, and they could not be restored' <<<"$out" && ! grep -q 'restored the tracked files' <<<"$out" &&
  ok "a SETUP_CMD failure whose checkout back fails says so, not that it restored" || bad "setup checkout fail rc=$rc $out"
: >"$check_log"
measured
[ $rc -eq 0 ] && [ "$(tr_ Samples | cut -d';' -f1)" = "deps=2/1,2/1" ] && ok "the run after a SETUP_CMD failure measures normally" || bad "after setup fail rc=$rc $(tr_ Samples) $out"

# SETUP_CMD is part of the conf, so changing it mid-run is refused like any
# other conf edit.
experiment "perf: change the setup mid-run" variant=newsetup
sed -i.bak "s/^SETUP_CMD=.*/SETUP_CMD='true'/" "$d/auto-research.conf" && rm "$d/auto-research.conf.bak"
git add -A && git commit --quiet --amend --no-edit
code run
[ $rc -eq 3 ] && grep -q 'protected files changed' <<<"$out" && grep -q 'auto-research.conf' <<<"$out" &&
  ok "an experiment that changes SETUP_CMD is refused" || bad "SETUP_CMD tamper rc=$rc $out"
git reset --quiet --hard HEAD~1

# A failing SETUP_CMD in start exits 6 before the check, makes no branch and
# commits nothing.
git switch --quiet main
head=$(git rev-parse HEAD)
: >"$check_log"
SETUP_FAIL_AT=1 CHECK_LOG=$check_log fresh_start
[ $rc -eq 6 ] && grep -Fq 'SETUP_CMD failed on the current code; nothing recorded' <<<"$out" && ! grep -qx check "$check_log" &&
  [ "$(git branch --show-current)" = main ] && [ "$(git rev-parse HEAD)" = "$head" ] &&
  ok "a SETUP_CMD failing in start records nothing" || bad "setup fail in start rc=$rc $(git branch --show-current) $out"
# One that edits a tracked file before failing in start leaves it as it was.
: >"$check_log"
SETUP_TOUCH_AT=1 SETUP_FAIL_AT=1 CHECK_LOG=$check_log fresh_start
[ $rc -eq 6 ] && grep -Fq 'SETUP_CMD failed on the current code; nothing recorded; restored the tracked files it changed: .gitignore' <<<"$out" &&
  [ "$(git branch --show-current)" = main ] && [ "$(git rev-parse HEAD)" = "$head" ] && [ -z "$(git status --porcelain)" ] && ! grep -qx touched .gitignore &&
  ok "a SETUP_CMD that edits a tracked file and fails in start leaves it as it was" || bad "setup touch+fail in start rc=$rc $(git status --porcelain) $out"
# One that stages a local untracked file (start allows them) and fails leaves
# the file on disk and untracked.
echo mine >mine.txt
: >"$check_log"
SETUP_STAGE=1 SETUP_FAIL_AT=1 CHECK_LOG=$check_log fresh_start
[ $rc -eq 6 ] && [ "$(cat mine.txt 2>/dev/null)" = mine ] && [ "$(git status --porcelain)" = "?? mine.txt" ] &&
  ok "a SETUP_CMD that stages a local untracked file and fails in start leaves the file in place" ||
  bad "setup stage+fail in start rc=$rc $(git status --porcelain) $out"
rm -f mine.txt

echo "repo left at $repo"
[ $fails -eq 0 ] && echo "all passed" || { echo "$fails failed"; exit 1; }
