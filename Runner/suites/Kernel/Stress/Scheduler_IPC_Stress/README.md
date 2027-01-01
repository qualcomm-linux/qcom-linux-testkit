# Scheduler and IPC stress

Runs stress-ng context-switch, futex and pipe workloads together. Requires
positive completed operations from all three, native success and no new kernel
faults. Requires stress-ng, taskset and setsid. Missing stress-ng is recovered
through configured packages on Debian, Ubuntu and CentOS/RHEL as root when
recovery is enabled, and reported unavailable (SKIP) when no network comes up
for that recovery. Yocto and `TESTKIT_IMAGE_ONLY=1` remain image-managed,
using PATH and skipping if stress-ng is absent.
Use `--binary /path/to/stress-ng` to select a supplied file, including in
image-only mode. Missing owner execute permission is added when permitted.
Other missing tools and unsupported stressors skip before execution.

```sh
./run.sh --duration 3600 --repeat 8
```

`--workers` controls instances per stressor, defaulting to the allowed online
CPU count. Workers can spawn children. `--cpu-list` restricts the CPU set.
Set LAVA deadlines above the total duration plus setup/cleanup allowances.
Logs remain under `logs/`, and failure or cancellation prevents PASS.

Kernel faults are read between kernel log markers written at the load start
and at each check, from a `/dev/kmsg` copy (`kmsg.log`) when it holds the whole
window, else from dmesg. Oopses, BUGs, panics and other crash reports always
count. A `WARNING:`, UBSAN or `refcount_t:` report whose header, call trace,
`Workqueue:` function, CPU line and lockdep task lines name none of the
scheduler, IPC, memory, block and filesystem code the load runs, nor the
stress tool's tasks, is printed as an other kernel fault and does not count,
like SMMU fault reports. A report raised in interrupt context names the task it interrupted, so its
CPU, `Comm:` and `Workqueue:` lines and the frames below the interrupt entry do
not attribute it; only the source path and function in its header and the frames above the interrupt entry do. A lockdep report counts only through its own task, acquisition site and stack backtrace, never through the saved traces of other contexts it prints. The console prints the scan parameters as `[KERNEL-SCAN]` lines, one `rule=` line per fault naming the line part that counted it (`header`, `frame`, `context`, `severe`, `crash`) or why it was dropped (`no-attribution`, `irq-context`, `smmu`), and a faults/counted/other/severe summary; a FAIL names the count and the first counted line. Lockups, hung tasks, RCU stalls,
OOM, memory accounting or page state errors, SErrors and I/O or filesystem
errors always count. A kernel log that no longer covers the whole load fails the test.

Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
SPDX-License-Identifier: BSD-3-Clause

## Image applicability

| Image | stress-ng | Expected |
|---|---|---|
| Yocto images built on `qcom-console-image` (the base and overlay multimedia images on the default, debug, catchall and RT distros, and the networking and container images) | shipped: `packagegroup-qcom-utilities-profile-utils` lists `stress-ng` and `qcom-console-image.bb` installs it | PASS; a missing tool on these images is an image regression, which the per-image expectation of the validation run flags |
| Yocto `qcom-minimal-image` | not shipped: [qcom-minimal-image.bb](https://github.com/qualcomm-linux/meta-qcom-distro/blob/330e65edac8a1bf652fa56435ba6de53128d28e2/recipes-products/images/qcom-minimal-image.bb#L12-L15) installs only the `bluetooth-utils` and `filesystem-utils` subpackages of `packagegroup-qcom-utilities` | SKIP, naming the missing tool |
| Debian, Ubuntu | `stress-ng` package, installed through the apt provider when missing | PASS; SKIP only when recovery has no network |
| CentOS Stream | `stress-ng` from AppStream through the rpm provider | PASS; SKIP only when recovery has no network |
