# LSE_Atomics_Concurrency_Validation

Validates atomic operations under contention from every CPU. Workers are
pinned one per online CPU (`--workers-per-cpu` for more), wait for a common
start and then increment one shared 64-bit counter. A worker repeats its
batch of increments until every worker has started, so all of them contend
however fast the CPUs are and however late one of them is scheduled. The
rounds are:

| Round | Operation |
|---|---|
| `ldadd` | Armv8.1 LSE `LDADDAL` |
| `cas` | Armv8.1 LSE `CASAL` loop |
| `llsc` | LL/SC `LDAXR`/`STLXR` loop, the fallback without LSE |
| `futex` | `FUTEX_WAKE_OP` with `FUTEX_OP_ADD`, so the kernel increments the user word (`arch/arm64/include/asm/futex.h`, a privileged user access) |
| `mixed` | All of the above on the same counter from neighbouring CPUs, under a background load of exec loops and `stress-ng --switch` (when installed); the workers keep incrementing for `--load-seconds` |

Each round passes when:

- every worker exits successfully and ran on its CPU;
- the workers ran at the same time (their measured windows overlap, in the
  mixed round for at least 80 % of `--load-seconds`, most of it under the
  background load, which starts before them and lasts `--load-seconds`);
- the counter holds exactly the sum of the increments the workers report
  (with futex workers modulo 2^32, because `FUTEX_WAKE_OP` adds to the low
  32-bit word);
- for rounds without futex workers, the values the increments read are
  0 to total-1 each once (sum and sum of squares), so no two increments read
  the same value.

The kernel log of the run must have no fault attributed to futex code, the
signal generation and frame setup of user faults or CPU feature code; a
warning of another driver that merely entered through a system call does not
count. Without the `atomics` hwcap (Armv8.0 CPUs) the test is skipped,
because no LSE instruction can run. The skip reason names the cause, a
disabled kernel option (a platform configuration gap) or no system-wide
support, with the CPU MIDRs (a capability is system-wide only when every core
type has it).

The workers are the bundled `Runner/utils/arm64_hardening_client.py`, which
runs small AArch64 routines through python3 ctypes, because the images ship
no compiler. It maps them from a fresh file in the evidence directory.

## Prerequisites

- An arm64 kernel and `python3` with the `ctypes` module.
- A working directory that allows executable file mappings (not `noexec`).

## Usage

```sh
./run.sh
./run.sh --workers-per-cpu 2 --iterations 5000000
```

| Option | Default | Meaning |
|---|---|---|
| `--workers-per-cpu` | 1 | Workers pinned to each online CPU |
| `--iterations` | 1000000 | Increments per worker batch in the LDADDAL, CASAL and LL/SC rounds |
| `--futex-iterations` | 50000 | FUTEX_WAKE_OP increments per worker batch |
| `--load-seconds` | 20 | Background load during the mixed round, 0 disables it |
| `--timeout` | 300 | Limit per round in seconds, at least `--load-seconds` + 10 |

Evidence, with one directory per round, is under
`./results/LSE_Atomics_Concurrency_Validation/run-*`, and the result in
`LSE_Atomics_Concurrency_Validation.res`.
