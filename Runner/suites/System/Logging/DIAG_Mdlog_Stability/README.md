# DIAG_Mdlog_Stability

Level: stability. Area: System/Logging. Requirement: PR45507.

## What it validates

Runs ITERATIONS (default 20) bounded diag_mdlog start/stop cycles per mode. Memory mode is the default option set; QDSS mode adds `-q <mask>` (and `-y`) and runs only where the help advertises `-q` and a CoreSight TMC sink exists on the Config 2/overlay image; without a sink the QDSS mode SKIPs naming the missing `/sys/bus/coresight/devices` TMC node. Each cycle must produce a non-empty log file in its run directory, stop on SIGINT (a stop that needed SIGTERM is counted and reported with the count; set `DIAG_MAX_TERM_STOPS=0` to FAIL on any; KILL is a FAIL), leave no diag_mdlog process and no new `/dev/diag*` holder, keep diag-router alive and add no NoC/SError/`qhs_qdss_cfg` or attributed CoreSight/diag fault block to the kernel log window. After the run the shell fd count must not grow. An empty QDSS log on a kernel without a CTCU byte-counter device is a FAIL that names qualcomm-linux/kernel#1796.

Built on `Runner/utils/lib_diag.sh` (tool inventory, router, start/stop helpers) and
`Runner/utils/lib_diag_cycle.sh` (cycle, kernel window, statistics).

## Build requirement

Config 2/overlay image only (on the debug distro too, only its overlay image qcom-multimedia-proprietary-image ships libdiag-bin); QDSS mode needs a CoreSight sink on that build. `DIAG_Mdlog_Stability_Memory.yaml` is the memory-only variant (memory mode only). `diag_mdlog` and `diag-router` come from libdiag-bin, which only the Config 2/overlay
image ships (meta-qcom-distro qcom-multimedia-proprietary-image.bb); base images, default or debug distro, SKIP.

## SKIP conditions

- `diag_mdlog` or `diag-router` not installed or not usable.
- A `diag_mdlog` session already running that the test did not start.
- The kernel log is not readable.
- QDSS mode: `-q` not advertised by `diag_mdlog` help, or no TMC sink under
  `/sys/bus/coresight/devices` (the reason is printed with the help line and the device list).

## Standalone usage

```sh
./run.sh --iterations 20 --modes auto
./run.sh --modes memory --iterations 5   # Config 2/overlay image, no CoreSight needed
```

Options (environment names in the YAML): `--modes`, `--dwell`, `--start-timeout`, `--stop-timeout`,
`--qdss-mask`, `--etr-size`, `--mask-file`, `--file-size`, `--file-count` plus the suite options in `--help`.
The result is written to `DIAG_Mdlog_Stability.res`; everything needed to debug a FAIL is printed to the console.
