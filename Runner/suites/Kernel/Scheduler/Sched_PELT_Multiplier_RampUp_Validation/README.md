# Sched_PELT_Multiplier_RampUp_Validation

Pins a 100% CPU-bound task to the lowest-capacity CPU (`--cpu auto`), lets the CPU idle down to the policy floor, then measures the time until `scaling_cur_freq` reaches 90% of the policy range. Warm-up plus `--samples` samples at `--low` and at `--high` multiplier; the median at `--high` must be shorter than at `--low` (ratio above `--min-speedup`). Requires the schedutil governor (it is the governor that follows PELT utilisation).

Build requirement: base (default) image; the kernel must carry the PELT multiplier. Two interfaces are detected, in this order: the runtime sysctl `/proc/sys/kernel/sched_pelt_multiplier`, and the read-only boot parameter `/sys/module/kernel/parameters/sched_pelt_multiplier` (mode 0444, set by `kernel.sched_pelt_multiplier=1|2|4` on the kernel command line, as in the QLI 1.x 6.6 kernel). The console prints each path probed, its mode and the command-line token. Neither is in the qcom-next, 6.18 or 7.3-es kernels.

## Standalone usage

Copy the suite and `Runner/utils` to the target and run as root: `./run.sh [--low LOW] [--high HIGH] [--samples SAMPLES] [--timeout-ms TIMEOUT_MS] [--min-speedup MIN_SPEEDUP] [--cpu CPU]`. Every YAML param maps to the option of the same name with the same default (`LOW=1 HIGH=4 SAMPLES=5 TIMEOUT_MS=3000 MIN_SPEEDUP=1.0 CPU=auto`); no LAVA, controller or network is needed. Set `PELT_MULT_PATH` to probe only that path instead.

## SKIP conditions

neither the sysctl nor the boot parameter present (the message names both paths and the kernel release); the multiplier is a read-only boot parameter (comparing two multipliers needs runtime switching; the message names the path, its mode and the booted value); python3 or schedstat missing; for ramp-up: governor of the CPU is not schedutil, no cpufreq range, CPU never idles down to the floor; for up-migration: all CPUs share one capacity.
A missing kernel log only warns. FAIL messages print the deciding values.

Evidence is under `results/Sched_PELT_Multiplier_RampUp_Validation/run-*/`.
