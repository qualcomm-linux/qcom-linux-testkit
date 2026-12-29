# Strace_KPI

KPI measurement of strace tracing cost: wall time of a fork-heavy shell workload untraced and under strace -f with a syscall filter, overhead ratio and records per second, with warm-up and several samples (median/min/max).

Level: kpi. Build: base image (also present on overlay/debug images that include the console image package groups).

## Cases

Metrics: untraced time, traced time (ms), traced/untraced percent, execve records per second; median/min/max in `results/Strace_KPI/summary.tsv`, raw samples in `kpi.tsv`. The overhead goal is optional and never defaulted.

## Image matrix

| Image | strace | Expectation |
| --- | --- | --- |
| base (qcom-console-image and images requiring it) | `strace` in `packagegroup-qcom-utilities-debug-utils` (meta-qcom-distro `recipes-products/packagegroups/packagegroup-qcom-utilities.bb`, pulled by `qcom-console-image.bb`) | present: FAIL when missing |
| overlay / multimedia | inherits qcom-console-image | same as base |
| minimal image | not packaged | SKIP when `--require-strace false` |

## Parameters

- `--require-strace` (YAML `REQUIRE_STRACE`, default `true`): the base image packages strace, so a missing binary FAILs; pass `false` to SKIP on images that omit it.
- `--samples` (YAML `SAMPLES`, default `7`): measured samples per mode
- `--warmup` (YAML `WARMUP`, default `2`): warm-up runs per mode, not measured
- `--forks` (YAML `FORKS`, default `60`): child processes started by the workload
- `--max-overhead-pct` (YAML `MAX_OVERHEAD_PCT`, default ``): optional goal: fail when median traced time exceeds this percent of the untraced median (empty = report only)

## SKIP reasons

- strace absent and `--require-strace false`.
- ptrace blocked in the environment (probe `strace -- true` fails with a permission error).

## Standalone usage

Copy the repository (or `Runner/utils` and this folder) to the target and run as root:

```sh
cd Runner/suites/System/Strace_KPI
./run.sh --help
./run.sh
```

The verdict is written to `Strace_KPI.res`; evidence is kept under `results/Strace_KPI/run-*`. No LAVA, network or controller is needed and the console output carries every decisive value.
