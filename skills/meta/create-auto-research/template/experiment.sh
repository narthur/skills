#!/usr/bin/env bash
# Fixed auto-research runner. create-auto-research copies this file into every
# project unchanged; project specifics live in ../auto-research.conf and
# ./measure.sh. Tested by create-auto-research/test/test-experiment.sh.
# Works on macOS's bash 3.2. Results live only in git commit trailers.
set -euo pipefail

usage() {
  cat <<'EOF'
Usage: experiment.sh <command>

  calibrate [N]  Run CHECK_CMD once (exit 4 if it fails), then measure the
                 current code N times (default 10, at least 2). Prints the
                 spread of each metric, suggested RUNS and NOISE, and each
                 metric's noise@RUNS to size guard limits from. Records
                 nothing.
  start          Run CHECK_CMD, measure the baseline, and record it in an empty
                 commit on a new branch auto-research/<NAME>-<timestamp>.
                 Needs a clean tree with this skill committed. Refuses
                 (exit 2) when the checks or measuring move HEAD or leave
                 files changed.
  run            Evaluate HEAD, exactly one experiment commit on top of the
                 baseline, a kept experiment or a revert. Needs a clean tree
                 (untracked files included). Verify
                 protected files are untouched since start, run CHECK_CMD,
                 measure RUNS times, record the verdict as trailers on HEAD, and
                 revert HEAD if it lost. Stops measuring, and reverts, after
                 the first run in which a guard with limit 0 got worse;
                 the Runs trailer then shows how few runs the Metric
                 trailers average.
                 Refuses (exit 2) when an earlier verdict was reverted but its
                 revert is missing, or when the checks or measuring move HEAD
                 or leave files changed.
  revert REASON  Give up on HEAD without measuring (e.g. it breaks checks and
                 adjusting the tests would not be legitimate). Records the
                 verdict and reverts.
  history        Every recorded commit for this skill on HEAD's history
                 (baselines and experiments), oldest first, tab-separated:
                 short hash, verdict, subject, metrics (;-joined),
                 checks-adjusted, runs (measured/RUNS; fewer after an
                 early stop; empty on revert REASON records, which measure
                 nothing, and on records older than the Runs trailer).
  report         The current run against its baseline. Experiments with a
                 Checks-adjusted trailer are listed first, for human review.

Exit codes: 0 kept / ok, 1 reverted, 2 usage or state error,
3 protected files changed since start, 4 CHECK_CMD failed,
5 measure.sh failed, or a metric is missing, printed twice or not
finite (calibrate also when a metric's mean or stddev overflows).

On exit 4 there are two ways forward. If the failing test was tied to the old
implementation and behaviour is unchanged, fix the test, amend the experiment
commit with --trailer "Checks-adjusted: <what and why>", and run again.
Otherwise: experiment.sh revert "broke checks: <test>".
EOF
}

die() { echo "error: $1" >&2; exit "${2:-2}"; }

here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)
skill_dir=$(dirname "$here")
conf="$skill_dir/auto-research.conf"
[ -f "$conf" ] || die "missing $conf"
# shellcheck source=/dev/null
. "$conf"
: "${NAME:?NAME missing from auto-research.conf}"
: "${MAIN_METRIC:?MAIN_METRIC missing from auto-research.conf}"
MAIN_DIRECTION=${MAIN_DIRECTION:-lower}
RUNS=${RUNS:-5}
NOISE=${NOISE:-0}
GUARDS=${GUARDS:-}
CHECK_CMD=${CHECK_CMD:-}
PROTECT=${PROTECT:-}

# A number: digits with at most one point, at least one digit, optional exponent.
num_re='^-?([0-9]+[.]?[0-9]*|[.][0-9]+)([eE][-+]?[0-9]+)?$'
case "$MAIN_DIRECTION" in lower | higher) ;; *) die "MAIN_DIRECTION must be lower or higher, not '$MAIN_DIRECTION'" ;; esac
for spec in $GUARDS; do
  IFS=: read -r gname gdir glimit <<<"$spec"
  case "$gdir" in lower | higher) ;; *) die "guard '$spec': direction must be lower or higher" ;; esac
  [[ $glimit =~ $num_re && $glimit != -* ]] || die "guard '$spec': limit must be a number, 0 or more"
done
[[ $RUNS =~ ^[1-9][0-9]*$ ]] || die "RUNS must be a positive integer"
[[ $NOISE =~ $num_re && $NOISE != -* ]] || die "NOISE must be a number, 0 or more"

top=$(cd "$(git -C "$skill_dir" rev-parse --show-toplevel)" && pwd -P)
cd "$top"
skill_rel=${skill_dir#"$top"/}
key="Auto-Research: $NAME"

# --- metrics -------------------------------------------------------------
# A metric set is "name=value;name=value", matching the Metric trailers.

measure_once() { # $1 = run number, $2 = total runs; runs measure.sh once, prints only metric lines
  local i=$1 n=$2 out rc=0
  out=$(bash "$here/measure.sh") || rc=$?
  [ "$rc" -eq 0 ] || die "measure.sh exited $rc on run $i/$n" 5
  printf '%s\n' "$out" | awk -v i="$i" -v re="${num_re#^}" '
    $0 ~ "^[A-Za-z_][A-Za-z0-9_]*=" re {
      k = $0; sub(/=.*/, "", k)
      if (seen[k]++) { print "error: " k " printed twice in run " i > "/dev/stderr"; exit 5 }
      print; next
    }
    NF { print "ignored measure.sh line (run " i "): " $0 > "/dev/stderr" }' || die "measure.sh output rejected on run $i/$n" 5
  echo "measure run $i/$n done" >&2
}

collect() { # $1 = runs; runs measure.sh that many times, prints only metric lines
  local n=$1 i
  for ((i = 1; i <= n; i++)); do measure_once "$i" "$n"; done
}

average() { # $1 = number of runs, stdin = their metric lines; prints a metric set of means
  awk -F= -v n="$1" '
    # The mean is the first run plus the mean offset from it, so runs that all
    # print one value average to exactly that value (a plain sum can round
    # away from it), and inf - inf never makes nan.
    NF { v = $2 + 0; if (!($1 in c)) f[$1] = v; d[$1] += (v == f[$1]) ? 0 : v - f[$1]; c[$1]++ }
    END {
      for (k in c) if (c[k] != n) { print "error: " k " printed in " c[k] " of " n " runs" > "/dev/stderr"; exit 5 }
      sep = ""
      for (k in c) {
        v = sprintf("%.15g", f[k] + d[k] / c[k])
        # Rounding to 15 digits can push a mean near DBL_MAX past it, so the
        # stored text would read back as inf; check the value read back too.
        if ((v " " sprintf("%g", v + 0)) ~ /inf|nan/) { print "error: " k " averaged to " v ", which reads back as " (v + 0) > "/dev/stderr"; exit 5 }
        out = out sep k "=" v; sep = ";"
      }
      print out
    }' || exit 5
}

measure_avg() { # $1 = number of runs; prints a metric set of means
  local all
  all=$(collect "$1") || exit $?
  printf '%s\n' "$all" | average "$1"
}

val() { # $1 = metric set, $2 = name
  printf '%s\n' "$1" | tr ';' '\n' | awk -F= -v k="$2" '$1 == k { print $2; f = 1 } END { exit !f }'
}

need_metrics() { # $1 = newline-separated metric names; exit 5 unless main and every guard are there
  local m spec
  for m in "$MAIN_METRIC" $(for spec in $GUARDS; do echo "${spec%%:*}"; done); do
    printf '%s\n' "$1" | grep -Fqx -- "$m" || die "measure.sh never printed $m (got: $(printf '%s\n' "$1" | tr '\n' ' '))" 5
  done
}

gain() { # $1 = direction, $2 = reference, $3 = new; positive means better
  awk -v d="$1" -v r="$2" -v n="$3" 'BEGIN { g = (d == "higher") ? n - r : r - n; printf "%.15g\n", g }'
}

gt() { awk -v a="$1" -v b="$2" 'BEGIN { exit !(a > b) }'; }

zero_limit_regressed() { # $1 = reference set, $2 = one run's metrics; prints "name loss" for the first limit-0 guard that got worse
  local spec gname gdir glimit r n loss
  for spec in $GUARDS; do
    IFS=: read -r gname gdir glimit <<<"$spec"
    ! gt "$glimit" 0 || continue
    r=$(val "$1" "$gname") || continue
    n=$(val "$2" "$gname") || continue
    loss=$(gain lower 0 "$(gain "$gdir" "$r" "$n")")
    if gt "$loss" 0; then echo "$gname $loss"; return; fi
  done
}

# --- git state -----------------------------------------------------------

trailer() { # $1 = commit, $2 = key
  git log -1 --format="%(trailers:key=$2,valueonly,separator=%x3B)" "$1"
}

run_start() { # commit of the current run's baseline
  git log -1 --format=%H --all-match --grep="^$key\$" --grep='^Verdict: baseline$' HEAD
}

ref_metrics() { # $1 = start; metrics of the newest kept experiment or the baseline
  git log --format="%(trailers:key=Verdict,valueonly,separator=%x3B)%x09%(trailers:key=Metric,valueonly,separator=%x3B)" \
    --grep="^$key\$" "$1^..HEAD~1" |
    awk -F'\t' '!found && $1 ~ /^(kept|baseline)/ { print $2; found = 1 }' # read to EOF: an early exit can SIGPIPE git log
}

record() { # amend HEAD's message with trailers; $@ = "Key: value" pairs
  local args=() t
  for t in "$@"; do args+=(--trailer "$t"); done
  git commit --amend --no-edit --no-verify --allow-empty --quiet "${args[@]}"
}

run_checks() {
  [ -n "$CHECK_CMD" ] || return 0
  echo "check: $CHECK_CMD" >&2
  bash -c "$CHECK_CMD" >&2
}

metric_trailers() { # $1 = metric set -> one "Metric: k=v" per line
  printf '%s\n' "$1" | tr ';' '\n' | sed 's/^/Metric: /'
}

settled() { # $1 = commit; true if it is a baseline, kept, or the revert of a judged commit
  case "$(trailer "$1" Verdict)" in reverted*) return 1 ;; ?*) return 0 ;; esac
  case "$(git log -1 --format=%B "$1")" in *"This reverts commit"*) [ -n "$(trailer "$1^" Verdict)" ] ;; *) return 1 ;; esac
}

need_experiment_head() { # sets global start
  start=$(run_start)
  [ -n "$start" ] || die "no run in progress on this branch; use: experiment.sh start"
  case "$(trailer HEAD Verdict)" in reverted*) die "HEAD was judged reverted but the revert never happened; run: git revert --no-edit HEAD" ;; esac
  ! settled HEAD || die "HEAD is already settled (baseline, verdict or revert); commit the next experiment first"
  case "$(trailer HEAD^ Verdict)" in reverted*) die "HEAD^ was judged reverted but the revert never happened; move HEAD's change aside (git reset --soft HEAD^ && git stash), run git revert --no-edit HEAD, then git stash pop and commit it again" ;; esac
  settled HEAD^ || die "HEAD must be exactly one experiment commit on top of the last verdict or revert; squash, or run the earlier one first"
  ! git diff --quiet HEAD^ HEAD || die "HEAD changes nothing; commit a real change"
  [ -z "$(git status --porcelain)" ] || die "uncommitted or untracked files; commit or gitignore them first"
}

streak_hint() { # failures in a row since the last kept experiment or baseline
  local n
  n=$(git log --format="%(trailers:key=Verdict,valueonly,separator=%x3B)" --grep="^$key\$" "$start^..HEAD" |
    awk 'done { next } /^(kept|baseline)/ { done = 1; next } NF { n++ } END { print n + 0 }') # read to EOF, as in ref_metrics
  if [ "$n" -gt 0 ] && [ $((n % 3)) -eq 0 ]; then
    echo "HINT: re-profile. $n experiments in a row failed; profile again before choosing the next one."
  fi
}

# --- commands ------------------------------------------------------------

cmd_calibrate() {
  local n=${1:-10} all
  [[ $n =~ ^[0-9]+$ ]] && [ "$n" -ge 2 ] || die "calibrate needs N >= 2 to measure a spread"
  run_checks || die "CHECK_CMD fails on unchanged code; fix that before calibrating" 4
  all=$(collect "$n") || exit $?
  need_metrics "$(printf '%s\n' "$all" | cut -d= -f1 | sort -u)"
  # NOISE = 2 standard errors of the mean at the suggested RUNS (about 95%).
  printf '%s\n' "$all" | awk -F= -v main="$MAIN_METRIC" -v n="$n" '
    {
      k = $1; v = $2 + 0; x[k, ++c[k]] = v
      # Offsets from the first sample, as in average: a constant metric then
      # has a mean of exactly that value and a stddev of exactly 0.
      if (c[k] == 1) f[k] = v; else d[k] += (v == f[k]) ? 0 : v - f[k]
      if ((v "") ~ /inf|nan/) { print "error: " k " printed " $2 > "/dev/stderr"; bad = 1; exit 5 }
      if (!(k in lo) || v < lo[k]) lo[k] = v
      if (!(k in hi) || v > hi[k]) hi[k] = v
    }
    END {
      if (bad) exit 5  # exit in a main action still runs END
      for (k in c) if (c[k] != n) { print "error: " k " printed in " c[k] " of " n " runs" > "/dev/stderr"; exit 5 }
      runs = 1
      # Squared deviations from the mean, not the mean of squares minus the
      # squared mean, which cancels to 0 for large values that differ by little.
      for (k in c) {
        m[k] = f[k] + d[k] / c[k]; ss = 0
        for (i = 1; i <= c[k]; i++) ss += (x[k, i] - m[k]) ^ 2
        sd[k] = sqrt(ss / (c[k] - 1))
        # As in average: the mean run would store must not read back as inf.
        if ((m[k] " " sd[k] " " sprintf("%g", sprintf("%.15g", m[k]) + 0)) ~ /inf|nan/) { print "error: " k " has mean " m[k] ", stddev " sd[k] > "/dev/stderr"; exit 5 }
        if (sd[k] > 0) runs = 5
      }
      printf "%-24s %12s %12s %12s %12s %14s\n", "metric", "mean", "stddev", "min", "max", "noise@RUNS"
      for (k in c) printf "%-24s %12.4g %12.4g %12.4g %12.4g %14.4g\n", k, m[k], sd[k], lo[k], hi[k], 2 * sd[k] / sqrt(runs)
      print ""
      printf "suggested: RUNS=%d NOISE=%.4g\n", runs, 2 * sd[main] / sqrt(runs)
      print "Use each guard'\''s noise@RUNS as the smallest sensible guard limit."
    }'
}

cmd_start() {
  [ -z "$(git status --porcelain --untracked-files=no)" ] || die "working tree not clean"
  git ls-files --error-unmatch "$skill_rel/auto-research.conf" >/dev/null 2>&1 &&
    [ -z "$(git status --porcelain -- "$skill_rel")" ] ||
    die "commit this skill first: the protected-file check compares against git"
  local head base
  head=$(git rev-parse HEAD)
  run_checks || die "CHECK_CMD fails on unchanged code; fix that before starting" 4
  base=$(measure_avg "$RUNS") || exit $?
  [ "$(git rev-parse HEAD)" = "$head" ] || die "HEAD moved while measuring the baseline; nothing recorded"
  need_metrics "$(printf '%s\n' "$base" | tr ';' '\n' | cut -d= -f1)"
  [ -z "$(git status --porcelain)" ] || die "CHECK_CMD or measure.sh left untracked files; gitignore them, or run will refuse every experiment: $(git status --porcelain | tr '\n' ' ')"
  local branch
  branch="auto-research/$NAME-$(date +%Y%m%d-%H%M%S)"
  git switch --quiet -c "$branch"
  local trailers=() line
  while IFS= read -r line; do trailers+=("$line"); done < <(metric_trailers "$base")
  git commit --allow-empty --no-verify --quiet -m "auto-research($NAME): baseline"
  record "$key" "Verdict: baseline" "${trailers[@]}" "Runs: $RUNS/$RUNS"
  echo "branch: $branch"
  echo "baseline: $base"
}

unchanged_since() { # $1 = HEAD when evaluation began; refuse to record if checks or measuring changed anything
  [ "$(git rev-parse HEAD)" = "$1" ] || die "HEAD moved during evaluation; nothing recorded"
  [ -z "$(git status --porcelain)" ] || die "CHECK_CMD or measure.sh changed files during evaluation; nothing recorded. Gitignore or stop generating them: $(git status --porcelain | tr '\n' ' ')"
}

cmd_run() {
  need_experiment_head
  local head
  head=$(git rev-parse HEAD)
  # PROTECT is a space-separated path list: splitting is intended.
  # shellcheck disable=SC2086
  if ! git diff --quiet "$start" HEAD -- "$skill_rel" $PROTECT; then
    echo "protected files changed since the run started:" >&2
    # shellcheck disable=SC2086
    git diff --stat "$start" HEAD -- "$skill_rel" $PROTECT >&2
    exit 3
  fi
  run_checks || {
    echo "CHECK_CMD failed. See 'experiment.sh help' for the two ways forward." >&2
    exit 4
  }
  local ref new
  ref=$(ref_metrics "$start")
  [ -n "$ref" ] || die "no baseline metrics found for this run"
  # A limit-0 guard has no noise (a limit below noise@RUNS is a misconfiguration),
  # so one run where it got worse decides the verdict: stop measuring there.
  local all="" one last="" i m=0 early=""
  for ((i = 1; i <= RUNS; i++)); do
    one=$(measure_once "$i" "$RUNS") || exit $?
    all+="$one"$'\n'
    m=$i
    # Rounded like the stored reference, so digits past the 15th are not a loss
    last=$(printf '%s\n' "$one" | average 1 2>/dev/null) || last=""
    early=$(zero_limit_regressed "$ref" "$last")
    [ -z "$early" ] || break
  done
  new=$(printf '%s' "$all" | average "$m") || exit $?
  # The last run decides too: judging it on the means instead would let earlier
  # runs that happened to improve the guard hide the regression.
  local stopped=""
  [ "$m" -ge "$RUNS" ] || stopped="stopped early after run $m/$RUNS: "

  local verdict="kept" reason="" r n g spec gname gdir glimit
  echo "experiment: $(git log -1 --format=%s HEAD)"
  r=$(val "$ref" "$MAIN_METRIC") || die "baseline lacks $MAIN_METRIC" 5
  n=$(val "$new" "$MAIN_METRIC") || die "measure.sh did not print $MAIN_METRIC (got: $new)" 5
  g=$(gain "$MAIN_DIRECTION" "$r" "$n")
  if [ -n "$early" ]; then
    echo "$MAIN_METRIC: $r -> $n (gain $g over $m of $RUNS runs; not judged)"
    verdict="reverted"
    reason="${stopped}guard ${early% *} regressed by ${early#* } on run $m, limit 0"
  else
    echo "$MAIN_METRIC: $r -> $n (gain $g, needs > $NOISE)"
    if ! gt "$g" "$NOISE"; then
      verdict="reverted"
      reason="$MAIN_METRIC gain $g not past noise $NOISE"
    fi
  fi
  local loss
  for spec in $GUARDS; do
    IFS=: read -r gname gdir glimit <<<"$spec"
    r=$(val "$ref" "$gname") || die "baseline lacks guard $gname" 5
    n=$(val "$new" "$gname") || die "measure.sh did not print guard $gname" 5
    g=$(gain "$gdir" "$r" "$n")
    if [ -n "$early" ]; then
      # The means over the runs taken can hide a regression in the run that
      # stopped measuring, so each limit-0 guard that regressed shows that run.
      loss=""
      ! gt "$glimit" 0 && n=$(val "$last" "$gname") && loss=$(gain lower 0 "$(gain "$gdir" "$r" "$n")")
      if [ -n "$loss" ] && gt "$loss" 0; then
        echo "guard $gname: $r -> $n on run $m (regressed by $loss, limit 0)"
      else
        echo "guard $gname: $r -> $(val "$new" "$gname") (gain $g over $m of $RUNS runs; not judged)"
      fi
      continue
    fi
    echo "guard $gname: $r -> $n (gain $g, may lose up to $glimit)"
    loss=$(gain lower 0 "$g")
    if gt "$loss" "$glimit"; then
      verdict="reverted"
      reason="${reason:+$reason; }guard $gname regressed by $loss, limit $glimit"
    fi
  done

  unchanged_since "$head"
  local trailers=() line
  while IFS= read -r line; do trailers+=("$line"); done < <(metric_trailers "$new")
  # Metric trailers are means over this many measurements, fewer than RUNS after an early stop.
  trailers+=("Runs: $m/$RUNS")
  if [ "$verdict" = kept ]; then
    record "$key" "Verdict: kept" "${trailers[@]}"
    echo "VERDICT: kept"
    streak_hint
    exit 0
  fi
  conclude_reverted "$reason" "${trailers[@]}"
}

conclude_reverted() { # $1 = reason, rest = extra trailers
  local reason=$1
  shift
  record "$key" "Verdict: reverted ($reason)" "$@"
  git revert --no-edit --quiet HEAD || die "verdict recorded but git revert failed; revert HEAD by hand"
  echo "VERDICT: reverted ($reason)"
  streak_hint
  exit 1
}

cmd_revert() {
  [ -n "${1:-}" ] || die "usage: experiment.sh revert REASON"
  need_experiment_head
  conclude_reverted "$1"
}

history_tsv() { # $@ = extra git log args
  git log --format="%h%x09%(trailers:key=Verdict,valueonly,separator=%x3B)%x09%s%x09%(trailers:key=Metric,valueonly,separator=%x3B)%x09%(trailers:key=Checks-adjusted,valueonly,separator=%x3B)%x09%(trailers:key=Runs,valueonly,separator=%x3B)" \
    --grep="^$key\$" "$@"
}

cmd_history() { history_tsv --reverse HEAD; }

cmd_report() {
  start=$(run_start)
  [ -n "$start" ] || die "no run on this branch"
  local rows
  rows=$(history_tsv --reverse "$start^..HEAD")
  local adjusted
  adjusted=$(printf '%s\n' "$rows" | awk -F'\t' '$5 != "" { print "  " $1 "  " $3 "\n      Checks-adjusted: " $5 }')
  if [ -n "$adjusted" ]; then
    echo "Checks adjusted, review these before merging:"
    echo "$adjusted"
    echo
  fi
  printf '%s\n' "$rows" | awk -F'\t' -v main="$MAIN_METRIC" -v dir="$MAIN_DIRECTION" '
    function get(set, k,   n, a, i, kv) { n = split(set, a, ";"); for (i = 1; i <= n; i++) { split(a[i], kv, "="); if (kv[1] == k) return kv[2] } return "" }
    {
      v = get($4, main)
      if ($2 == "baseline") base = v
      d = (v == "" || base == "") ? "" : sprintf("%+.4g", (dir == "higher") ? v - base : base - v)
      split($6, rn, "/")
      partial = ($6 != "" && rn[1] != rn[2]) ? sprintf("  (mean of %s runs)", $6) : ""
      printf "%-9s %-10s %-12s %s  [%s]%s\n", $1, (v == "" ? "-" : v), d, $3, $2, partial
      if ($2 ~ /^kept/) last = v
    }
    END { if (base != "" && last != "") printf "\n%s: %s -> %s (gain %+.4g)\n", main, base, last, (dir == "higher") ? last - base : base - last }'
  echo
  echo "Merge with a merge commit, not a squash: the trailers are the only record."
}

case "${1:-help}" in
  calibrate) shift; cmd_calibrate "$@" ;;
  start) cmd_start ;;
  run) cmd_run ;;
  revert) shift; cmd_revert "$@" ;;
  history) cmd_history ;;
  report) cmd_report ;;
  help | -h | --help) usage ;;
  *) usage >&2; exit 2 ;;
esac
