# Ptest_Package_Stability

Stability: repeat `ptest-runner` for the package `ITERATIONS` times. Each run
must reach END with no unexpected FAIL, leave no `ptest-runner`/`run-ptest`
process behind, and report the same test total as iteration 1 with no fewer
PASS lines. A per-iteration table (rc, counts, elapsed, MemAvailable) is
printed; MemAvailable is informational only, not a gate.

## Standalone usage

```sh
cd Runner/suites/System/Ptest_Package_Stability
./run.sh [--package strace] [--iterations 2] [--timeout 900] [--expected-fail NAMES]
cat Ptest_Package_Stability.res
```

Every YAML parameter maps to the option of the same name and default. The
verdict is the same under LAVA and standalone. Evidence is kept in
`results/` and the decisive lines are printed to the console.

Options: `--package`, `--iterations`, `--timeout`, `--expected-fail`, `--ptest-root`, `--out-dir`.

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
