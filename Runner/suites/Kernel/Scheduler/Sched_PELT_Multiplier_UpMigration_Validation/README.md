# Sched_PELT_Multiplier_UpMigration_Validation

Starts a CPU-bound task pinned to a smallest-capacity CPU, lets it settle, widens the affinity to every usable CPU and measures the time until it runs on a higher-`cpu_capacity` CPU (misfit up-migration driven by PELT utilisation). Medians at `--high` versus `--low` multiplier are compared as in the ramp-up suite. SKIP when all CPUs have the same capacity.

Build requirement: base (default) image; the kernel must carry the PELT multiplier. Two interfaces are detected, in this order: the runtime sysctl `/proc/sys/kernel/sched_pelt_multiplier`, and the read-only boot parameter `/sys/module/kernel/parameters/sched_pelt_multiplier` (mode 0444, set by `kernel.sched_pelt_multiplier=1|2|4` on the kernel command line, as in the QLI 1.x 6.6 kernel). The console prints each path probed, its mode and the command-line token. Neither is in the qcom-next, 6.18 or 7.3-es kernels.

## Standalone usage

Copy the suite and `Runner/utils` to the target and run as root: `./run.sh [--low LOW] [--high HIGH] [--samples SAMPLES] [--timeout-ms TIMEOUT_MS] [--min-speedup MIN_SPEEDUP] [--cpu CPU]`. Every YAML param maps to the option of the same name with the same default (`LOW=1 HIGH=4 SAMPLES=5 TIMEOUT_MS=3000 MIN_SPEEDUP=1.0 CPU=auto`); no LAVA, controller or network is needed. Set `PELT_MULT_PATH` to probe only that path instead.

## SKIP conditions

neither the sysctl nor the boot parameter present (the message names both paths and the kernel release); the multiplier is a read-only boot parameter (comparing two multipliers needs runtime switching; the message names the path, its mode and the booted value); python3 or schedstat missing; for ramp-up: governor of the CPU is not schedutil, no cpufreq range, CPU never idles down to the floor; for up-migration: all CPUs share one capacity.
A missing kernel log only warns. FAIL messages print the deciding values.

Evidence is under `results/Sched_PELT_Multiplier_UpMigration_Validation/run-*/`.
