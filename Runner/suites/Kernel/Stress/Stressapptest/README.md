# Stressapptest memory validation

Validates checked memory traffic with `stressapptest`, without modifying cpuset
controllers. Missing stressapptest is installed through the configured package
provider on Debian, Ubuntu and CentOS/RHEL as root with recovery enabled.
Recovery needs a network: when none comes up, stressapptest is reported
unavailable (SKIP), while a failed install with a network up fails.
Yocto, `TESTKIT_IMAGE_ONLY=1`, dry runs and recovery opt-outs never install it.
Without an override or staged copy, image-only runs skip if stressapptest is absent.
Use `--binary /path/to/stressapptest` for a supplied file, including in image-only
mode. `--binary-dir DIR` (YAML `APP_FALLBACK_DIR`) names a staged copy, used only
when no stressapptest is installed, in place of package recovery. Lookup order is
`--binary`, then PATH, then `DIR/stressapptest`. A missing `DIR` or a `DIR`
without stressapptest fails, so a failed staging is not reported as a SKIP.
A staged file must be ELF for the running architecture, checked with `file`,
`readelf` or the ELF header. A `--binary` ELF for another architecture fails, a
non-ELF `--binary` such as a wrapper is left to the native `--help` probe. Missing
owner execute permission is then added to a `--binary` file when permitted, and
to a staged file only when it is owned by the test user or the test runs as root.
The selected path and its source are logged. The listener uses the same binary. Other missing tools, including `taskset` and `setsid`, skip.

Normal defaults are 300 seconds, 60% of effective available memory and one
copy worker per allowed online CPU. `--safe` uses 120 seconds, 35% memory,
512 MiB headroom and half the CPUs capped at four workers. The normal reserve
is 256 MiB. Cgroup limits, available memory and required native pages further
bound these choices. Explicit `-M` must fit the budget, zero is rejected.

```sh
./run.sh --safe
./run.sh -s 3600 --loops=8 -W
./run.sh -s 300 -i 1 -c 1 -C 1 --mem-pct=50
./run.sh -s 300 -f /path/to/scratch/new-file --filesize 67108864
```

`-W` uses checked warm copying. `-i`, `-c` and `-C` select invert, check-only
and extra CPU workers. `-m` overrides copy workers. `--mem-pct`, `--mem-cap-mb`,
`--mem-headroom-mb` and `--require-mem-mb` retain their equals-value forms.
`--cpu-list` restricts the allowed online CPUs. Native `--no_affinity` preserves
that externally enforced mask rather than remapping threads to other CPU IDs.

`-f` requires a new file on disk-backed storage, existing files are refused.
`--auto-disk` discovers a suitable mount, or use `--scratch-dir`. The default
file size is 8 MiB, bounded by available scratch space. Only the test-owned
file/directory is cleaned up. `--auto-net`
creates one memory-bounded local listener and checks readiness before the
client. It does not validate a physical NIC. Use `-n IPV4` for an existing
remote listener and `--listen` to serve a separately managed client.
`--auto` combines the two automatic modes. `-F` retains reduced-checking mode.

`-s` and `--loops` support short or endurance jobs. Configure LAVA action/job
and controller deadlines above total load time plus setup/cleanup allowances.
`--timeout-margin` controls the per-invocation allowance, default 120 seconds.
`--loop-delay` separates loops. Existing environment defaults remain supported.

Per-iteration logs remain under `logs/`, with a combined `Stressapptest.log`
or `-l` path. `--json` writes loop evidence and an aggregate. Native failures,
zero completed work and confirmed kernel faults prevent PASS. Unavailable
kernel logs warn, or fail with `--strict`. Dry runs report SKIP. The final
PASS/FAIL/SKIP is in `Stressapptest.res`, shared result publication exits zero.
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
errors always count. A kernel log that no longer covers the whole load fails, as in the other stress suites.

## Image applicability

| Image | stressapptest | Expected |
|---|---|---|
| Yocto base, overlay, debug, catchall, RT (meta-qcom-distro) | not shipped: no meta-qcom-distro image or packagegroup installs it (meta-oe has a recipe), so PR validation stages a binary through `--binary-dir` (YAML `APP_FALLBACK_DIR`) | PASS where the staged binary runs on every CPU; a binary built for newer instructions than a core implements FAILs with the signal at the `--help` probe or the load |
| Debian | `stressapptest` package, installed through the apt provider when missing | PASS; SKIP only when recovery has no network |
| Ubuntu | `stressapptest` from universe through the apt provider | PASS; SKIP only when recovery has no network |
| CentOS Stream | `stressapptest` from EPEL through the rpm provider | PASS; SKIP only when recovery has no network |
