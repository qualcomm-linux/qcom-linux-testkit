# Sched_PELT_Multiplier_Validation

Functional validation of the PELT multiplier (`sched_pelt_multiplier`), a downstream kernel feature that scales the PELT half-life (1 = 32 ms, 2 = 16 ms, 4 = 8 ms). Default (base) build.

Cases: every value in `--values` is written and read back; every value in `--invalid` must be rejected (non-zero write status) and leave the last valid value unchanged; the value is re-read `--reads` times, `--hold-seconds` apart, under a CPU-bound loop; the original value is written back. The cleanup restores the original on every exit.

Read-only boot parameter: the runtime write, invalid-value and restore cases do not apply. Instead the booted value must be one of `--values`, must equal the `kernel.sched_pelt_multiplier=` token (1 when the token is absent or not an accepted value), a runtime write of another value must be refused with the value unchanged, and the persistence case runs on the booted value.

Build requirement: base (default) image; the kernel must carry the PELT multiplier. Two interfaces are detected, in this order: the runtime sysctl `/proc/sys/kernel/sched_pelt_multiplier`, and the read-only boot parameter `/sys/module/kernel/parameters/sched_pelt_multiplier` (mode 0444, set by `kernel.sched_pelt_multiplier=1|2|4` on the kernel command line, as in the QLI 1.x 6.6 kernel). The console prints each path probed, its mode and the command-line token. Neither is in the qcom-next, 6.18 or 7.3-es kernels.

## Standalone usage

Copy the suite and `Runner/utils` to the target and run as root: `./run.sh [--values VALUES] [--invalid INVALID] [--hold-seconds HOLD_SECONDS] [--reads READS]`. Every YAML param maps to the option of the same name with the same default (`VALUES=1 2 4 INVALID=3 0 abc HOLD_SECONDS=3 READS=5`); no LAVA, controller or network is needed. Set `PELT_MULT_PATH` to probe only that path instead.

## SKIP conditions

neither the sysctl nor the boot parameter present (the message names both paths and the kernel release); python3 or schedstat missing; for ramp-up: governor of the CPU is not schedutil, no cpufreq range, CPU never idles down to the floor; for up-migration: all CPUs share one capacity.
A missing kernel log only warns. FAIL messages print the deciding values.

Evidence is under `results/Sched_PELT_Multiplier_Validation/run-*/`.
