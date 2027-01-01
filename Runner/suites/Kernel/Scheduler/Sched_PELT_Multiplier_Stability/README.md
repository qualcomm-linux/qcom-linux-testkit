# Sched_PELT_Multiplier_Stability

Each iteration switches the multiplier between `--low` and `--high`, measures one ramp-up and one up-migration at each, and records the row in `iterations.txt`. FAIL at the first iteration whose switch is not accepted or whose measurement is invalid; at the end the median ramp-up at `--high` must be below `--low`, file handles, tasks, slab and kernel memory growth are within the limits and no scheduler fault block appeared. `--duration` > 0 loops by time instead.

Build requirement: base (default) image; the kernel must carry the PELT multiplier. Two interfaces are detected, in this order: the runtime sysctl `/proc/sys/kernel/sched_pelt_multiplier`, and the read-only boot parameter `/sys/module/kernel/parameters/sched_pelt_multiplier` (mode 0444, set by `kernel.sched_pelt_multiplier=1|2|4` on the kernel command line, as in the QLI 1.x 6.6 kernel). The console prints each path probed, its mode and the command-line token. Neither is in the qcom-next, 6.18 or 7.3-es kernels.

## Standalone usage

Copy the suite and `Runner/utils` to the target and run as root: `./run.sh [--iterations ITERATIONS] [--duration DURATION] [--low LOW] [--high HIGH] [--timeout-ms TIMEOUT_MS] [--mem-growth-kb MEM_GROWTH_KB] [--cpu CPU]`. Every YAML param maps to the option of the same name with the same default (`ITERATIONS=6 DURATION=0 LOW=1 HIGH=4 TIMEOUT_MS=3000 MEM_GROWTH_KB=20480 CPU=auto`); no LAVA, controller or network is needed. Set `PELT_MULT_PATH` to probe only that path instead.

## SKIP conditions

neither the sysctl nor the boot parameter present (the message names both paths and the kernel release); the multiplier is a read-only boot parameter (switching needs a writable interface; the message names the path, its mode and the booted value); python3 or schedstat missing; for ramp-up: governor of the CPU is not schedutil, no cpufreq range, CPU never idles down to the floor; for up-migration: all CPUs share one capacity.
A missing kernel log only warns. FAIL messages print the deciding values.

Evidence is under `results/Sched_PELT_Multiplier_Stability/run-*/`.
