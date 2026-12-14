# Two test suites side by side

Five of five pairs passed, and no spec failed only side by side. Running two suites at once made each about 36 seconds slower.

- **Commit:** `f3783e258e08f424cfaf61eb8e3d80fc995cbb34`, the branch's code; only this file and a line of `.claude/CLAUDE.md` came after it
- **Command:** `bundle exec rspec` in each of two worktrees, the serial command the `verify` check runs under the `test-db` lock
- **Date:** 2026-12-13, 22:37, to 2026-12-14, 00:14
- **Machine:** Apple M4 Max, 14 cores (10 performance), 36 GB, macOS 27.0.1
- **Ruby:** 4.0.0

## Runs

Every suite ran 25,919 examples with 0 failures and 7 pending. Load is the 1-minute average when the run began and when that suite ended.

| Run | Suite a | Suite b | Load at start | Load at end (a, b) | Result |
|---|---|---|---|---|---|
| Alone | 15m39s | | 10.9 | 7.3 | passed |
| Pair 1 | 16m13s | 16m12s | 7.3 | 10.4, 10.6 | passed |
| Pair 2 | 16m21s | 16m09s | 10.4 | 8.9, 9.2 | passed |
| Pair 3 | 16m17s | 16m20s | 8.9 | 9.6, 9.2 | passed |
| Pair 4 | 15m46s | 16m11s | 9.2 | 9.6, 9.1 | passed |
| Pair 5 | 16m21s | 16m35s | 9.1 | 9.2, 9.0 | passed |

- **Pairs:** 5 run, 5 finished, 5 passed
- **Wall time:** 15m39s alone; median 16m15s side by side, slowest 16m35s. The `verify` check allows 40 minutes.
- **Failed only side by side:** none
- **Also failed alone:** none
- **Fixed because of these pairs:** nothing. `spec/system/script/r2_reboot_drill_spec.rb` was fixed before them: it failed when any other checkout committed or added a worktree while it ran.

## Limits

- Five pairs miss rare failures. A spec that fails in 1 pair of 20 would get through five pairs about three times in four.
- One run alone is a small baseline. The 23 earlier `verify` runs of this suite from 2026-12-05 to 2026-12-13 took 15m27s to 17m46s, which agrees with it. Two of them failed, one example each, in `spec/system/workspace/dev_runner_spec.rb:777` and `spec/system/workspace/step_expect_fail_cli_spec.rb:51`, so the suite can fail now and then without a second one beside it.
- Other work was running on the machine throughout, as the load before pair 1 shows.
- This measured two serial suites. Three at once, and two runs of `script/parallel-spec` at once, were not tried.

## Run it again

```
script/side-by-side-specs --alone 1 --pairs 5
```

It takes about 1h40m. Results and logs go to `tmp/side-by-side-specs`; `script/side-by-side-specs --report` prints them again, and a later call adds to them.

The exit code and `ok` judge everything in the results directory, so an old failure there still counts: after a fix, give a new `--out`. Keep at least one run alone at each commit. Without one, every spec that fails in a pair is listed as failing only side by side.

Two suites can run side by side: yes, because all five pairs passed at one commit and no spec file failed only side by side.
