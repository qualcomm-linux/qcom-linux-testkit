# Cache coherency stress

Runs stressapptest shared cache-line counter verification with at least two
allowed online CPUs. Requires completed counter increments, native success and
no new kernel faults. Requires stressapptest with `--cc_test` and
`--no_affinity`, plus taskset and setsid. Missing stressapptest is recovered
through configured packages on Debian, Ubuntu and CentOS/RHEL as root when
recovery is enabled, and reported unavailable (SKIP) when no network comes up
for that recovery. Yocto and `TESTKIT_IMAGE_ONLY=1` remain image-managed: they use PATH, then
the staged `--binary-dir`, and skip if neither has stressapptest (no Yocto image
ships it, see Image applicability).
Use `--binary /path/to/stressapptest` to select a supplied file, including in
image-only mode. `--binary-dir DIR` (YAML `APP_FALLBACK_DIR`) names a staged copy,
used only when no stressapptest is installed, in place of package recovery. A
missing `DIR` or a `DIR` without stressapptest fails. A staged file must be ELF
for the running architecture, a `--binary` ELF for another architecture fails.
Missing owner execute permission is added to a `--binary` file when permitted,
and to a staged file only when it is owned by the test user or the test runs as
root. The selected path and its source are logged.
Other missing tools and unsupported capabilities skip before execution.

```sh
./run.sh --duration 3600 --repeat 8
```

`--cpu-list` restricts scheduling. Native stressapptest chooses its coherency
thread count from configured CPUs. The initialization memory budget is bounded
by current availability, headroom and a configurable 32 MiB cap, it does not
claim a whole-memory integrity test. Set LAVA deadlines above requested load
time plus setup/cleanup allowances. Per-iteration logs remain under `logs/`.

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

| Image | stressapptest | Expected |
|---|---|---|
| Yocto base, overlay, debug, catchall, RT (meta-qcom-distro) | not shipped: no meta-qcom-distro image or packagegroup installs it (meta-oe has a recipe), so PR validation stages a binary through `--binary-dir` (YAML `APP_FALLBACK_DIR`) | PASS where the staged binary runs on every CPU; a binary built for newer instructions than a core implements FAILs with the signal at the `--help` probe or the load |
| Debian | `stressapptest` package, installed through the apt provider when missing | PASS; SKIP only when recovery has no network |
| Ubuntu | `stressapptest` from universe through the apt provider | PASS; SKIP only when recovery has no network |
| CentOS Stream | `stressapptest` from EPEL through the rpm provider | PASS; SKIP only when recovery has no network |
