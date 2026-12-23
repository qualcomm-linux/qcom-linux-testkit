# PAuth_Concurrency_Validation

Validates Armv8.3 pointer authentication for user space with many tasks at
once, which exercises the kernel's per-task key setup on exec, key
inheritance on fork, key switching on every context switch and the
`PR_PAC_RESET_KEYS` interface. [Kernel_PAuth_Validation](../../Baseport/Kernel_PAuth_Validation/README.md)
covers the kernel's own return address signing.

One worker per online CPU (`--workers-per-cpu` for more), each a separately
executed process, waits for a common start and then:

1. signs 8 pointer and modifier pairs with `PACIA` and `PACGA`, and checks
   that `AUTIA` and `XPACI` give back each pointer;
2. migrates through every online CPU at least `--passes` times, and for as
   long as the background load runs, and checks that every CPU produces the
   same signatures and authenticates them;
3. forks a child that signs the same pairs (fork keeps the keys), calls
   `prctl(PR_PAC_RESET_KEYS)` and signs again (new keys), without returning
   through frames signed with the old keys;
4. expects, in child processes on its CPU, a load through a pointer
   authenticated with the wrong modifier and a return through a corrupted
   signed return address (`PACIASP`/`AUTIASP`) to trap: `SIGILL/ILL_ILLOPN`
   with FPAC, `SIGSEGV` otherwise. The children exit from their own signal
   handler, so no core dump or unhandled-signal report is produced.

Meanwhile a background load of exec loops and `stress-ng --switch` (when
installed) keeps new processes with their own keys switching on every CPU.

Every `AUTIA` that must succeed runs in a child process too, so a wrong
trap is reported as a named failure, and every failure is printed as soon as
it is found.

The test passes when every worker passed, the workers ran together for at
least 80 % of `--load-seconds` (the background load starts before them and
lasts `--load-seconds`, so it covers most of that window), every worker's
signature set differs from all others (exec gives each process its own keys),
the background load ran without a failure and the kernel log has no fault
attributed to pointer authentication, the FPAC trap or the signal generation
and frame setup of user faults. Without the `paca` hwcap the test is skipped.
The skip reason names the cause: a kernel command line override (such as
`arm64.nopauth`), a disabled kernel option, which is a platform
configuration gap, or no system-wide support, with the CPU MIDRs (a
capability is system-wide only when every core type has it).

The workers are the bundled `Runner/utils/arm64_hardening_client.py`, which
runs small AArch64 routines through python3 ctypes. The log also reports
whether the image's `python3` and `cat` are built with PAC and BTI markings.

## Prerequisites

- An arm64 kernel and `python3` with the `ctypes` module.
- A working directory that allows executable file mappings (not `noexec`).

## Usage

```sh
./run.sh
./run.sh --workers-per-cpu 4 --passes 10 --load-seconds 60
```

| Option | Default | Meaning |
|---|---|---|
| `--workers-per-cpu` | 1 | Workers homed on each online CPU |
| `--passes` | 3 | Minimum migrations of each worker through all CPUs |
| `--load-seconds` | 30 | Background load, during which the workers keep migrating, 0 disables it |
| `--timeout` | 300 | Limit for the workers in seconds, at least `--load-seconds` + 10 |

Evidence is under `./results/PAuth_Concurrency_Validation/run-*`, and the
result in `PAuth_Concurrency_Validation.res`.
