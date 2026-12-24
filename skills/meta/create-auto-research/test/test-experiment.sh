#!/usr/bin/env bash
# Self-check for template/experiment.sh. Builds a throwaway repo whose metric is
# the number in a file, then walks keep, noise-revert, guard-revert (stopping
# after one measurement), re-profile hint, tampering, checks-adjusted, the
# report, the state checks, and per-run limit-0 guard judgment.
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
[ -z "${MEASURE_LOG:-}" ] || echo run >>"$MEASURE_LOG"
# a *_seq file holds one value per run, picked by the run number MEASURE_LOG counts
nth() { sed -n "$(wc -l <"$MEASURE_LOG" | tr -d ' ')p" "$1"; }
if [ -f score_seq ]; then echo "score=$(nth score_seq)"; else echo "score=$(cat score)"; fi
# trigger files, committed by a test, make measuring misbehave on purpose
[ ! -f dup ] || echo "score=1"
[ ! -f gen ] || echo x >generated
[ ! -f move ] || git commit --quiet --allow-empty -m moved
if [ -f calls_seq ]; then echo "calls=$(nth calls_seq)"
elif [ ! -f nocalls ]; then echo "calls=$(cat calls)"; fi
if [ -f tests_seq ]; then echo "tests=$(nth tests_seq)"
elif [ -f tests ]; then echo "tests=$(cat tests)"; fi
[ ! -f mem ] || echo "mem=$(cat mem)"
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
# start names its branch to the second, so a start finishing in the same second
# as the last one dies on an existing branch. Wait for the next second first.
fresh_start() {
  while [ "$(date +%s)" = "${last_start:-}" ]; do sleep 0.2; done
  code start
  last_start=$(date +%s)
}

measure_log=$(mktemp "${TMPDIR:-/tmp}/auto-research-measures.XXXXXX")
runs_measured() { wc -l <"$measure_log" | tr -d ' '; }

out=$(ex calibrate 3 2>/dev/null)
grep -q 'suggested: RUNS=1 NOISE=0' <<<"$out" && ok "calibrate: constant metric needs 1 run" || bad "calibrate: $out"

touch broken
code calibrate 3
[ $rc -eq 4 ] && ok "calibrate runs the checks first" || bad "calibrate checks rc=$rc $out"
rm broken

experiment "tmp: no guard metric" nocalls=1
code calibrate 3
r1=$rc o1=$out
code start
[ $r1 -eq 5 ] && grep -q 'never printed calls' <<<"$o1" && [ $rc -eq 5 ] && grep -q 'never printed calls' <<<"$out" &&
  [ "$(git branch --show-current)" = main ] && ok "missing guard metric refused by calibrate and start" || bad "nocalls r1=$r1 rc=$rc $o1 $out"
git reset --quiet --hard HEAD~1

# Large values that differ by little: a sum of squares loses the spread.
experiment "tmp: large close scores" score_seq="$(printf '%s\n' 1000000001 1000000002 1000000003)"
: >"$measure_log"; set +e; out=$(MEASURE_LOG=$measure_log ex calibrate 3 2>&1); set -e
grep -q 'suggested: RUNS=5 NOISE=0.8944' <<<"$out" && ok "calibrate keeps the spread of large close values" || bad "calibrate large: $out"
printf '%s\n' 1 1e999 2 >score_seq && git commit --quiet -am "tmp: infinite score"
: >"$measure_log"; set +e; out=$(MEASURE_LOG=$measure_log ex calibrate 3 2>&1); rc=$?; set -e
[ $rc -eq 5 ] && [ "$(grep -c "^error:" <<<"$out")" = 1 ] && grep -q "error: score printed 1e999" <<<"$out" && ok "calibrate refuses a non-finite sample with one error" || bad "calibrate inf: rc=$rc $out"
# Finite samples whose plain sum overflows (so a sum-based mean is inf) but
# whose mean, taken as offsets from the first sample, is finite. Their squared
# deviations still overflow, so the error must name that finite mean. The
# stddev's spelling is not matched: gawk prints +inf where BSD awk prints inf.
printf '%s\n' 1e308 1.7e308 1.7e308 >score_seq && git commit --quiet -am "tmp: overflowing scores"
: >"$measure_log"; set +e; out=$(MEASURE_LOG=$measure_log ex calibrate 3 2>&1); rc=$?; set -e
[ $rc -eq 5 ] && grep -q "error: score has mean [0-9.e+]*, stddev" <<<"$out" && ! grep -q "suggested:" <<<"$out" &&
  ok "calibrate refuses finite samples whose stddev overflows" || bad "calibrate overflow: rc=$rc $out"
# A mean of exactly DBL_MAX is finite, but its 15-digit form, which run would
# store, reads back as inf. Calibrate must refuse it as run does, for each sign.
for sign in "" -; do
  printf -- "${sign}1.7976931348623157e308\n%.0s" 1 2 3 >score_seq && git commit --quiet -am "tmp: ${sign}DBL_MAX scores"
  : >"$measure_log"; set +e; out=$(MEASURE_LOG=$measure_log ex calibrate 3 2>&1); rc=$?; set -e
  [ $rc -eq 5 ] && grep -q "error: score has mean" <<<"$out" && ! grep -q "suggested:" <<<"$out" &&
    ok "calibrate refuses a ${sign}DBL_MAX mean that reads back as infinite" || bad "calibrate ${sign}DBL_MAX: rc=$rc $out"
done
# A constant decimal: summing ten 0.1s is not 1, so a plain sum finds noise.
printf '0.1\n%.0s' 1 2 3 4 5 6 7 8 9 10 >score_seq && git commit --quiet -am "tmp: constant decimal"
: >"$measure_log"; set +e; out=$(MEASURE_LOG=$measure_log ex calibrate 10 2>&1); rc=$?; set -e
[ $rc -eq 0 ] && grep -q 'suggested: RUNS=1 NOISE=0$' <<<"$out" && ok "calibrate: constant decimal metric needs 1 run" || bad "calibrate decimal: rc=$rc $out"
git reset --quiet --hard HEAD~6

experiment "tmp: measuring commits" move=1
before=$(git rev-parse HEAD)
code start
[ $rc -eq 2 ] && grep -q 'HEAD moved' <<<"$out" && [ "$(git branch --show-current)" = main ] &&
  ok "start refuses a baseline measured while HEAD moved" || bad "start move: rc=$rc $out"
git reset --quiet --hard "$before~1"

fresh_start
[ $rc -eq 0 ] || bad "start rc=$rc $out"
[ "$(git log -1 --format='%(trailers:key=Verdict,valueonly)')" = baseline ] && ok "start records baseline" || bad "start"

experiment "perf: score 10 to 8" score=8
code run
[ $rc -eq 0 ] && [ "$(cat score)" = 8 ] && ok "real gain kept" || bad "keep rc=$rc $out"

experiment "perf: score 8 to 7.5" score=7.5
code run
[ $rc -eq 1 ] && [ "$(cat score)" = 8 ] && ok "gain inside noise reverted" || bad "noise rc=$rc $out"

experiment "perf: score to 6 but more calls" score=6 calls=6
: >"$measure_log"
MEASURE_LOG=$measure_log code run
[ $rc -eq 1 ] && grep -q 'guard calls regressed' <<<"$out" && [ "$(cat calls)" = 5 ] && ok "guard regression reverted" || bad "guard rc=$rc $out"
[ "$(runs_measured)" = 1 ] && grep -q 'stopped early after run 1/2' <<<"$out" &&
  case "$(git log -1 --format='%(trailers:key=Verdict,valueonly)' HEAD~1)" in "reverted (stopped early after run 1/2: guard calls regressed by 1 on run 1, limit 0)") true ;; *) false ;; esac &&
  ok "limit-0 guard regression stops after one measurement" || bad "early exit: $(runs_measured) runs, $out"

experiment "perf: tiny change" score=7.9
: >"$measure_log"
MEASURE_LOG=$measure_log code run
[ "$(runs_measured)" = 2 ] && grep -q 'needs > 1' <<<"$out" && ! grep -q 'stopped early' <<<"$out" &&
  ok "guard that holds still gets all RUNS" || bad "full runs: $(runs_measured) runs, $out"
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
[ $rc -eq 5 ] && grep -q 'ignored measure.sh line.*: score=\.$' <<<"$out" && ok "malformed number is exit 5" || bad "malformed rc=$rc $out"
code revert "malformed"
[ $rc -eq 1 ] || bad "malformed revert rc=$rc $out"

experiment "perf: inside noise" score=2.9  # kept score is 3, NOISE=1
code run
[ $rc -eq 1 ] || bad "inside noise rc=$rc $out"
git reset --quiet --hard HEAD~1   # as if the revert never ran
code run
r1=$rc o1=$out
experiment "perf: stacked" score=2
code run
[ $r1 -eq 2 ] && grep -q 'revert never happened' <<<"$o1" && [ $rc -eq 2 ] && grep -q "HEAD^ was judged reverted" <<<"$out" && ok "unfinished revert blocks the next run" || bad "unfinished revert r1=$r1 rc=$rc $o1 $out"
git reset --quiet --hard HEAD~1 && git revert --no-edit --quiet HEAD >/dev/null

experiment "perf: precise" score=1.23456789012
code run
[ $rc -eq 0 ] && grep -q 'score=1.23456789012' <<<"$(tr_ Metric)" && ok "means keep full precision" || bad "precision rc=$rc $(tr_ Metric) $out"

# gawk prints the overflowed mean as +inf where BSD awk prints inf.
experiment "perf: overflow" score=1e999
code run
[ $rc -eq 5 ] && grep -Eq 'score averaged to [+-]?inf' <<<"$out" && ok "infinite mean is exit 5" || bad "inf rc=$rc $out"
code revert "overflow"
[ $rc -eq 1 ] || bad "inf revert rc=$rc $out"

# A mean of exactly DBL_MAX stored with 15 digits reads back as inf, and
# -DBL_MAX as -inf, which would make every later gain infinite.
for sign in "" -; do
  experiment "perf: ${sign}DBL_MAX" score="${sign}1.7976931348623157e308"
  code run
  [ $rc -eq 5 ] && grep -q "score averaged to ${sign}1.79769313486232e+308, which reads back as" <<<"$out" && [ -z "$(tr_ Verdict)" ] &&
    ok "a ${sign}DBL_MAX mean that reads back as infinite is exit 5" || bad "${sign}DBL_MAX rc=$rc $out"
  code revert "${sign}DBL_MAX"
  [ $rc -eq 1 ] || bad "${sign}DBL_MAX revert rc=$rc $out"
done

experiment "perf: duplicate metric" score=1 dup=1
code run
[ $rc -eq 5 ] && grep -q 'printed twice' <<<"$out" && ok "metric printed twice is exit 5" || bad "dup rc=$rc $out"
code revert "dup"
[ $rc -eq 1 ] || bad "dup revert rc=$rc $out"

experiment "perf: generates a file" score=1 gen=1
code run
[ $rc -eq 2 ] && grep -q 'changed files during evaluation' <<<"$out" && [ -z "$(tr_ Verdict)" ] && ok "files left by measuring refused, nothing recorded" || bad "gen rc=$rc $out"
rm generated
code revert "gen"
[ $rc -eq 1 ] || bad "gen revert rc=$rc $out"

before=$(git rev-parse HEAD)
experiment "perf: moves HEAD" score=1 move=1
code run
[ $rc -eq 2 ] && grep -q 'HEAD moved during evaluation' <<<"$out" && ok "HEAD moved during evaluation refused" || bad "move rc=$rc $out"
git reset --quiet --hard "$before"

sed -i.bak 's/^MAIN_DIRECTION=lower$/MAIN_DIRECTION=Lower/' "$d/auto-research.conf"
code history
[ $rc -eq 2 ] && grep -q 'MAIN_DIRECTION must be' <<<"$out" && ok "bad direction refused" || bad "direction rc=$rc $out"
mv "$d/auto-research.conf.bak" "$d/auto-research.conf"

sed -i.bak 's/^NOISE=1$/NOISE=-1/' "$d/auto-research.conf"
code history
[ $rc -eq 2 ] && grep -q 'NOISE must be a number, 0 or more' <<<"$out" && ok "negative NOISE refused" || bad "negative noise rc=$rc $out"
mv "$d/auto-research.conf.bak" "$d/auto-research.conf"

git switch --quiet main
echo 1 >broken
code start
[ $rc -eq 4 ] && [ "$(git branch --show-current)" = main ] && ok "failed start leaves you on your branch" || bad "start fail rc=$rc branch=$(git branch --show-current)"
rm broken

# Per-run judgment of limit-0 guards: a fresh run over RUNS=3 with a guard of
# each direction and one with a nonzero limit.
sed -i.bak -e 's/^RUNS=2$/RUNS=3/' -e 's/^GUARDS=.*/GUARDS="calls:lower:0 tests:higher:0 mem:lower:2"/' "$d/auto-research.conf"
rm "$d/auto-research.conf.bak"
echo 10 >tests
echo 5 >mem
git add -A && git commit --quiet -m "three guards"
fresh_start
[ $rc -eq 0 ] && ok "start with three guards" || bad "three guards start rc=$rc $out"
verdict() { git log -1 --format='%(trailers:key=Verdict,valueonly)' HEAD~1; }
measured() { : >"$measure_log"; MEASURE_LOG=$measure_log code run; }

experiment "perf: calls worse on run 2 of 3" score=8 calls_seq=$'5\n6\n5'
measured
[ $rc -eq 1 ] && [ "$(runs_measured)" = 2 ] &&
  [ "$(verdict)" = "reverted (stopped early after run 2/3: guard calls regressed by 1 on run 2, limit 0)" ] &&
  ok "limit-0 regression on a middle run stops there" || bad "middle run: $(runs_measured) runs, $(verdict), $out"

# Run 1 improves calls and run 2 regresses it, so their mean equals the
# reference: the printed guard line must show run 2, not the mean.
experiment "perf: calls better, then worse" score=8 calls_seq=$'4\n6\n5' mem=6
measured
[ $rc -eq 1 ] && [ "$(runs_measured)" = 2 ] && grep -q '^guard calls: 5 -> 6 on run 2 (regressed by 1, limit 0)$' <<<"$out" &&
  ! grep -q '^guard calls: 5 -> 5' <<<"$out" && grep -q '^guard mem: 5 -> 6 (gain -1 over 2 of 3 runs; not judged)$' <<<"$out" &&
  ok "after an early stop the guard lines match the reason" || bad "early-stop guard lines: $out"
[ "$(tr_ Runs HEAD~1)" = 2/3 ] &&
  [ "$(ex history | awk -F'\t' '$3 == "perf: calls better, then worse" { print $6 }')" = 2/3 ] &&
  grep -q 'perf: calls better, then worse  \[reverted.*\]  (mean of 2/3 runs)$' <<<"$(ex report)" &&
  ok "an early stop records Runs: 2/3, shown by history and report" || bad "partial runs: Runs=$(tr_ Runs HEAD~1) $(ex history) $(ex report)"

# Two limit-0 guards regress on the stopping run; the mean hides the second one.
experiment "perf: calls and tests worse on run 2" score=8 calls_seq=$'4\n6\n5' tests_seq=$'11\n9\n10'
measured
[ $rc -eq 1 ] && [ "$(runs_measured)" = 2 ] && grep -q '^guard tests: 10 -> 9 on run 2 (regressed by 1, limit 0)$' <<<"$out" &&
  ! grep -q '^guard tests: 10 -> 10' <<<"$out" &&
  ok "every limit-0 guard that regressed on the stopping run shows that run" || bad "second regressed guard: $out"

experiment "perf: calls worse only on the last run" score=8 calls_seq=$'4\n4\n6'
measured
[ $rc -eq 1 ] && [ "$(runs_measured)" = 3 ] && [ "$(verdict)" = "reverted (guard calls regressed by 1 on run 3, limit 0)" ] &&
  grep -q '^guard calls: 5 -> 6 on run 3 (regressed by 1, limit 0)$' <<<"$out" && [ "$(tr_ Runs HEAD~1)" = 3/3 ] &&
  ok "limit-0 regression on the last run reverts though the mean improved" || bad "last run: $(runs_measured) runs, $(verdict), $out"

experiment "perf: fewer tests pass" score=8 tests=9
measured
[ $rc -eq 1 ] && [ "$(runs_measured)" = 1 ] &&
  [ "$(verdict)" = "reverted (stopped early after run 1/3: guard tests regressed by 1 on run 1, limit 0)" ] &&
  ok "higher-is-better limit-0 guard stops on a drop" || bad "higher guard: $(runs_measured) runs, $(verdict), $out"

experiment "perf: more tests, a little more mem" score=8 tests=11 mem=6
measured
[ $rc -eq 0 ] && [ "$(runs_measured)" = 3 ] && ! grep -q 'stopped early' <<<"$out" &&
  ok "a rise in a higher guard and a regression within a nonzero limit take all RUNS" || bad "no early stop: rc=$rc $(runs_measured) runs, $out"

# A kept reference stores calls rounded to 15 digits; the same raw value on a
# later run must not read as a regression.
experiment "perf: calls with 17 significant digits" score=6 calls=0.30000000000000004
measured
experiment "perf: score only" score=4
measured
[ $rc -eq 0 ] && [ "$(runs_measured)" = 3 ] && ok "a guard value past 15 digits matches its rounded reference" || bad "rounding: rc=$rc $(runs_measured) runs, $out"

# A constant guard must average to the value one run of it rounds to, or the
# per-run limit-0 check sees a regression in a guard that never changed.
experiment "perf: calls constant at 0.1000000000000015" score=2.5 calls=0.1000000000000015
measured
experiment "perf: score only, calls unchanged" score=1
measured
[ $rc -eq 0 ] && [ "$(runs_measured)" = 3 ] && ok "a constant guard's mean equals its single-run value" || bad "constant mean: rc=$rc $(runs_measured) runs, $out"

[ "$(tr_ Runs "$(git log -1 --format=%H --grep='^Verdict: baseline$')")" = 3/3 ] && ! grep -q 'mean of 3/3' <<<"$(ex report)" &&
  ok "full records say Runs: 3/3 and report does not flag them" || bad "full runs: $(ex report)"

# Records written before the Runs trailer existed still list and report.
git switch --quiet -c old-records main
git commit --quiet --allow-empty -m "auto-research(demo): baseline" --trailer "Auto-Research: demo" --trailer "Verdict: baseline" --trailer "Metric: score=10" --trailer "Metric: calls=5"
git commit --quiet --allow-empty -m "perf: old" --trailer "Auto-Research: demo" --trailer "Verdict: kept" --trailer "Metric: score=7" --trailer "Metric: calls=5"
code report
r1=$rc o1=$out
code history
[ $r1 -eq 0 ] && grep -q 'score: 10 -> 7' <<<"$o1" && ! grep -q 'mean of' <<<"$o1" && [ $rc -eq 0 ] &&
  [ "$(printf '%s\n' "$out" | awk -F'\t' '$3 == "perf: old" { print NF ":" $6 }')" = "6:" ] &&
  ok "records without a Runs trailer still list and report" || bad "old records r1=$r1 rc=$rc $o1 $out"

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
# about 1.5 KB reasons sit under one kept record, and the test checks that
# each helper's git log prints over 128 KiB (twice the largest pipe buffer,
# for margin). fast-import makes them
# instantly.
git switch --quiet main
fresh_start
[ $rc -eq 0 ] || bad "long history start rc=$rc $out"
start=$(git rev-parse HEAD)
branch=$(git symbolic-ref HEAD)
metrics=$(git log -1 --format=%B | grep '^Metric: ')
pad=$(printf 'guard calls regressed by 1 on run 1, limit 0; %.0s' $(seq 32))
for ((i = 1; i <= 101; i++)); do
  if [ $i -le 100 ]; then v="reverted (filler $i: $pad)"; else v=kept; fi
  printf 'commit %s\ncommitter test <test@example.com> 1700000000 +0000\ndata <<EOM\nperf: filler %d\n\nAuto-Research: demo\nVerdict: %s\n%s\nEOM\n' "$branch" "$i" "$v" "$metrics"
  [ $i -gt 1 ] || printf 'from %s^0\n' "$branch"
  echo
done | git fast-import --quiet
# Same --format and --grep as ref_metrics and streak_hint in experiment.sh;
# keep the formats in sync.
ref_bytes=$(git log --format="%(trailers:key=Verdict,valueonly,separator=%x3B)%x09%(trailers:key=Metric,valueonly,separator=%x3B)" --grep='^Auto-Research: demo$' "$start^..HEAD" | wc -c | tr -d ' ')
streak_bytes=$(git log --format="%(trailers:key=Verdict,valueonly,separator=%x3B)" --grep='^Auto-Research: demo$' "$start^..HEAD" | wc -c | tr -d ' ')
[ "$ref_bytes" -gt 131072 ] && [ "$streak_bytes" -gt 131072 ] &&
  ok "long history prints over 128 KiB to each helper ($ref_bytes and $streak_bytes bytes)" || bad "long history too short: ref_metrics $ref_bytes bytes, streak_hint $streak_bytes bytes"
experiment "perf: after a long run" score=1
measured
[ $rc -eq 0 ] && [ "$(tr_ Verdict)" = kept ] && ok "a run with 101 records reads its history without SIGPIPE" || bad "long history rc=$rc $out"

echo "repo left at $repo"
[ $fails -eq 0 ] && echo "all passed" || { echo "$fails failed"; exit 1; }
