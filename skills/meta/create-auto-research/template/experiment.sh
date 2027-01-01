#!/usr/bin/env bash
# Fixed auto-research runner. create-auto-research copies this file, and the
# agents' procedure next to it (./loop.md), into every project unchanged;
# project specifics live in ../auto-research.conf, ./measure.sh and
# ../SKILL.md. Tested by create-auto-research/test/test-experiment.sh.
# Works on macOS's bash 3.2. Results are git commit trailers, which the run
# itself reads, and one line per verdict in ../history.tsv, which history and
# report read and which survives any merge method, squash included.
# Design: docs/adr/0001 to 0004 (auto-research-*) in the skills repo.
set -euo pipefail
# The runner's own awk reads decimal points in the C locale: a comma-decimal
# locale makes awk read "1.3" as 1. CHECK_CMD and measure.sh keep the caller's.
awk() { LC_ALL=C command awk "$@"; }

usage() {
  cat <<'EOF'
Usage: experiment.sh <command>

  start          Run SETUP_CMD and CHECK_CMD, measure the current code 5
                 times, and record the baseline in a commit on a new branch
                 auto-research/<NAME>-<timestamp>, with history.tsv's first
                 line for the run. Prints each metric's spread and what an
                 experiment will cost. Needs a clean tree with this skill
                 committed. Refuses (exit 2) when setup, the checks or
                 measuring move HEAD or leave files changed. Warns on stderr
                 when HEAD has kept Needs-approval experiments, not rejected,
                 that origin/HEAD lacks: report will not list them.
  run            Evaluate HEAD, exactly one experiment commit on top of the
                 baseline, a kept experiment or a revert. Needs a clean tree
                 (untracked files included). Verifies protected files are
                 untouched since start and runs SETUP_CMD and CHECK_CMD once.
                 Then measures in pairs of the reference (HEAD^'s tree,
                 checked out in place and restored afterwards) and the
                 experiment, the reference first in odd pairs and second in
                 even ones. SETUP_CMD runs again after every swap, into the
                 reference and back, so each side is measured with its own
                 untracked state (dependencies, generated code). Keeps
                 HEAD when MAIN_METRIC's pair gains, less MIN_GAIN, are
                 significantly positive (one-sided sign test, 5%) and no
                 guard is significantly worse than its limit. Takes 5 to 8
                 pairs, stopping as soon as the verdict is settled. A metric
                 that was constant in start's samples is judged on two pairs
                 when both references match its recorded value and both
                 experiment samples match each other. A guard
                 with limit 0 reverts on the first pair in which it got worse.
                 Records the verdict as trailers on HEAD, and reverts HEAD if
                 it lost. Each verdict is also appended to history.tsv in
                 the commit that carries it: the verdict commit for a
                 baseline or kept experiment, the revert for a reverted
                 one. Refuses (exit 2) when an earlier verdict was
                 reverted but its revert is missing, when setup, the checks
                 or measuring move HEAD or leave files changed (staged or
                 not), when a local ignored file sits where the reference
                 tracks a file, when the experiment changes a submodule, or when an
                 earlier run was stopped with the reference checked out.
                 If committing the revert fails (exit 2), the revert and its
                 line stay staged and the message says how to commit them.
  revert REASON  Give up on HEAD without measuring (e.g. it breaks checks and
                 adjusting the tests would not be legitimate). Records the
                 verdict and reverts; the history.tsv line goes in the revert.
  reject COMMIT REASON
                 For a human reviewing a run: give up a kept experiment of
                 this skill. Reverts COMMIT and appends a line whose verdict
                 is "rejected: REASON" in the same commit, keeping the kept
                 line, so history shows both. Works on the run's branch and
                 after a squash merge, as long as COMMIT is in the repository
                 (fetch it from the run's pull request: git fetch origin
                 pull/<n>/head). Refuses, changing nothing, on a dirty tree,
                 a merge, cherry-pick, revert, rebase or git am in progress
                 (or a cherry-pick or revert sequence left over), an empty
                 REASON, a commit that is not a kept experiment of this
                 skill, one already rejected, a kept line with no id
                 (recorded before history.tsv had an id column), a local
                 untracked or ignored file at any path the revert would write
                 that HEAD does not track, or a revert that conflicts outside
                 history.tsv. Needs git 2.40 or newer.
  history        Every record in history.tsv (baselines and experiments, all
                 runs), oldest first, tab-separated: commit (the short hash
                 of a reverted or rejected experiment, '-' for a baseline or
                 kept one, whose line is inside its own commit), verdict,
                 subject, metrics (;-joined medians), checks-adjusted, measured
                 ("5 samples" or "6 pairs"; empty on revert REASON and
                 reject records, which measure nothing), needs-approval. A
                 rejected line names the experiment's commit and follows its
                 kept line. Says so on stderr when history.tsv does not exist.
  report         The newest run in history.tsv, oldest first: each one's own
                 MAIN_METRIC median, and for experiments the median of their
                 pair gains (the verdict's "median gain") and their pair wins
                 (pairs whose gain beats MIN_GAIN, as the keep rule counts).
                 The total sums the kept experiments' median pair gains, an
                 estimate, leaving out those rejected in review.
                 Listed first, for human review: kept experiments with a
                 Needs-approval trailer, then experiments with a
                 Checks-adjusted trailer, leaving out those rejected in review.

Trailers an agent adds to an experiment commit, recorded in history.tsv:
  Needs-approval: <what changes>   the change needs a human's approval
                                   before the run merges
  Checks-adjusted: <what and why>  a test was changed (see exit 4 below)

Exit codes: 0 kept / ok, 1 reverted, 2 usage or state error,
3 protected files changed since start, or the experiment edits history.tsv,
4 CHECK_CMD failed,
5 measure.sh failed, or a metric is missing, printed twice, not finite,
  past 15 significant digits, or printed on only some measurements of the same code,
6 SETUP_CMD failed. Nothing is recorded, and tracked files are put back as they
  were: the experiment's in run, the current code's in start. In run, untracked
  state may be the reference's until SETUP_CMD runs again, as the next start or
  run does first.

On exit 4 there are two ways forward. If the failing test was tied to the old
implementation and behaviour is unchanged, fix the test, amend the experiment
commit with --trailer "Checks-adjusted: <what and why>", and run again.
Otherwise: experiment.sh revert "broke checks: <test>".
EOF
}

die() { echo "error: $1" >&2; exit "${2:-2}"; }

# Fixed by the design, not configurable: see the ADR.
BASELINE_SAMPLES=5
MIN_PAIRS=5
MAX_PAIRS=8

here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)
skill_dir=$(dirname "$here")
conf="$skill_dir/auto-research.conf"
[ -f "$conf" ] || die "missing $conf"
# shellcheck source=/dev/null
. "$conf"
: "${NAME:?NAME missing from auto-research.conf}"
: "${MAIN_METRIC:?MAIN_METRIC missing from auto-research.conf}"
MAIN_DIRECTION=${MAIN_DIRECTION:-lower}
MIN_GAIN=${MIN_GAIN:-0}
GUARDS=${GUARDS:-}
CHECK_CMD=${CHECK_CMD:-}
SETUP_CMD=${SETUP_CMD:-}
PROTECT=${PROTECT:-}

# A number: digits with at most one point, at least one digit, optional exponent.
num_re='^-?([0-9]+[.]?[0-9]*|[.][0-9]+)([eE][-+]?[0-9]+)?$'
# A metric name, as measure.sh must print it.
name_re='^[A-Za-z_][A-Za-z0-9_]*$'
[[ $MAIN_METRIC =~ $name_re ]] || die "MAIN_METRIC '$MAIN_METRIC': the name must match $name_re"
case "$MAIN_DIRECTION" in lower | higher) ;; *) die "MAIN_DIRECTION must be lower or higher, not '$MAIN_DIRECTION'" ;; esac
for spec in $GUARDS; do
  IFS=: read -r gname gdir glimit <<<"$spec"
  [[ $gname =~ $name_re ]] || die "guard '$spec': the name must match $name_re"
  case "$gdir" in lower | higher) ;; *) die "guard '$spec': direction must be lower or higher" ;; esac
  [[ $glimit =~ $num_re && $glimit != -* ]] || die "guard '$spec': limit must be a number, 0 or more"
done
[[ $MIN_GAIN =~ $num_re && $MIN_GAIN != -* ]] || die "MIN_GAIN must be a number, 0 or more"

top=$(cd "$(git -C "$skill_dir" rev-parse --show-toplevel)" && pwd -P)
cd "$top"
skill_rel=${skill_dir#"$top"/}
key="Auto-Research: $NAME"
# One line per verdict, appended by this script only. It is tracked, so a
# squash merge keeps it; the skill's .gitattributes merges it with union.
hist="$skill_dir/history.tsv"
hist_rel="$skill_rel/history.tsv"

# --- metrics -------------------------------------------------------------
# A metric set is "name=value;name=value". Values are kept as measure.sh
# printed them, so a recorded value compares exactly with a later sample.

required_metrics() { # main metric and every guard, one per line
  local spec
  echo "$MAIN_METRIC"
  for spec in $GUARDS; do echo "${spec%%:*}"; done
}

# The metric names, and the label that first printed them, of each side
# measured (base in start; ref and exp in run). Sides are compared only with
# themselves: an experiment may add or drop an unjudged metric.
# shellcheck disable=SC2034 # read through ${!seen} and ${!first}
names_base="" names_ref="" names_exp="" first_base="" first_ref="" first_exp=""
measure_once() { # $1 = label for messages, $2 = side; runs measure.sh once and sets global sample to its metric set
  local label=$1 side=$2 out rc=0 m names seen first
  out=$(bash "$here/measure.sh") || rc=$?
  [ "$rc" -eq 0 ] || die "measure.sh exited $rc on $label" 5
  sample=$(printf '%s\n' "$out" | awk -v l="$label" -v re="${num_re#^}" '
    $0 ~ "^[A-Za-z_][A-Za-z0-9_]*=" re {
      p = index($0, "="); k = substr($0, 1, p - 1); v = substr($0, p + 1)
      if (seen[k]++) { print "error: " k " printed twice on " l > "/dev/stderr"; bad = 1; exit }
      # gawk prints an overflow as +inf, BSD awk as inf
      if (((v + 0) "") ~ /inf|nan/) { print "error: " k "=" v " on " l " is not finite" > "/dev/stderr"; bad = 1; exit }
      # A double holds about 15 significant digits; past that, gains are
      # compared on rounded values.
      d = v; sub(/^[-+]/, "", d); sub(/[eE].*/, "", d); sub(/\./, "", d); sub(/^0+/, "", d)
      if (length(d) > 15) { print "error: " k "=" v " on " l " has more than 15 significant digits, more than awk compares exactly; print fewer (trailing zeros count), e.g. with printf %.12g" > "/dev/stderr"; bad = 1; exit }
      out = out sep k "=" v; sep = ";"; next
    }
    NF { print "ignored measure.sh line (" l "): " $0 > "/dev/stderr" }
    END { if (bad) exit 5; print out }') || die "measure.sh output rejected on $label" 5
  for m in $(required_metrics); do
    printf '%s\n' "$sample" | tr ';' '\n' | cut -d= -f1 | grep -Fxq -- "$m" ||
      die "measure.sh never printed $m on $label (got: $sample)" 5
  done
  # Every measurement of the same code must print the same metrics.
  names=$(printf '%s\n' "$sample" | tr ';' '\n' | cut -d= -f1 | sort | tr '\n' ' ')
  seen=names_$side first=first_$side
  if [ -z "${!seen}" ]; then printf -v "$seen" '%s' "$names"; printf -v "$first" '%s' "$label"
  elif [ "$names" != "${!seen}" ]; then
    die "measure.sh printed ${names% } on $label but ${!seen% } on ${!first}; measure.sh must print the same metrics every time" 5
  fi
  echo "measured $label" >&2
}

now() { perl -MTime::HiRes=time -e 'printf "%.3f\n", time' 2>/dev/null || date +%s; }

# judge: the keep/revert rule. stdin has one "reference set<TAB>experiment set"
# line per pair measured so far. $1 = the reference's recorded metric set,
# $2 = the baseline's Spread set. Prints tab-separated lines:
#   show<TAB>text               one per judged metric, for the terminal
#   metric<TAB>name=value       the experiment's median of each metric
#   samples<TAB>name=r/e,r/e    every pair of each metric
#   verdict<TAB>keep|revert|continue<TAB>reason
# Each metric is decided at the first point that settles it, replayed from
# pair 1, so the verdict depends only on the pairs, not on earlier calls.
judge() {
  awk -F'\t' -v main="$MAIN_METRIC" -v dir="$MAIN_DIRECTION" -v mingain="$MIN_GAIN" -v guards="$GUARDS" \
    -v recorded="$1" -v spread="$2" -v minp="$MIN_PAIRS" -v maxp="$MAX_PAIRS" '
    function get(set, k,   n, a, i, p) {
      n = split(set, a, ";")
      for (i = 1; i <= n; i++) { p = index(a[i], "="); if (substr(a[i], 1, p - 1) == k) return substr(a[i], p + 1) }
      return ""
    }
    function num(s) { return sprintf("%.6g", s) }
    # Decimal places of a value as printed: 1.25 has 2, 9.0000003e6 has 1, 5e3 has 0.
    function places(s,   m, e, p, d) {
      m = s; e = 0; p = match(s, /[eE]/)
      if (p) { m = substr(s, 1, p - 1); e = substr(s, p + 1) + 0 }
      p = index(m, "."); d = (p ? length(m) - p : 0) - e
      return d > 0 ? d : 0
    }
    # a - b, rounded to the decimal places of its operands, so the float error
    # of the subtraction cannot turn an exact tie with MIN_GAIN or a limit into
    # a win or a loss (1.3 - 1.0 is 0.30000000000000004; 9000000.3 - 8999999.7
    # is 0.6000000014901161).
    function sub_(a, b,   pa, pb) {
      pa = places(a); pb = places(b)
      return sprintf("%." (pa > pb ? pa : pb) "f", a - b) + 0
    }
    # Lower median of v[1..n], returned as stored (a real sample, never an average).
    function lowmed(v, n,   s, i, j, t) {
      for (i = 1; i <= n; i++) s[i] = v[i]
      for (i = 2; i <= n; i++) for (j = i; j > 1 && s[j - 1] + 0 > s[j] + 0; j--) { t = s[j]; s[j] = s[j - 1]; s[j - 1] = t }
      return s[int((n + 1) / 2)]
    }
    # One-sided sign test of "median of x[1..j] > 0" at 5%, zeros dropped.
    # "sig" when significant now, "futile" when even maxp - j more pairs, all
    # positive, could not make it significant, else "open".
    function sgn(x, j,   n, neg, i, nmax) {
      n = 0; neg = 0
      for (i = 1; i <= j; i++) if (x[i] != 0) { n++; if (x[i] < 0) neg++ }
      if (n >= 1 && neg <= crit[n]) return "sig"
      nmax = n + maxp - j
      return (neg <= crit[nmax]) ? "open" : "futile"
    }
    { np++; R[np] = $1; E[np] = $2 }
    END {
      # crit[n]: the most negatives n nonzero pairs may have and still be
      # significant (binomial, p = 1/2, one-sided 5%); -1 when none may.
      for (n = 0; n <= maxp; n++) {
        crit[n] = -1; cdf = 0; c = 1
        for (i = 0; i <= n; i++) { cdf += c / 2 ^ n; if (cdf > 0.05) break; crit[n] = i; c = c * (n - i) / (i + 1) }
      }
      nm = 1; nam[1] = main; dr[1] = dir; lim[1] = 0
      ng = split(guards, gs, " ")
      for (i = 1; i <= ng; i++) { split(gs[i], gp, ":"); nm++; nam[nm] = gp[1]; dr[nm] = gp[2]; lim[nm] = gp[3] + 0 }
      nfail = 0; npass = 0; reason = ""
      for (m = 1; m <= nm; m++) {
        k = nam[m]; split("", g); split("", rv); split("", ev); split("", gv); sm = ""
        for (j = 1; j <= np; j++) {
          rv[j] = get(R[j], k); ev[j] = get(E[j], k)
          g[j] = (dr[m] == "higher") ? sub_(ev[j], rv[j]) : sub_(rv[j], ev[j]); gv[j] = g[j]
          sm = sm (j > 1 ? "," : "") rv[j] "/" ev[j]
        }
        print "samples\t" k "=" sm
        st = "open"; at = 0; how = ""
        if (m > 1 && lim[m] == 0) {
          # Limit 0: any pair in which the guard got worse decides at once.
          st = "pass"; how = "limit0"
          for (j = 1; j <= np; j++) if (g[j] < 0) { st = "fail"; at = j; break }
        } else if (np >= 2 && get(spread, k) != "" && get(spread, k) + 0 == 0 && get(recorded, k) != "" &&
                   rv[1] + 0 == get(recorded, k) + 0 && rv[2] + 0 == rv[1] + 0 && ev[2] + 0 == ev[1] + 0) {
          # Constant in the baseline, both reference samples match the record
          # and both experiment samples match each other: two pairs decide.
          how = "constant"; at = 2
          if (m == 1) st = (g[1] - mingain > 0) ? "pass" : "fail"
          else st = (g[1] + lim[m] < 0) ? "fail" : "pass"
        } else {
          for (j = minp; j <= np && st == "open"; j++) {
            split("", x)
            for (i = 1; i <= j; i++) x[i] = (m == 1) ? g[i] - mingain : -(g[i] + lim[m])
            w = sgn(x, j)
            if (w != "open") { at = j; how = "test"; st = ((m == 1) == (w == "sig")) ? "pass" : "fail" }
          }
        }
        mg = num(lowmed(gv, np))
        head = (m == 1 ? "" : "guard ") k ": " lowmed(rv, np) " -> " lowmed(ev, np) " (median gain " mg " over " np " pair" (np == 1 ? "" : "s") ", " (m == 1 ? "MIN_GAIN " mingain : "limit " lim[m]) "): "
        if (m == 1) {
          if (how == "constant") txt = (st == "pass") ? "constant, gain " num(g[1]) " > MIN_GAIN" : "constant, gain " num(g[1]) " not past MIN_GAIN"
          else if (how == "test") txt = (st == "pass") ? "significant after " at " pairs" : "not significant after " at " pairs"
          else txt = "undecided"
          if (st == "fail") why = (how == "constant") ? k " gain " num(g[1]) " not past MIN_GAIN " mingain : k " gain not significant over " at " pairs (median gain " mg ", MIN_GAIN " mingain ")"
        } else {
          if (how == "limit0") txt = (st == "fail") ? "regressed by " num(-g[at]) " on pair " at ", limit 0" : "never got worse"
          else if (how == "constant") txt = (st == "fail") ? "constant, regressed by " num(-g[1]) " past its limit" : "constant, within its limit"
          else if (how == "test") txt = (st == "fail") ? "significantly worse than its limit after " at " pairs" : "not significantly worse than its limit after " at " pairs"
          else txt = "undecided"
          if (how == "limit0") why = "guard " k " regressed by " num(-g[at]) " on pair " at ", limit 0"
          else if (how == "constant") why = "guard " k " regressed by " num(-g[1]) ", limit " lim[m]
          else why = "guard " k " significantly worse than its limit " lim[m] " over " at " pairs (median loss " num(-mg) ")"
        }
        print "show\t" head txt
        if (st == "fail") { nfail++; reason = reason (reason == "" ? "" : "; ") why }
        if (st == "pass") npass++
      }
      # Every metric measured, judged or not, gets a median; main and guards first.
      for (j = 1; j <= np; j++) { n = split(E[j], a, ";"); for (i = 1; i <= n; i++) { p = index(a[i], "="); k = substr(a[i], 1, p - 1); if (!(k in seen)) { seen[k] = 1; order[++no] = k } } }
      for (i = 1; i <= no; i++) {
        k = order[i]; c = 0; split("", vv)
        for (j = 1; j <= np; j++) { v = get(E[j], k); if (v != "") vv[++c] = v }
        print "metric\t" k "=" lowmed(vv, c)
      }
      if (nfail) print "verdict\trevert\t" reason
      else if (npass == nm) print "verdict\tkeep\t"
      else print "verdict\tcontinue\t"
    }'
}

# --- git state -----------------------------------------------------------

trailer() { # $1 = commit, $2 = key
  git log -1 --format="%(trailers:key=$2,valueonly,separator=%x3B)" "$1"
}

run_start() { # commit of the current run's baseline
  git log -1 --format=%H --all-match --grep="^$key\$" --grep='^Verdict: baseline$' HEAD
}

ref_metrics() { # $1 = start; metrics of the newest kept experiment or the baseline
  # A kept experiment that reject has reverted no longer describes the tree.
  local rejected
  rejected=$(git log --format=%B --all-match --grep="^$key\$" --grep='^Verdict: rejected' "$1^..HEAD~1" |
    sed -n 's/^This reverts commit \([0-9a-f]*\)\..*/\1/p' | tr '\n' ' ')
  git log --format="%H%x09%(trailers:key=Verdict,valueonly,separator=%x3B)%x09%(trailers:key=Metric,valueonly,separator=%x3B)" \
    --grep="^$key\$" "$1^..HEAD~1" |
    awk -F'\t' -v skip=" $rejected" '!found && $2 ~ /^(kept|baseline)/ && !index(skip, " " $1 " ") { print $3; found = 1 }' # read to EOF: an early exit can SIGPIPE git log
}

record() { # amend HEAD's message with trailers; $@ = "Key: value" pairs
  local args=() t
  for t in "$@"; do args+=(--trailer "$t"); done
  git commit --amend --no-edit --no-verify --allow-empty --quiet "${args[@]}"
}

# history.tsv columns: run, commit, verdict, subject, metrics, checks-adjusted,
# measured, samples, conf (git hash-object of auto-research.conf), id,
# needs-approval. A kept line's id is the hash the experiment's commit had
# before its line was amended in, which names that experiment and no other (its
# final hash cannot be in its own line). A rejected line copies its kept line's
# id; other lines leave it empty. needs-approval is the experiment's
# Needs-approval trailer: what it changes that a human must approve before the
# run merges. Files written before that column existed have 10 columns, and an
# absent 11th reads as empty. Lines starting with # are comments. Tabs and
# newlines inside a value become spaces.
hist_header=$'# run\tcommit\tverdict\tsubject\tmetrics\tchecks-adjusted\tmeasured\tsamples\tconf\tid\tneeds-approval'
# ':/' makes the path work from any directory in the repository.
hist_fail="verdict recorded in trailers but not in $hist_rel; make sure it holds the line once, then run: git add -f -- ':/$hist_rel' && git commit --amend --no-edit"
revert_fail="verdict recorded, but the revert is staged and not committed. Make sure $hist_rel holds HEAD's line once, then run: git add -f -- ':/$hist_rel' && git commit --no-edit --no-verify"
hist_field() { # $1 = commit, $2 = trailer key or %s; one value, with no tab or newline
  local f=$2 v
  [ "$f" = %s ] || f="%(trailers:key=$f,valueonly,unfold,separator=%x3B)"
  v=$(git log -1 --format="$f" "$1" | tr '\t\r\n\037' '    ') || return 1
  printf '%s' "${v% }"
}
write_history() { # $1 = commit whose trailers make the line, $2 = commit column, $3 = run, $4 = failure message, $5 = id; appends the line to the file only
  local f v line="$3"$'\t'"$2" fail=${4:-$hist_fail}
  # One git log per field, so no byte inside a value can be read as a separator.
  for f in Verdict %s Metric Checks-adjusted Measured Samples; do
    v=$(hist_field "$1" "$f") || die "$fail"
    line+=$'\t'$v
  done
  v=$(git hash-object "$conf") || die "$fail"
  line+=$'\t'$v$'\t'${5:-}
  v=$(hist_field "$1" Needs-approval) || die "$fail"
  line+=$'\t'$v
  { [ -s "$hist" ] || printf '%s\n' "$hist_header" >"$hist"; } || die "$fail"
  printf '%s\n' "$line" >>"$hist" || die "$fail"
}
append_history() { # same arguments as write_history; amends the line into HEAD
  write_history "$@"
  # -f: a broad ignore rule such as *.tsv must not keep the record out of git.
  git add -f -- "$hist" || die "$hist_fail"
  git commit --amend --no-edit --no-verify --quiet || die "$hist_fail"
}

run_id() { # $1 = the run's baseline commit
  local id
  id=$(trailer "$1" Run)
  echo "${id:-$(git rev-parse --short "$1")}"
}

run_setup() { # $1 = where, for messages; brings untracked state in line with the tracked files
  [ -n "$SETUP_CMD" ] || return 0
  echo "setup ($1): $SETUP_CMD" >&2
  local hint="" changed="" restored=""
  case $1 in pair*) hint="; untracked files may be the reference's until SETUP_CMD runs again" ;; esac
  bash -c "$SETUP_CMD" </dev/null >&2 && return 0
  # The tracked files matched HEAD before setup at every call site, so any
  # change to them is setup's: put them back. Unstage first, so a file setup
  # staged that was untracked stays on disk, then check out only the changed
  # paths, so files git does not check (assume-unchanged) keep local edits.
  # Every git call here runs with hooks off: a post-index-change or
  # post-checkout hook must not fail or change the restore, and git diff also
  # writes the index, running post-index-change, when a file's stat is stale.
  # With the reference checked out (swapped), the EXIT trap restores the
  # experiment instead.
  local nh="core.hooksPath=/dev/null"
  if [ "$swapped" = 0 ] && ! { git -c "$nh" diff --quiet HEAD -- && git -c "$nh" diff --cached --quiet HEAD --; }; then
    { git -c "$nh" reset -q && changed=$(git -c "$nh" diff --name-only HEAD -- | tr '\n' ' ') &&
      { [ -z "$changed" ] || git -c "$nh" diff -z --name-only HEAD -- |
        git -c "$nh" --literal-pathspecs checkout -q HEAD --pathspec-from-file=- --pathspec-file-nul; }; } ||
      die "SETUP_CMD failed on $1 after changing tracked files, and they could not be restored; nothing recorded$hint. Run: git reset --hard HEAD" 6
    [ -z "$changed" ] || restored="; restored the tracked files it changed: ${changed% }"
  fi
  die "SETUP_CMD failed on $1; nothing recorded$restored$hint" 6
}

run_checks() {
  [ -n "$CHECK_CMD" ] || return 0
  echo "check: $CHECK_CMD" >&2
  bash -c "$CHECK_CMD" >&2
}

settled() { # $1 = commit; true if it is a baseline, kept, a rejection in review, or the revert of a judged commit
  case "$(trailer "$1" Verdict)" in reverted*) return 1 ;; ?*) return 0 ;; esac
  case "$(git log -1 --format=%B "$1")" in *"This reverts commit"*) [ -n "$(trailer "$1^" Verdict)" ] ;; *) return 1 ;; esac
}

need_experiment_head() { # sets global start
  check_interrupted
  start=$(run_start)
  [ -n "$start" ] || die "no run in progress on this branch; use: experiment.sh start"
  case "$(trailer HEAD Verdict)" in reverted*) die "HEAD was judged reverted but the revert was not committed. If nothing is staged, run git revert --no-commit HEAD and add HEAD's line to $hist_rel by hand. Then make sure the file holds the line once, and run: git add -f -- ':/$hist_rel' && git commit --no-edit --no-verify" ;; esac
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

# Warns on stderr about kept Needs-approval experiments that a new run starts
# on top of: lines in HEAD's history.tsv that are kept, carry a needs-approval
# value, have no rejected line, and are not in the default branch's
# history.tsv. report lists only the newest run, so these would merge with the
# new run unlisted. A warning, not a refusal: stacking runs is allowed (ADR 0004).
# The default branch is origin/HEAD as last fetched; its tip's file is read,
# not the merge-base's, so a run squash-merged there counts as merged. A line
# matches by its id, or by the whole line for a seeded one without an id (a
# merge copies lines unchanged). Without origin/HEAD (no remote, or one cloned
# without it; git remote set-head origin --auto sets it) the check is skipped:
# with nothing to compare against, every kept line ever merged would be listed,
# and a warning that always fires would be ignored.
warn_stacked_approvals() {
  local default_tip list
  default_tip=$(git rev-parse -q --verify 'refs/remotes/origin/HEAD^{commit}') || return 0
  # As in cmd_reject: the first file is the default branch's, the second HEAD's.
  list=$(awk -F'\t' '
    /^#/ || NF < 4 { next }
    $3 ~ /^rejected/ { if ($10 != "") rej[$10] = 1; next }
    $3 !~ /^kept/ { next }
    { k = ($10 != "" ? $10 : $0) }
    FILENAME == ARGV[1] { merged[k] = 1; next }
    $11 != "" { n++; key[n] = k; out[n] = "  " $4 "\n      Needs-approval: " $11 }
    END { for (i = 1; i <= n; i++) if (!(key[i] in merged) && !(key[i] in rej)) print out[i] }' \
    <(git show "$default_tip:$hist_rel" 2>/dev/null) <(git show "HEAD:$hist_rel" 2>/dev/null))
  [ -z "$list" ] ||
    printf '%s\n' "warning: this run starts on top of kept experiments that need approval and are not on $(git symbolic-ref -q --short refs/remotes/origin/HEAD). They will not appear in this run's report; approve or reject each before merging:" "$list" >&2
}

# --- commands ------------------------------------------------------------

cmd_start() {
  check_interrupted
  [ -z "$(git status --porcelain --untracked-files=no)" ] || die "working tree not clean"
  git ls-files --error-unmatch "$skill_rel/auto-research.conf" >/dev/null 2>&1 &&
    [ -z "$(git status --porcelain -- "$skill_rel")" ] ||
    die "commit this skill first: the protected-file check compares against git"
  local head t0 t1 check_s setup_s i samples="" times=""
  head=$(git rev-parse HEAD)
  t0=$(now)
  run_setup "the current code"
  t1=$(now)
  setup_s=$(awk -v a="$t0" -v b="$t1" 'BEGIN { print b - a }')
  t0=$(now)
  run_checks || die "CHECK_CMD fails on unchanged code; fix that before starting" 4
  t1=$(now)
  check_s=$(awk -v a="$t0" -v b="$t1" 'BEGIN { print b - a }')
  for ((i = 1; i <= BASELINE_SAMPLES; i++)); do
    t0=$(now)
    measure_once "baseline sample $i/$BASELINE_SAMPLES" base
    t1=$(now)
    samples+="$sample"$'\n'
    times+="$(awk -v a="$t0" -v b="$t1" 'BEGIN { print b - a }') "
  done
  [ "$(git rev-parse HEAD)" = "$head" ] || die "HEAD moved while measuring the baseline; nothing recorded"
  [ -z "$(git status --porcelain)" ] || die "SETUP_CMD, CHECK_CMD or measure.sh left untracked files; gitignore them, or run will refuse every experiment: $(git status --porcelain | tr '\n' ' ')"

  # Lines: "show text", "trailer Key: value".
  local stats
  stats=$(printf '%s' "$samples" | awk -v main="$MAIN_METRIC" -v guards="$GUARDS" -v times="$times" \
    -v check_s="$check_s" -v has_check="${CHECK_CMD:+1}" \
    -v setup_s="$setup_s" -v has_setup="${SETUP_CMD:+1}" -v minp="$MIN_PAIRS" -v maxp="$MAX_PAIRS" '
    {
      n = split($0, a, ";")
      for (i = 1; i <= n; i++) {
        p = index(a[i], "="); k = substr(a[i], 1, p - 1)
        if (!(k in c)) order[++no] = k
        x[k, ++c[k]] = substr(a[i], p + 1)
      }
    }
    END {
      printf "show\t%-24s %12s %12s %12s %12s\n", "metric", "median", "min", "max", "spread"
      for (o = 1; o <= no; o++) {
        k = order[o]; lo = hi = x[k, 1]; list = ""
        for (i = 1; i <= c[k]; i++) {
          v = x[k, i]; s[i] = v; list = list (i > 1 ? "," : "") v
          if (v + 0 < lo + 0) lo = v
          if (v + 0 > hi + 0) hi = v
        }
        for (i = 2; i <= c[k]; i++) for (j = i; j > 1 && s[j - 1] + 0 > s[j] + 0; j--) { t = s[j]; s[j] = s[j - 1]; s[j - 1] = t }
        med = s[int((c[k] + 1) / 2)]
        sp = (hi + 0 == lo + 0) ? "0" : sprintf("%.15g", hi - lo)
        spr[k] = sp
        printf "show\t%-24s %12s %12s %12s %12s\n", k, med, lo, hi, sp
        print "trailer\tMetric: " k "=" med
        print "trailer\tSpread: " k "=" sp
        print "trailer\tSamples: " k "=" list
      }
      # The pair count depends on the metrics the test judges: main, and guards with a nonzero limit.
      noisy = (spr[main] != "0")
      ng = split(guards, gs, " ")
      for (i = 1; i <= ng; i++) {
        split(gs[i], gp, ":")
        if (gp[3] + 0 > 0 && spr[gp[1]] != "0") noisy = 1
      }
      nt = split(times, tt, " "); tot = 0
      for (i = 1; i <= nt; i++) tot += tt[i]
      ms = tot / nt
      lo_p = noisy ? minp : 2; hi_p = noisy ? maxp : 2
      print "show\t"
      if (noisy) print "show\tSome judged metric varies, so each experiment takes " minp " to " maxp " pairs (one pair is a reference and an experiment measurement)."
      else print "show\tEvery judged metric repeated exactly, so each experiment usually takes 2 pairs (one pair is a reference and an experiment measurement), and up to " maxp " if a value changes."
      printf "show\tOne measurement took about %.1f s%s%s.\n", ms, has_check ? sprintf(" and the check %.1f s", check_s) : "",
        has_setup ? sprintf("; setup took %.1f s and runs once plus twice per pair", setup_s) : ""
      ck = has_check ? check_s : 0
      # Setup runs once before the check, then after each swap: 1 + 2 per pair.
      su = has_setup ? setup_s : 0
      lo_c = ck + su * (1 + 2 * lo_p) + 2 * lo_p * ms; hi_c = ck + su * (1 + 2 * hi_p) + 2 * hi_p * ms
      # Labels, not seconds: "5 setups, " or "11 to 17 setups, ".
      lo_setups = has_setup ? sprintf("%d setups, ", 1 + 2 * lo_p) : ""; range_setups = has_setup ? sprintf("%d to %d setups, ", 1 + 2 * lo_p, 1 + 2 * hi_p) : ""
      if (lo_p == hi_p) printf "show\tExpected cost per experiment: about %.0f s (1 check, %s%d measurements).\n", lo_c, lo_setups, 2 * lo_p
      else printf "show\tExpected cost per experiment: about %.0f s to %.0f s (1 check, %s%d to %d measurements).\n", lo_c, hi_c, range_setups, 2 * lo_p, 2 * hi_p
    }')
  local branch
  branch="auto-research/$NAME-$(date +%Y%m%d-%H%M%S)"
  git switch --quiet -c "$branch"
  local trailers=() line
  while IFS= read -r line; do trailers+=("$line"); done < <(printf '%s\n' "$stats" | awk -F'\t' '$1 == "trailer" { print $2 }')
  git commit --allow-empty --no-verify --quiet -m "auto-research($NAME): baseline"
  record "$key" "Verdict: baseline" "Run: $branch" "${trailers[@]}" "Measured: $BASELINE_SAMPLES samples"
  append_history HEAD - "$branch"
  echo "branch: $branch"
  printf '%s\n' "$stats" | awk -F'\t' '$1 == "show" { print $2 }'
  warn_stacked_approvals
}

unchanged_since() { # $1 = HEAD when evaluation began; refuse to record if setup, checks or measuring changed anything
  [ "$(git rev-parse HEAD)" = "$1" ] || die "HEAD moved during evaluation (did SETUP_CMD, CHECK_CMD or measure.sh commit?); nothing recorded. To get back to the experiment: git reset --hard $1"
  [ -z "$(git status --porcelain)" ] || die "SETUP_CMD, CHECK_CMD or measure.sh changed files during evaluation; nothing recorded. Gitignore or stop generating them: $(git status --porcelain | tr '\n' ' ')"
}

# The reference is measured by checking HEAD^'s tree out over the experiment's,
# with HEAD left where it is; restore_experiment puts the experiment back. It
# also runs on any exit, so an error or interrupt never leaves the reference in
# place.
# A marker file in the git dir names the experiment while the reference is
# checked out, so a run killed before it could restore (SIGKILL, power loss) is
# recognised by the next one instead of looking like uncommitted work.
swap_mark=$(git rev-parse --git-path auto-research-swap)
swapped=0
restore_experiment() {
  [ "$swapped" = 1 ] || return 0
  if git read-tree -u --reset "$head"; then
    swapped=0
    rm -f "$swap_mark"
  else
    swapped=0  # report once; the EXIT trap must not retry
    echo "error: could not restore the experiment's files; run: git reset --hard $head" >&2
    return 1
  fi
}

check_interrupted() { # refuse while an earlier run's reference may still be checked out
  [ -f "$swap_mark" ] || return 0
  local was
  was=$(cat "$swap_mark")
  # Tracked files matching HEAD means none of the reference's are left, whether
  # the experiment was restored or HEAD has since moved.
  if [ -z "$(git status --porcelain --untracked-files=no)" ]; then
    rm -f "$swap_mark"
    return 0
  fi
  die "an earlier run was stopped while the reference's files were checked out over experiment $was, so the files and index may be the reference's; do not commit them. If HEAD is still that experiment, restore it with: git read-tree -u --reset $was (this discards uncommitted changes to tracked files). If HEAD has moved on, check the files, then delete $swap_mark"
}

# Paths $2 tracks, $1 does not, and that exist on disk untracked. $1 is what is
# checked out, $2 what replaces it: run's $head and $ref_commit by default,
# HEAD and the revert's result tree for reject. Whether a path is tracked now
# is read from the index, which is HEAD's on the clean tree run and reject
# require.
ignored_collisions() {
  local p q nl=$'\n'
  local seen=$nl
  git diff -z --name-only --no-renames --diff-filter=A "${1:-$head}" "${2:-$ref_commit}" |
    while IFS= read -r -d '' p; do
      # A local file or symlink where the reference has a directory (sub
      # holding sub/f) is replaced by that directory, unless the experiment
      # tracks it, in which case the checkout swaps it.
      q=$p
      while [ "${q%/*}" != "$q" ]; do
        q=${q%/*}
        if { [ -L "$q" ] || { [ -e "$q" ] && [ ! -d "$q" ]; }; } &&
          [ -z "$(git --literal-pathspecs ls-files -- "$q")" ]; then
          case "$seen" in *"$nl$q$nl"*) ;; *) printf '%s ' "$q"; seen="$seen$q$nl" ;; esac
          continue 2
        fi
      done
      { [ -e "$p" ] || [ -L "$p" ]; } || continue
      # A directory of the experiment's tracked files (a file that became a
      # directory) is swapped by the checkout like any tracked path, unless an
      # untracked or ignored file in it would be deleted with it. Paths are
      # literal: a reference file named a* must not match the experiment's ab.
      if [ -n "$(git --literal-pathspecs ls-files -- "$p")" ] &&
        [ -z "$(git --literal-pathspecs ls-files --others -- "$p")" ]; then continue; fi
      printf '%s ' "$p"
    done
}

measure_side() { # $1 = ref | exp, $2 = pair number; sets global sample
  local side=$1 changed collide
  if [ "$side" = ref ]; then
    collide=$(ignored_collisions)
    [ -z "$collide" ] || die "the reference tracks ${collide% }, which the experiment does not, and a local untracked or ignored file is there; checking the reference out would overwrite or delete it. Move it aside and run again; nothing recorded"
    # Written whole or not at all, so a kill mid-write cannot leave an empty marker.
    { printf '%s\n' "$head" >"$swap_mark.tmp" && mv -f "$swap_mark.tmp" "$swap_mark"; } ||
      die "could not write $swap_mark, so a kill while the reference is checked out could not be detected; nothing recorded"
    swapped=1
    git read-tree -u --reset "$ref_commit"
    # A failure here exits through the EXIT trap, which restores the experiment.
    run_setup "pair $2/$MAX_PAIRS, reference"
    measure_once "pair $2/$MAX_PAIRS, reference" ref
    # Against the commit, so a change SETUP_CMD or measure.sh staged is caught too.
    changed=$(git diff --name-only "$ref_commit")
    restore_experiment || exit 2
    [ -z "$changed" ] || die "SETUP_CMD or measure.sh changed tracked files while measuring the reference; nothing recorded: $(printf '%s\n' "$changed" | tr '\n' ' ')"
    # Back on the experiment's files, its untracked state comes back too, before
    # the next measurement of either side.
    run_setup "pair $2/$MAX_PAIRS, back to the experiment"
  else
    measure_once "pair $2/$MAX_PAIRS, experiment" exp
  fi
  unchanged_since "$head"
}

cmd_run() {
  need_experiment_head
  head=$(git rev-parse HEAD)
  ref_commit=$(git rev-parse HEAD^)
  # The reference checkout swaps the superproject's files only. A submodule the
  # experiment adds, removes or moves to another commit would keep the
  # experiment's code on the reference side, and a file turned into a
  # submodule would lose the submodule's local files.
  local gitlinks
  # --ignore-submodules=none: diff.ignoreSubmodules or an ignore setting in
  # .gitmodules would otherwise hide the change.
  gitlinks=$(git diff --raw --no-renames --ignore-submodules=none "$ref_commit" "$head" |
    awk -F'\t' '{ split($1, m, " ") } m[1] == ":160000" || m[2] == "160000" { printf "%s ", $2 }')
  [ -z "$gitlinks" ] || die "the experiment changes submodule ${gitlinks% }, which the reference checkout cannot switch, so the reference would be measured wrong; nothing recorded. Take the submodule change out of the experiment, or give it up with: experiment.sh revert REASON"
  # history.tsv grows with every verdict, so it is left out of the comparison
  # with start; instead no experiment may touch it.
  if ! git diff --quiet "$ref_commit" "$head" -- "$hist_rel"; then
    echo "the experiment changes $hist_rel, which only experiment.sh writes; take that change out of the experiment commit" >&2
    exit 3
  fi
  # PROTECT is a space-separated path list: splitting is intended.
  # shellcheck disable=SC2086
  if ! git diff --quiet "$start" HEAD -- "$skill_rel" ":(exclude)$hist_rel" $PROTECT; then
    echo "protected files changed since the run started:" >&2
    # shellcheck disable=SC2086
    git diff --stat "$start" HEAD -- "$skill_rel" ":(exclude)$hist_rel" $PROTECT >&2
    exit 3
  fi
  run_setup "the experiment"
  run_checks || {
    echo "CHECK_CMD failed. See 'experiment.sh help' for the two ways forward." >&2
    exit 4
  }
  unchanged_since "$head"
  local ref spread
  ref=$(ref_metrics "$start")
  [ -n "$ref" ] || die "no baseline metrics found for this run"
  spread=$(trailer "$start" Spread)

  trap 'restore_experiment || exit 2' EXIT
  trap 'exit 130' INT
  trap 'exit 143' TERM
  trap 'exit 129' HUP
  local pairs="" k=0 r e judged verdict="continue"
  while [ "$verdict" = continue ] && [ "$k" -lt "$MAX_PAIRS" ]; do
    k=$((k + 1))
    # Alternate the order (reference first in odd pairs) so steady drift
    # cancels instead of favouring one side.
    if [ $((k % 2)) = 1 ]; then
      measure_side ref "$k"; r=$sample; measure_side exp "$k"; e=$sample
    else
      measure_side exp "$k"; e=$sample; measure_side ref "$k"; r=$sample
    fi
    pairs+="$r"$'\t'"$e"$'\n'
    judged=$(printf '%s' "$pairs" | judge "$ref" "$spread")
    verdict=$(printf '%s\n' "$judged" | awk -F'\t' '$1 == "verdict" { print $2 }')
  done
  trap - EXIT INT TERM HUP

  echo "experiment: $(git log -1 --format=%s HEAD)"
  printf '%s\n' "$judged" | awk -F'\t' '$1 == "show" { print $2 }'
  local trailers=() line
  while IFS= read -r line; do trailers+=("$line"); done < <(printf '%s\n' "$judged" | awk -F'\t' '
    $1 == "metric" { print "Metric: " $2 } $1 == "samples" { s[++n] = "Samples: " $2 }
    END { for (i = 1; i <= n; i++) print s[i] }')
  trailers+=("Measured: $k pair$([ "$k" -eq 1 ] || echo s)")
  if [ "$verdict" = keep ]; then
    record "$key" "Verdict: kept" "${trailers[@]}"
    append_history HEAD - "$(run_id "$start")" "$hist_fail" "$(git rev-parse --short=12 HEAD)"
    echo "VERDICT: kept"
    # Echo the trailer as recorded; loop.md says a missing line means it was
    # misspelled or misplaced.
    local approval
    approval=$(hist_field HEAD Needs-approval) || true
    [ -z "$approval" ] || echo "needs approval: $approval"
    streak_hint
    exit 0
  fi
  [ "$verdict" = revert ] || die "no verdict after $k pairs; this is a bug in experiment.sh"
  conclude_reverted "$(printf '%s\n' "$judged" | awk -F'\t' '$1 == "verdict" { print $3 }')" "${trailers[@]}"
}

conclude_reverted() { # $1 = reason, rest = extra trailers
  local reason=$1
  shift
  record "$key" "Verdict: reverted ($reason)" "$@"
  # The line goes into the revert, so reverting the experiment cannot take it
  # out. --no-commit stages the revert first, so the line is added after any
  # change the experiment made to the file, and a failed commit loses nothing.
  git revert --no-commit --quiet HEAD ||
    die "verdict recorded, but git revert --no-commit HEAD failed. Fix the cause (if git says a revert is in progress, run git revert --abort), run it again, add HEAD's line to $hist_rel by hand, then run: git add -f -- ':/$hist_rel' && git commit --no-edit --no-verify"
  write_history HEAD "$(git rev-parse --short HEAD)" "$(run_id "$start")" "$revert_fail"
  git add -f -- "$hist" || die "$revert_fail"
  git commit --no-edit --no-verify --quiet || die "$revert_fail"
  echo "VERDICT: reverted ($reason)"
  streak_hint
  exit 1
}

cmd_revert() {
  [ -n "${1:-}" ] || die "usage: experiment.sh revert REASON"
  need_experiment_head
  # A newline would end the Verdict trailer and lose the record; a tab would
  # shift history's columns.
  conclude_reverted "$(printf '%s' "$1" | tr '\n\r\t' '   ')"
}

# A human rejecting a kept experiment in review. Like conclude_reverted, the
# revert and the new line go in one commit, but history.tsv keeps HEAD's
# version first: the experiment's commit is where its kept line was added, so
# reverting it would take that line out. The kept line stays and the rejected
# line follows it, with the experiment's run, subject and samples, and the kept
# line's id, which is how report tells which kept line it rejects.
cmd_reject() {
  [ $# -eq 2 ] && [ "${1#-}" = "$1" ] || die "usage: experiment.sh reject <commit> \"<reason>\""
  local reason c short kept run_col subj samples id line fail collide mt mt_rc=0
  reason=$(printf '%s' "$2" | tr '\n\r\t\037' '    ')
  [[ $reason =~ [^[:space:]] ]] || die "give a reason: experiment.sh reject <commit> \"<reason>\""
  check_interrupted
  [ -z "$(git status --porcelain --untracked-files=no)" ] || die "uncommitted changes; commit or stash them first"
  # A clean status does not rule out a merge, cherry-pick, revert or rebase
  # waiting to be committed; reject's commit would land inside it.
  local op
  for op in merge:MERGE_HEAD cherry-pick:CHERRY_PICK_HEAD revert:REVERT_HEAD; do
    ! git rev-parse --quiet --verify "${op#*:}" >/dev/null ||
      die "a ${op%%:*} is in progress (${op#*:} exists); finish it or run git ${op%%:*} --abort first; nothing changed"
  done
  # A stopped rebase (or git am) leaves none of those refs, only its directory.
  for op in rebase-merge rebase-apply; do
    [ ! -d "$(git rev-parse --git-path "$op")" ] ||
      die "a rebase or git am is in progress ($op exists); finish it or abort it first; nothing changed"
  done
  # So does a cherry-pick or revert of several commits after a reset. Its
  # --abort would move the branch back to where the sequence started.
  [ ! -d "$(git rev-parse --git-path sequencer)" ] ||
    die "a cherry-pick or revert sequence is left over (sequencer exists); finish it, or drop it with git cherry-pick --quit (not --abort, which moves the branch back to where the sequence started); nothing changed"
  c=$(git rev-parse --verify --quiet "$1^{commit}") ||
    die "commit $1 not found. After a squash merge, the experiment's commit is only in the run's pull request; fetch it with git fetch origin pull/<n>/head, where <n> is that pull request's number, then run reject again"
  short=$(git rev-parse --short "$c")
  [ "$(trailer "$c" Auto-Research)" = "$NAME" ] && [ "$(trailer "$c" Verdict)" = kept ] ||
    die "$short is not a kept experiment of $NAME (no Verdict: kept and $key trailers)"
  # The kept line is the one line the experiment's commit added to history.tsv.
  kept=$(awk 'FILENAME == ARGV[1] { a[$0]++; next } !(a[$0]-- > 0)' \
    <(git show "$c^:$hist_rel" 2>/dev/null) <(git show "$c:$hist_rel" 2>/dev/null))
  [ -n "$kept" ] && [ "$(printf '%s\n' "$kept" | wc -l | tr -d ' ')" = 1 ] &&
    [ "$(printf '%s\n' "$kept" | cut -f 3)" = kept ] ||
    die "$short does not add one kept line to $hist_rel, so its record cannot be found; nothing changed"
  run_col=$(printf '%s\n' "$kept" | cut -f 1)
  subj=$(printf '%s\n' "$kept" | cut -f 4)
  samples=$(printf '%s\n' "$kept" | cut -f 8)
  id=$(printf '%s\n' "$kept" | cut -f 10)
  [ -n "$id" ] || die "$short's kept line in $hist_rel has no id, so report could not tell which kept line a rejection names; nothing changed"
  history_lines | awk -F'\t' -v id="$id" '
    $3 ~ /^rejected/ && $10 "" == id { found = 1 }
    END { exit !found }' && die "$short is already rejected in $hist_rel; nothing changed"
  grep -Fxq -- "$kept" "$hist" 2>/dev/null ||
    die "$short's kept line is not in $hist_rel at HEAD; nothing changed. If the experiment was reverted by hand, revert that revert first (git revert <its hash>), then run reject again"
  # git revert overwrites an ignored file where it brings back a path HEAD does
  # not track (it refuses only for untracked, unignored files). Such a path can
  # be one the experiment deleted, one it changed that HEAD deleted later, or
  # either under a directory HEAD renamed, so read them from the revert's own
  # result tree. merge-tree exits 1 on conflicts and still prints the tree.
  mt=$(git merge-tree --write-tree --merge-base="$c" HEAD "$c^" 2>/dev/null) || mt_rc=$?
  [ "$mt_rc" -le 1 ] || die "could not work out what reverting $short would write (git merge-tree --merge-base needs git 2.40 or newer); nothing changed"
  collide=$(ignored_collisions HEAD "${mt%%$'\n'*}")
  [ -z "$collide" ] || die "reverting $short brings back ${collide% }, which HEAD does not track, and a local untracked or ignored file is there that the revert would overwrite or delete. Move it aside and run reject again; nothing changed"
  if ! git revert --no-commit --quiet "$c" >/dev/null 2>&1; then
    # A conflict on history.tsv alone is expected when later lines follow the
    # kept one; HEAD's version replaces it below. Any other failure is undone.
    local conflicts
    conflicts=$(git diff --name-only --diff-filter=U)
    # A here-string, not a pipe: grep -q stops reading at its first match, and
    # under pipefail the writer's SIGPIPE would make a long list read as false.
    if [ -z "$conflicts" ] || grep -qvFx -- "$hist_rel" <<<"$conflicts"; then
      conflicts=$(printf '%s' "$conflicts" | tr '\n' ' ')
      git revert --abort >/dev/null 2>&1 || git reset --quiet --hard HEAD
      die "git revert $short failed${conflicts:+ with conflicts in $conflicts}; nothing changed. Revert it by hand, keeping $hist_rel as it is at HEAD, or resolve what blocks the revert and run reject again"
    fi
  fi
  fail="the revert of $short and its rejected line are staged but not committed. Make sure $hist_rel ends with that line once, then run: git add -f -- ':/$hist_rel' && git commit --no-edit --no-verify --cleanup=strip --trailer $(printf '%q' "$key") --trailer $(printf '%q' "Verdict: rejected: $reason")"
  git checkout HEAD -- "$hist" || die "$fail"
  line=$run_col$'\t'$short$'\t'"rejected: $reason"$'\t'$subj$'\t\t\t\t'$samples$'\t'$(git hash-object "$conf")$'\t'$id || die "$fail"
  printf '%s\n' "$line" >>"$hist" || die "$fail"
  git add -f -- "$hist" || die "$fail"
  # The trailers make the commit settled, so run accepts an experiment on top.
  git commit --no-edit --no-verify --quiet --cleanup=strip --trailer "$key" --trailer "Verdict: rejected: $reason" || die "$fail"
  echo "rejected $short ($subj): $reason"
}

history_lines() { # history.tsv without comments; nothing when there is no file yet
  [ -f "$hist" ] || return 0
  awk '!/^#/ && NF' "$hist"
}

cmd_history() { # columns: commit, verdict, subject, metrics, checks-adjusted, measured, needs-approval
  # No file is not the same as no records: say so, or an empty list would read
  # as "nothing tried before".
  [ -f "$hist" ] || { echo "no records: $hist_rel does not exist yet; start creates it" >&2; return 0; }
  history_lines | awk -F'\t' -v OFS='\t' '{ print $2, $3, $4, $5, $6, $7, $11 }'
}

cmd_report() {
  local run rows
  # The newest run: run ids are auto-research/<NAME>-<YYYYMMDD-HHMMSS>, so
  # their last 15 characters sort by start time. The whole id does not, since
  # NAME may change between runs, and file order does not, since a merge can
  # put an older run's lines last.
  run=$(history_lines | awk -F'\t' '$3 == "baseline" { print substr($1, length($1) - 14) "\t" $1 }' | LC_ALL=C sort | tail -n 1 | cut -f 2)
  [ -n "$run" ] || die "no run recorded in $hist_rel"
  # history's first six columns, then samples, id and needs-approval.
  rows=$(history_lines | awk -F'\t' -v OFS='\t' -v r="$run" '$1 == r { print $2, $3, $4, $5, $6, $7, $8, $10, $11 }')
  # Pair gains and wins are recomputed with the conf as it is now. run refuses
  # a conf change mid-run, but report does not, so say when they would differ
  # from the settings the verdicts used.
  [ "$(history_lines | awk -F'\t' -v r="$run" '$1 == r && $3 == "baseline" { print $9 }')" = "$(git hash-object "$conf")" ] ||
    echo "warning: auto-research.conf changed since the run started; pair gains and wins below use the current MAIN_DIRECTION and MIN_GAIN, which may not be the ones the verdicts used." >&2
  local approval adjusted match_rejects
  # A rejected line copies its kept line's id, which no other kept line has;
  # gone[NR] marks that kept row. A retry kept after the rejection has its own.
  # shellcheck disable=SC2016 # an awk program
  match_rejects='$8 != "" {
    if ($2 ~ /^kept/) kept_[$8] = NR
    else if ($2 ~ /^rejected/ && ($8 in kept_)) gone[kept_[$8]] = 1 }'
  # A kept experiment rejected in review is reverted, so nothing to review.
  # Only a kept one needs approval: a reverted one changes nothing.
  approval=$(printf '%s\n' "$rows" | awk -F'\t' "$match_rejects"'
    { a[NR] = $0 }
    END {
      for (i = 1; i <= NR; i++) {
        split(a[i], f, "\t")
        if (f[9] == "" || f[2] !~ /^kept/ || gone[i]) continue
        print "  " f[3] "\n      Needs-approval: " f[9]
      }
    }')
  if [ -n "$approval" ]; then
    echo "Needs approval, approve or reject each before merging:"
    echo "$approval"
    echo
  fi
  adjusted=$(printf '%s\n' "$rows" | awk -F'\t' "$match_rejects"'
    { a[NR] = $0 }
    END {
      for (i = 1; i <= NR; i++) {
        split(a[i], f, "\t")
        if (f[5] == "" || gone[i]) continue
        print "  " (f[1] == "-" ? "" : f[1] "  ") f[3] "\n      Checks-adjusted: " f[5]
      }
    }')
  if [ -n "$adjusted" ]; then
    echo "Checks adjusted, review these before merging:"
    echo "$adjusted"
    echo
  fi
  # Each experiment's gain is the median of its pair differences, the statistic
  # run's verdict prints, never its median against the baseline's: the two were
  # measured at different times, so drift between them would read as gain.
  printf '%s\n' "$rows" | awk -F'\t' -v main="$MAIN_METRIC" -v dir="$MAIN_DIRECTION" -v mingain="$MIN_GAIN" "$match_rejects"'
    function get(set, k,   n, a, i, p) {
      n = split(set, a, ";")
      for (i = 1; i <= n; i++) { p = index(a[i], "="); if (substr(a[i], 1, p - 1) == k) return substr(a[i], p + 1) }
      return ""
    }
    function num(s) { return sprintf("%.6g", s) }
    # places and sub_ are copies of those in judge: a difference is rounded to the
    # decimals of its operands, so float error cannot show in a gain.
    function places(s,   m, e, p, d) {
      m = s; e = 0; p = match(s, /[eE]/)
      if (p) { m = substr(s, 1, p - 1); e = substr(s, p + 1) + 0 }
      p = index(m, "."); d = (p ? length(m) - p : 0) - e
      return d > 0 ? d : 0
    }
    function sub_(a, b,   pa, pb) {
      pa = places(a); pb = places(b)
      return sprintf("%." (pa > pb ? pa : pb) "f", a - b) + 0
    }
    function lowmed(v, n,   s, i, j, t) {
      for (i = 1; i <= n; i++) s[i] = v[i]
      for (i = 2; i <= n; i++) for (j = i; j > 1 && s[j - 1] + 0 > s[j] + 0; j--) { t = s[j]; s[j] = s[j - 1]; s[j - 1] = t }
      return s[int((n + 1) / 2)]
    }
    BEGIN { printf "%-9s %-12s %-10s %-5s %s\n", "commit", "median", "pair gain", "wins", "subject  [verdict]" }
    # Read every row first, so a kept row knows whether a later line rejects it.
    { n++; for (i = 1; i <= 9; i++) row[n, i] = $i }
    END {
      for (r = 1; r <= n; r++) {
        v = get(row[r, 4], main); gain = "-"; wins = "-"; vd = row[r, 2]
        sm = (vd == "baseline") ? "" : get(row[r, 7], main)
        if (sm != "") {
          np = split(sm, pr, ","); w = 0; split("", g)
          for (j = 1; j <= np; j++) {
            split(pr[j], re, "/")
            g[j] = (dir == "higher") ? sub_(re[2], re[1]) : sub_(re[1], re[2])
            # A win is a pair whose gain, less MIN_GAIN, is above 0: the shift
            # judge applies before its sign test, so the wins explain the verdict.
            if (g[j] - mingain > 0) w++
          }
          mg = lowmed(g, np); gain = (mg > 0 ? "+" : "") num(mg); wins = w "/" np
          # The total is summed at full precision and formatted once, by num,
          # whose %.6g also hides float error in the sum. A kept experiment
          # rejected in review is left out.
          if (vd ~ /^kept/) {
            if (gone[r]) { nrej++; vd = vd ", rejected in review" }
            else { total += mg; nkept++ }
          }
        }
        # Outside the samples branch, so a seeded kept row without pairs is
        # marked too, as the list above the table lists it.
        if (vd ~ /^kept/ && !gone[r] && row[r, 9] != "") vd = vd ", needs approval"
        printf "%-9s %-12s %-10s %-5s %s  [%s]\n", row[r, 1], (v == "" ? "-" : v), gain, wins, row[r, 3], vd
      }
      if (nkept || nrej) printf "\n%s: total gain %s over %d kept experiment%s%s (estimate: the sum of each kept experiment'"'"'s median pair gain)\n",
        main, num(total), nkept, (nkept == 1 ? "" : "s"), (nrej ? sprintf(", not counting %d rejected in review", nrej) : "")
    }'
  echo
  echo "median: the baseline's median, or the experiment's own median. Rows were measured at different times, so compare them only loosely."
  echo "'-' marks what a record lacks: the baseline has no pairs, a revert REASON record measured nothing, and a baseline or kept record names no commit, since its history.tsv line is inside that commit."
  echo "pair gain: the median, over the experiment's pairs, of its $MAIN_METRIC difference from the reference measured beside it (MIN_GAIN not subtracted); positive is better ($MAIN_DIRECTION is better)."
  echo "wins: the pairs in which the experiment beat its reference by more than MIN_GAIN (MIN_GAIN subtracted, as the keep rule does)."
  if printf '%s\n' "$rows" | cut -f 2 | grep -q '^rejected'; then
    echo "rejected: a kept experiment given up in review with experiment.sh reject. Its row repeats the kept row's pairs; neither counts in the total."
  fi
}

case "${1:-help}" in
  start) cmd_start ;;
  run) cmd_run ;;
  revert) shift; cmd_revert "$@" ;;
  reject) shift; cmd_reject "$@" ;;
  history) cmd_history ;;
  report) cmd_report ;;
  help | -h | --help) usage ;;
  *) usage >&2; exit 2 ;;
esac
