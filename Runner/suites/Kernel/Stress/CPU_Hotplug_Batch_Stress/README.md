# CPU_Hotplug_Batch_Stress

Takes every controllable secondary CPU offline together, so the system runs on
the one retained CPU, checks that CPU stays online and schedulable, brings all
of them back and requires the initial online mask, for `--rounds` rounds,
optionally under `stress-ng` CPU load.

Uses runtime discovery on Yocto, Debian, Ubuntu and CentOS, including fixed-tool ramdisks. Yocto uses the image-provided tools. On Debian, Ubuntu and CentOS a missing required command is installed through the shared package provider (`Runner/config/pkg_command_map.conf`); a command that is still missing produces SKIP.

| Option | Default |
|---|---|
| `--timeout` | `60`, bounds each hotplug command |
| `--exercise` | `0` |
| `--rounds` | `5` |
| `--load-seconds` | `0`, no load |
| `--retries` | `3`, offline attempts on EBUSY |
| `--retry-delay` | `1` second |

Run from this suite directory:

```sh
./run.sh --exercise 1
./run.sh --exercise 1 --rounds 20
./run.sh --exercise 1 --rounds 10 --load-seconds 600
```

## Gap against the existing hotplug suites

`Kernel/Baseport/CPU_Hotplug_Stability` cycles one CPU at a time, boot CPU
last, with the other CPUs online. `Kernel/Baseport/CPU_Hotplug_Concurrency`
hotplugs CPUs concurrently with pinned load. Neither keeps all secondary CPUs
offline at the same time. This suite covers that state: the scheduler, timers,
RCU, IRQ affinity and workqueues migrating to a single CPU and spreading again,
round after round.

## Procedure and verdict

The retained CPU is the lowest runtime-online CPU permitted by the process
affinity/cpuset. Only initially online secondary CPUs in that permitted set
with a writable `cpuN/online` are changed.

Each round:

1. Starts a kernel log window with a kmsg mark (kernel_log_mark).
2. Takes the batch CPUs offline one after another, keeping the earlier ones
   offline (cpu_hotplug_batch_offline). Offline requests go through the
   shared cpu_hotplug_try_offline_with_retry, so a transient `-EBUSY` from
   `cpu_down()` is retried `--retries` times. A CPU that keeps returning
   EBUSY stays online and is logged, as that helper's contract allows. Any
   other failure, or a CPU that does not read back offline in `cpuN/online`
   and the online mask, FAILs.
3. Requires the retained CPU in the online mask and a task pinned to it with
   `taskset` to run. The time to offline the batch is logged.
4. Brings each offlined CPU back and requires it in the online mask and
   schedulable, then the initial online mask. The time is logged.
5. Judges the window with cpu_hotplug_scan_kernel_faults: CPU bring-up,
   PSCI and cpuidle failures, lockups, stalls, hung tasks and fault blocks
   whose stack names the hotplug or idle path FAIL. Other fault blocks, for
   example a driver warning from its own worker, are logged as warnings.

A round in which every batch CPU kept returning EBUSY SKIPs. With
`--load-seconds`, `stress-ng --cpu 0` runs for that long and must still be
running after the last round, so choose a duration that covers all rounds.

Cleanup stops the owned load worker, restores every CPU this test took offline
through cpu_hotplug_cleanup_registered and requires the initial online mask.

PASS requires at least one completed batch round. Logs are under
`./results/CPU_Hotplug_Batch_Stress/run-*`, each invocation starts fresh. The
result file is `./CPU_Hotplug_Batch_Stress.res`. Per-round kernel windows are
`kernel-roundN.log` with `kernel-faults-roundN.log` and
`kernel-other-roundN.log`.

State-changing tests require isolated hardware with no competing hotplug or
power manager.

Yocto parameters:

The Yocto definition explicitly selects `EXERCISE=1`. Direct invocation retains the passive `--exercise 0` default.

| Parameter | Default | CLI option |
| --- | --- | --- |
| `TIMEOUT` | `60` | `--timeout` |
| `EXERCISE` | `1` | `--exercise` |
| `ROUNDS` | `5` | `--rounds` |
| `LOAD_SECONDS` | `null` | `--load-seconds` |
| `RETRIES` | `null`, runner default `3` | `--retries` |
| `RETRY_DELAY` | `null`, runner default `1` | `--retry-delay` |

Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
SPDX-License-Identifier: BSD-3-Clause

## Image applicability

Traced at meta-qcom 57fe715f and meta-qcom-distro 6e214da. Every image runs
the linux-qcom 6.18 kernel (`recipes-kernel/linux/linux-qcom_6.18.bb`, SRCREV
76cf458b). It is configured from `defconfig`, `kernel/configs/hardening.config`,
`arch/arm64/configs/prune.config` and `arch/arm64/configs/qcom.config`. Two
builds add fragments:

- debug (`ci/debug.yml`, `DEBUG_BUILD = "1"`): `kernel/configs/debug.config`
  and `arch/arm64/configs/qcom_debug.config`;
- RT (`linux-qcom-rt_6.18.bb`): `arch/arm64/configs/rt.config`.

The base image is `qcom-multimedia-image`. The overlay image is
`qcom-multimedia-proprietary-image`, which does `require
qcom-multimedia-image.bb`, so userspace is the same on both. The distro sets
`INIT_MANAGER = "systemd"` in `conf/distro/include/qcom-base.inc`.

| Image | Verdict | Packaging |
|---|---|---|
| base | runs | CPU hotplug through `/sys/devices/system/cpu/cpuN/online` (arm64 `defconfig` SMP with PSCI CPU_OFF) |
| overlay | runs | as base |
| debug | runs | as base |
| RT | runs | as base |
