#!/usr/bin/env bash
# Example measure.sh: one measurement per call. Print each metric once as
# name=value on stdout (name: [A-Za-z_][A-Za-z0-9_]*, value: a plain number), the
# same names on every call; send everything else to stderr, briefly; exit nonzero
# on failure. It runs in the user's locale, so format numbers under LC_ALL=C:
# a comma decimal (1,393) is rejected.
# experiment.sh calls this 5 times in start, and in pairs of the reference
# and the experiment, alternating which goes first, in run.
set -euo pipefail

now() { perl -MTime::HiRes=time -e 'printf "%.3f\n", time'; }  # BSD date has no %N
start=$(now)
BUILD_PERF=1 pnpm build >&2   # instrumentation only runs with BUILD_PERF set
end=$(now)

echo "build_time=$(LC_ALL=C awk -v a="$start" -v b="$end" 'BEGIN { printf "%.3f", b - a }')"
fetch_calls=$(cat .build-perf-requests.txt)  # own line, so a missing file fails the script
echo "fetch_calls=$fetch_calls"
