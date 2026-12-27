# 1. Auto research decides keep or revert with interleaved pairs and a sign test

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
- **Interleaved measurement, alternating order.** Each round measures the reference and the experiment as one pair. The reference goes first in odd pairs and the experiment first in even pairs. CHECK_CMD runs once, on the experiment only.
  - *Reason:* drift then pushes half the pairs each way, so it cancels. With stored reference samples, drift would be the one failure no calibration fixes. The order alternates because a fixed reference-first order turns steady drift into the same bias in every pair, and a machine that speeds up over time would then keep changes that do nothing. The builder found this; Nathan chose alternation.
- **The test is a one-sided sign test at 5%** on the pair differences, with zero differences dropped.
  - *Reason:* a single timing spike, such as a GC pause, counts as one pair going the wrong way, whatever its size. With 8 pairs, one wrong-way pair is tolerated (p ≈ 0.035).
  - *Why not Wilcoxon:* Wilcoxon signed-rank was chosen first, on the reasoning above. The builder showed that this reasoning describes a sign test, not Wilcoxon. Wilcoxon ranks pairs by size, so a spike on the experiment's side gets the top rank. With at most 8 pairs, that alone makes keeping impossible: the spike scores 8 and the 5% critical value at n=8 is 5. Nathan then chose the sign test. The cost is less power on small wins in noisy data, because the size of each win is ignored.
  - **Shortcut:** a metric that was constant in `start`'s samples is decided after two pairs. Both experiment samples must match each other, and both reference samples must match the recorded value; otherwise the metric gets the full test. *Reason:* one pair would let one lucky sample decide when a change makes a deterministic metric noisy. Nathan chose two pairs over one, and over having no shortcut.
- **Sample count: at least 5 pairs and at most 8.** The run stops early when the result is already significant, or when even perfect remaining pairs couldn't make it significant.
  - *Reason:* 8 pairs should be enough to confirm narthbugz's two near-misses (−0.26 s and about −0.15 s) against a 0.1 s spread. That is estimated, not measured. The worst case is about 76 s per narthbugz experiment.
- **`MIN_GAIN` is an absolute value in the metric's units, default 0.** Pair differences are shifted by it before the test.
  - *Reason (Nathan):* it answers "what's the minimum improvement worth chasing", a question of worth rather than of noise. A fixed amount of time saved is worth the same whatever the suite's size. A percentage would also break for counts near zero.
- **Guards** run the same test on their own pairs. A guard reverts only when it's significantly worse than its limit. Limit-0 guards still stop the run as soon as they fail.
- **`start`** takes 5 baseline samples and prints the spread and the expected cost per experiment. This replaces `calibrate`'s checks that the metric repeats and that the cost is known.
- **Verification:** one fixed-sequence scenario test per metric type, added to `test/test-experiment.sh`. There is no Monte Carlo harness.
- **A metric missing from some samples stops the run with exit 5** when it is missing from some measurements of the same code (start's baseline, run's reference side or run's experiment side), as the old runner did. An experiment that adds or drops a metric nothing judges is not an error. *Reason:* a metric that comes and goes usually means `measure.sh` is broken, and gaps would make the sign test's count misleading. Nathan agreed on 2026-12-24.
- **No compatibility with the old runner.** There is no `calibrate` stub, no warning when a conf still sets `RUNS` or `NOISE`, and `history` and `report` don't render records in the old format. *Reason (Nathan):* "Preserving one run of history isn't worth the compat code." narthbugz run 1's records stay in its git trailers only.
- **The runner's own awk calls run under `LC_ALL=C`; CHECK_CMD and `measure.sh` keep the user's locale.** *Reason:* under a comma-decimal locale such as sv_SE, BSD awk read `3.758` as 3. That bug predates this design, and Nathan chose to fix it here. A global `export LC_ALL=C` was built first, but reviewers flagged that it changes child processes too: under the C locale, Ruby reads files as US-ASCII, so a check could fail only under the runner. Nathan chose to scope the fix to awk.
- **`report` shows pair gains, not distances from the baseline (added 2026-12-26).** Each row shows the median of its pair differences and its pair wins (for example `7/8`), both read from the `Samples` trailer. The headline adds up the kept experiments' median pair gains and labels the total as an estimate. *Reason:* the old row gain and headline compared medians measured at different times. In narthbugz run 2 a load spike after the baseline made a change that won 7 of 8 pairs show "gain −5.387". Nathan chose the sum over a final baseline-against-tip measurement and over having no headline. The sum overstates the total when kept changes cut the same cost. Wins count only the pairs that beat MIN_GAIN, as the keep rule does, so the wins column explains the verdict; Nathan chose this on 2026-12-27.
- **Rollout:** the narthbugz `cut-test-duration` copy is migrated once this ships. blog's `optimize-build` is pre-template and is left alone.

## Consequences

- An experiment costs at least 10 measurements, where it used to cost RUNS. The exception is a metric that was constant at baseline, which takes 4 (two pairs), and a limit-0 guard that fails on pair 1, which ends the experiment after 2. A 10-experiment narthbugz run takes 7 to 13 minutes instead of about 6.4.
- Noisy metrics can't keep anything in fewer than 5 pairs. With 5 pairs, a keep needs all 5 to favour the experiment.
- Clear losers also run the minimum of 5 pairs.
- Checking for a keep at pairs 5, 6, 7 and 8 makes the overall false-keep rate for a change with no effect 13/256 ≈ 5.1%, not 5%. This is accepted: tightening it would remove the one-spike tolerance at 8 pairs.
- Error rates are not measured, only shown correct in one scenario per type.
- A real but marginal regression just past a noisy guard's limit can slip through.
