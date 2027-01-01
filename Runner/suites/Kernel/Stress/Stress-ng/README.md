# Stress-ng stability validation

Validates bounded CPU/matrix, memory and file-I/O loads with `stress-ng`.
Missing stress-ng is installed through the configured package provider on
Debian, Ubuntu and CentOS/RHEL when running as root with recovery enabled.
Recovery needs a network: when none comes up, stress-ng is reported
unavailable (SKIP), while a failed install with a network up fails.
Yocto, `TESTKIT_IMAGE_ONLY=1`, dry runs and recovery opt-outs never install it.
Without an override, image-only runs use PATH and skip if stress-ng is absent.
Provide `--binary /path/to/stress-ng` to use a supplied file, including in
image-only mode. Missing owner execute permission is added when permitted.
Other missing prerequisites, including `taskset` and `setsid`, skip.

The default selection runs CPU/matrix for 60 seconds, then VM/HDD for 60 seconds.
`--sets vm` isolates memory, `--sets io` isolates file I/O, and `--sets mixed`
runs CPU, memory and file I/O concurrently. CPU/matrix retains one worker of
**each** type per allowed online CPU. VM/HDD use one worker each, avoiding
version-dependent multiplication of memory and file-size budgets.

```sh
./run.sh --sets cpu --p1 300
./run.sh --sets vm --p2 3600 --repeat 8 --mem-frac 35
./run.sh --sets mixed --p2 28800 --mem-frac 50 --scratch-dir /path/to/scratch
./run.sh --sets vm --p2 300 --vm-keep 0 --stability 8
```

Memory uses current availability and cgroup headroom, with `--mem-frac`,
`--mem-headroom-mb` and optional `--mem-cap-mb`. File I/O needs a writable,
disk-backed `--scratch-dir` or a discovered suitable mount. `--disk-frac` and
optional `--disk-cap-mb` bound file space while retaining filesystem headroom.
Only test-owned scratch data is removed. `--cpu-list` restricts allowed CPUs.

`--p1` controls CPU phase seconds and `--p2` controls other phase seconds.
`--repeat` repeats the selection, while `--stability` selects a total load
window in hours. LAVA action/job and controller deadlines must allow the
requested time plus setup/cleanup. The default per-invocation margin is 120
seconds, configurable with `--timeout-margin`.

Native options can follow `--`, or use `--stressng-args` with quoted arguments.
`--autosize` adds missing VM/HDD budgets, `--append-defaults` adds verification
and metrics, and `--by-class` selects explicit native classes. Use
`--command-timeout` to bound a custom sequential run across multiple stressors.
`--temp-limit` requires native tool support and otherwise skips explicitly.

`--dry-run` validates arguments but reports SKIP because no load ran. Normal
PASS requires native completion, positive operations from every built-in
stressor and no captured kernel faults. Logs remain under `logs/`, separated
by invocation, iteration and workload. `Stress-ng.res` contains the final
PASS/FAIL/SKIP verdict, and shared LAVA orchestration exits zero after publication.
Use `--help` for the complete CLI.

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
