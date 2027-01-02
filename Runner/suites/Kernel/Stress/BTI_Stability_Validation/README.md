# BTI_Stability_Validation

Repeats the worker round of
[BTI_Concurrency_Validation](../../Concurrency/BTI_Concurrency_Validation/README.md), one
worker per online CPU, until `--iterations` or `--duration` is reached,
whichever comes first. Every iteration needs the `bt` VmFlag on every
guarded mapping, the landing pad accepted and the indirect call without one
trapped with `SIGILL/ILL_ILLOPC` on every CPU.

Every `--hotplug-every` iterations the highest-numbered secondary CPU with a
writable `online` control goes offline for one round and comes back online
for a second round, in which every worker also calls and traps on that CPU.
A CPU that did not enable BTI again when it came online does not trap and
fails the iteration. A CPU left offline is brought back online on exit.

Resources and the kernel log are checked as in
[LSE_Atomics_Stability_Validation](../LSE_Atomics_Stability_Validation/README.md),
with faults attributed to BTI, signal, user fault or CPU hotplug handling.
The first failing iteration is reported and its evidence kept. Without the
`bti` hwcap the test is skipped.
The skip reason names the cause: a kernel command line override (such as
`arm64.nobti`), a disabled kernel option, which is a platform
configuration gap, or no system-wide support, with the CPU MIDRs (a
capability is system-wide only when every core type has it).

## Usage

```sh
./run.sh
./run.sh --duration 3600 --hotplug-every 10
```

| Option | Default | Meaning |
|---|---|---|
| `--iterations` | 0 | Iterations, 0 for no limit |
| `--duration` | 180 | Seconds, 0 for no limit |
| `--hotplug-every` | 0 | CPU hotplug interval in iterations, 0 disables it (the YAML uses 5) |
| `--health-every` | 5 | Resource and kernel log check interval in iterations |
| `--max-file-growth` | 256 | Allowed growth of allocated file handles |
| `--max-slab-growth-kb` | 16384 | Allowed growth of unreclaimable slab |
| `--max-task-growth` | 32 | Allowed growth of the task count |
| `--timeout` | 300 | Limit per round in seconds |

Prerequisites are those of
[BTI_Concurrency_Validation](../../Concurrency/BTI_Concurrency_Validation/README.md#prerequisites),
plus root and a hotpluggable secondary CPU for the hotplug rounds. Evidence
is under `./results/BTI_Stability_Validation/run-*`, and the result in
`BTI_Stability_Validation.res`.
