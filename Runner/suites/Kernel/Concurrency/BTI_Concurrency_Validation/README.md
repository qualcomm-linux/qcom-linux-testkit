# BTI_Concurrency_Validation

Validates Armv8.5 Branch Target Identification enforcement for user space on
every CPU with many tasks at once. [BTI_Validation](../../Baseport/BTI_Validation/README.md)
checks the capability, the kernel configuration and that BTI-marked image
binaries get guarded mappings. This test proves that the guard is enforced.

One worker per online CPU (`--workers-per-cpu` for more) maps the same code
twice, with `PROT_BTI` (guarded) and without, waits for a common start and
then:

1. checks that `/proc/self/smaps` shows the `bt` VmFlag on the guarded
   mapping and not on the unguarded one;
2. calls a routine without a landing pad in the unguarded mapping (control);
3. migrates through every online CPU at least `--passes` times, and for as
   long as the background load runs; on each CPU it makes an indirect call
   (`BLR`) to a `BTI c` landing pad in the guarded mapping, and an indirect
   call to the routine without a landing pad, which must trap with
   `SIGILL/ILL_ILLOPC` (`do_el0_bti` in `arch/arm64/kernel/traps.c`).

The calls of steps 2 and 3 run in child processes pinned to the CPU, which
exit from their own signal handler, so no core dump or unhandled-signal
report is produced and a wrong trap is reported as a named failure.

Meanwhile a background load of exec loops and `stress-ng --switch` (when
installed) runs on every CPU. The test passes when every worker passed, the
workers ran together for at least 80 % of `--load-seconds` (the background
load starts before them and lasts `--load-seconds`, so it covers most of that
window), the background load ran without a failure and the kernel log has no fault
attributed to BTI or the signal generation and frame setup of user faults.
Without the `bti` hwcap the test is skipped.
The skip reason names the cause: a kernel command line override (such as
`arm64.nobti`), a disabled kernel option, which is a platform
configuration gap, or no system-wide support, with the CPU MIDRs (a
capability is system-wide only when every core type has it).

The workers are the bundled `Runner/utils/arm64_hardening_client.py`, which
runs small AArch64 routines through python3 ctypes. The log also reports
whether the image's `python3` and `cat` are built with BTI and PAC markings.

## Prerequisites

- An arm64 kernel and `python3` with the `ctypes` module.
- A working directory that allows executable file mappings (not `noexec`).

## Usage

```sh
./run.sh
./run.sh --workers-per-cpu 4 --passes 10
```

| Option | Default | Meaning |
|---|---|---|
| `--workers-per-cpu` | 1 | Workers homed on each online CPU |
| `--passes` | 3 | Minimum migrations of each worker through all CPUs |
| `--load-seconds` | 30 | Background load, during which the workers keep migrating, 0 disables it |
| `--timeout` | 300 | Limit for the workers in seconds, at least `--load-seconds` + 10 |

Evidence is under `./results/BTI_Concurrency_Validation/run-*`, and the
result in `BTI_Concurrency_Validation.res`.
