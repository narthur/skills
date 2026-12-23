#!/usr/bin/env bash
# Example measure.sh: one measurement per call. Print each metric as name=value
# on stdout; send everything else to stderr; exit nonzero on failure.
# experiment.sh calls this RUNS times and averages.
set -euo pipefail

now() { perl -MTime::HiRes=time -e 'printf "%.3f\n", time'; }  # BSD date has no %N
start=$(now)
BUILD_PERF=1 pnpm build >&2   # instrumentation only runs with BUILD_PERF set
end=$(now)

echo "build_time=$(awk -v a="$start" -v b="$end" 'BEGIN { printf "%.3f", b - a }')"
echo "fetch_calls=$(cat .build-perf-requests.txt)"
