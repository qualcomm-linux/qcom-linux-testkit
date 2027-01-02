# Ptest_Package_KPI

KPI: wall time of `ptest-runner PACKAGE` (monotonic clock, ms) and tests per
second over `WARMUP` discarded and `SAMPLES` measured runs. The table is
written to `results/<package>_kpi.tsv` and printed with median, min and max.
`MAX_MEDIAN_S` is an optional goal (0 disables it); PASS means every run was
a valid ptest result, FAIL on an invalid run or a missed supplied goal.

## Standalone usage

```sh
cd Runner/suites/System/Ptest_Package_KPI
./run.sh [--package strace] [--warmup 1] [--samples 2] [--timeout 900] [--max-median-s 0]
cat Ptest_Package_KPI.res
```

Every YAML parameter maps to the option of the same name and default. The
verdict is the same under LAVA and standalone. Evidence is kept in
`results/` and the decisive lines are printed to the console.

Options: `--package`, `--warmup`, `--samples`, `--timeout`, `--max-median-s`, `--expected-fail`, `--ptest-root`, `--out-dir`.

## Image matrix

| Image | ptest-runner / package ptest | Expectation |
|---|---|---|
| Image that installs `ptest-runner` and `<package>-ptest` (`ptest` distro feature plus the `ptest-pkgs` image feature or the packages listed) | present | run and judge |
| Base and overlay multimedia images (no qcom image installs ptest packages), OSTree/SOTA builds (`ptest` opted out in meta-qcom-distro `conf/distro/include/qcom-distro-sota.inc`) | absent | SKIP naming the missing `ptest-runner` or `/usr/lib/<package>/ptest` |

Packaging of the ptest subpackages beyond the meta-qcom recipes that ship a
`run-ptest` (for example fastrpc, protobuf) was not traced in the
meta-qcom-distro image recipes; the runtime check decides, and the suite
SKIPs only when `ptest-runner` or the package `ptest` directory is absent.
The suite never changes the SELinux mode or remounts `/`; the mode and the
root mount options are printed so a failure caused by an enforcing or
read-only root can be read from the log.
