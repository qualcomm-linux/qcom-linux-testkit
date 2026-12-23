# LSE_Atomics_Stability_Validation

Repeats the mixed round of
[LSE_Atomics_Concurrency_Validation](../../Concurrency/LSE_Atomics_Concurrency_Validation/README.md)
until `--iterations` or `--duration` is reached, whichever comes first. In
every iteration one worker pinned to each online CPU increments one shared
counter with LSE `LDADDAL` and `CASAL`, LL/SC `LDAXR`/`STLXR` and the
kernel's `FUTEX_WAKE_OP` add, and the counter must reach the exact total
with overlapping workers, each repeating its batch until all have started.
Without the `atomics` hwcap the test is skipped.

Every `--hotplug-every` iterations the highest-numbered secondary CPU with a
writable `online` control goes offline for one round on the remaining CPUs
and comes back online for a second round on all CPUs, which proves that a
CPU brought up again runs every atomic correctly. A CPU left offline is
brought back online on exit.

Every `--health-every` iterations, allocated file handles
(`/proc/sys/fs/file-nr`) must stay within `--max-file-growth` and the kernel
log must have no fault attributed to futex code, user fault signal
generation or frame setup, or CPU feature or hotplug code, including
capability conflicts of a CPU brought online. At the end unreclaimable slab and the task count must stay within
their limits and the online CPUs must be unchanged. The first failing
iteration is reported and its evidence kept. `iterations.tsv` holds one row
per iteration.

## Prerequisites

As for [LSE_Atomics_Concurrency_Validation](../../Concurrency/LSE_Atomics_Concurrency_Validation/README.md#prerequisites).
CPU hotplug needs root and a hotpluggable secondary CPU, otherwise those
rounds are skipped.

## Usage

```sh
./run.sh
./run.sh --duration 0 --iterations 500 --hotplug-every 10
```

| Option | Default | Meaning |
|---|---|---|
| `--iterations` | 0 | Iterations, 0 for no limit |
| `--duration` | 180 | Seconds, 0 for no limit |
| `--round-iterations` | 300000 | LDADDAL, CASAL and LL/SC increments per worker batch |
| `--futex-iterations` | 20000 | FUTEX_WAKE_OP increments per worker batch |
| `--hotplug-every` | 0 | CPU hotplug interval in iterations, 0 disables it (the YAML uses 5) |
| `--health-every` | 5 | Resource and kernel log check interval in iterations |
| `--max-file-growth` | 256 | Allowed growth of allocated file handles |
| `--max-slab-growth-kb` | 16384 | Allowed growth of unreclaimable slab |
| `--max-task-growth` | 32 | Allowed growth of the task count |
| `--timeout` | 300 | Limit per round in seconds |

Evidence is under `./results/LSE_Atomics_Stability_Validation/run-*`, and
the result in `LSE_Atomics_Stability_Validation.res`.
