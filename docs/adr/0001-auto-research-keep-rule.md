# 1. Auto research decides keep or revert with interleaved pairs and a rank test

Date: 2026-12-24. Status: accepted.

## Context

`create-auto-research`'s runner (`skills/meta/create-auto-research/template/experiment.sh`) kept an experiment when its RUNS-sample mean beat the reference's stored mean by more than NOISE, an absolute value set once by `calibrate`.

In narthbugz `cut-test-duration`, run 1 cut test_duration from 13.6 s to 3.7 s. The old NOISE (0.667 s) then rejected two real improvements (−0.26 s and about −0.15 s), because it was 18% of the new suite. Recalibration was needed (narthbugz PR #342). Nathan asked for a design that is "resilient to different types of metrics" and doesn't "require a lot of manual recalibration".

## Decision

Each decision below is Nathan's, made on 2026-12-24 in a grilling session.

- **Metric types it must handle.** It must handle four types of metric:
  - noisy timings that can drop a lot within a run
  - deterministic values, such as bundle size
  - counts near zero
  - metrics that drift with machine state
- **Noise is measured on every experiment, not configured.** `RUNS`, `NOISE` and `calibrate` are removed.
- **Interleaved measurement.** Each round measures the reference, then the experiment, as one pair. CHECK_CMD runs once, on the experiment only.
  - *Reason:* drift hits both halves of a pair equally and cancels. With stored reference samples, drift would be the one failure no calibration fixes.
- **The test is a one-sided Wilcoxon signed-rank test at 5%** on the pair differences.
  - *Reason:* a single timing spike, such as a GC pause, counts as one pair going the wrong way. It doesn't drag a mean.
  - **Shortcut:** when both sides show zero spread, the result is decided after one pair.
- **Sample count: at least 5 pairs and at most 8.** The run stops early when the result is already significant, or when even perfect remaining pairs couldn't make it significant.
  - *Reason:* 8 pairs should be enough to confirm narthbugz's two near-misses (−0.26 s and about −0.15 s) against a 0.1 s spread. That is estimated, not measured. The worst case is about 76 s per narthbugz experiment.
- **`MIN_GAIN` is an absolute value in the metric's units, default 0.** Pair differences are shifted by it before the test.
  - *Reason (Nathan):* it answers "what's the minimum improvement worth chasing", a question of worth rather than of noise. A fixed amount of time saved is worth the same whatever the suite's size. A percentage would also break for counts near zero.
- **Guards** run the same test on their own pairs. A guard reverts only when it's significantly worse than its limit. Limit-0 guards still stop the run as soon as they fail.
- **`start`** takes 5 baseline samples and prints the spread and the expected cost per experiment. This replaces `calibrate`'s checks that the metric repeats and that the cost is known.
- **Verification:** one fixed-sequence scenario test per metric type, added to `test/test-experiment.sh`. There is no Monte Carlo harness.
- **Rollout:** the narthbugz `cut-test-duration` copy is migrated once this ships. blog's `optimize-build` is pre-template and is left alone.

## Consequences

- An experiment costs at least 10 measurements, where it used to cost RUNS. A 10-experiment narthbugz run takes 7 to 13 minutes instead of about 6.4.
- Noisy metrics can't keep anything in fewer than 5 pairs.
- Error rates are not measured, only shown correct in one scenario per type.
- A real but marginal regression just past a noisy guard's limit can slip through.
