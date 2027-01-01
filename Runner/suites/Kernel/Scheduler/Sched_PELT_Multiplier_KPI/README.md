# Sched_PELT_Multiplier_KPI

Measures ramp-up time (ms) and up-migration latency (ms) of a CPU-bound task at each multiplier in `--values`: one warm-up and `--samples` samples, median/min/max printed and written to `results/Sched_PELT_Multiplier_KPI/run-*/kpi.tsv`. Goals are optional and never invented: `--max-ramp-ms` (per-multiplier median) and `--min-speedup` (first/last multiplier ramp-up ratio). PASS when the measurement completed with verified data.

Build requirement: base (default) image; the kernel must carry the PELT multiplier. Two interfaces are detected, in this order: the runtime sysctl `/proc/sys/kernel/sched_pelt_multiplier`, and the read-only boot parameter `/sys/module/kernel/parameters/sched_pelt_multiplier` (mode 0444, set by `kernel.sched_pelt_multiplier=1|2|4` on the kernel command line, as in the QLI 1.x 6.6 kernel). The console prints each path probed, its mode and the command-line token. Neither is in the qcom-next, 6.18 or 7.3-es kernels.

## Standalone usage

Copy the suite and `Runner/utils` to the target and run as root: `./run.sh [--values VALUES] [--samples SAMPLES] [--timeout-ms TIMEOUT_MS] [--cpu CPU] [--max-ramp-ms MAX_RAMP_MS] [--min-speedup MIN_SPEEDUP]`. Every YAML param maps to the option of the same name with the same default (`VALUES=1 2 4 SAMPLES=5 TIMEOUT_MS=3000 CPU=auto MAX_RAMP_MS=unset MIN_SPEEDUP=unset`); no LAVA, controller or network is needed. Set `PELT_MULT_PATH` to probe only that path instead.

## SKIP conditions

neither the sysctl nor the boot parameter present (the message names both paths and the kernel release); with a read-only boot parameter only the booted multiplier is measured, and a `--min-speedup` goal is recorded as SKIP (one boot runs one multiplier); python3 or schedstat missing; for ramp-up: governor of the CPU is not schedutil, no cpufreq range, CPU never idles down to the floor; for up-migration: all CPUs share one capacity.
A missing kernel log only warns. FAIL messages print the deciding values.

Evidence is under `results/Sched_PELT_Multiplier_KPI/run-*/`.
