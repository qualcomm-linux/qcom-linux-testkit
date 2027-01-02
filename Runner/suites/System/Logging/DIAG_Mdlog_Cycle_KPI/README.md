# DIAG_Mdlog_Cycle_KPI

Level: kpi. Area: System/Logging. Requirement: PR45507.

## What it validates

Measures, per mode, the time from launch to the first non-empty log file (ms, polled at 0.1 s where `sleep` supports it, clock resolution 10 ms), the stop latency (ms) and the bytes logged per cycle (and bytes/s over the dwell) after `--warmup` unsampled cycles and `--samples` samples. min/median/max go to the console and `results/DIAG_Mdlog_Cycle_KPI/kpi.tsv`. A failed cycle or no valid latency sample is an invalid measurement and FAILs. Optional goals: `--max-start-ms`, `--min-bytes` (none by default).

Built on `Runner/utils/lib_diag.sh` (tool inventory, router, start/stop helpers) and
`Runner/utils/lib_diag_cycle.sh` (cycle, kernel window, statistics).

## Build requirement

Config 2/overlay image only (on the debug distro too, only its overlay image qcom-multimedia-proprietary-image ships libdiag-bin); QDSS mode needs a CoreSight sink on that build. `diag_mdlog` and `diag-router` come from libdiag-bin, which only the Config 2/overlay
image ships (meta-qcom-distro qcom-multimedia-proprietary-image.bb); base images, default or debug distro, SKIP.

## SKIP conditions

- `diag_mdlog` or `diag-router` not installed or not usable.
- A `diag_mdlog` session already running that the test did not start.
- The kernel log is not readable.
- QDSS mode: `-q` not advertised by `diag_mdlog` help, or no TMC sink under
  `/sys/bus/coresight/devices` (the reason is printed with the help line and the device list).

## Standalone usage

```sh
./run.sh --samples 10 --warmup 2 --modes auto
```

Options (environment names in the YAML): `--modes`, `--dwell`, `--start-timeout`, `--stop-timeout`,
`--qdss-mask`, `--etr-size`, `--mask-file`, `--file-size`, `--file-count` plus the suite options in `--help`.
The result is written to `DIAG_Mdlog_Cycle_KPI.res`; everything needed to debug a FAIL is printed to the console.
