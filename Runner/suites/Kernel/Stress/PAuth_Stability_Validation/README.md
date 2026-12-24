# PAuth_Stability_Validation

Repeats the worker round of
[PAuth_Concurrency_Validation](../../Concurrency/PAuth_Concurrency_Validation/README.md),
one executed worker per online CPU, until `--iterations` or `--duration` is
reached, whichever comes first. Every iteration needs every worker to sign
and authenticate identically on every CPU, keep its keys across fork, get
new keys from `PR_PAC_RESET_KEYS`, trap a forged pointer and a corrupted
return address, and have keys different from every other worker.

Every `--hotplug-every` iterations the highest-numbered secondary CPU with a
writable `online` control goes offline for one round and comes back online
for a second round, in which a worker homed on that CPU signs, authenticates
and traps there. A CPU whose pointer authentication was not enabled again
when it came online signs differently and fails. A CPU left offline is
brought back online on exit.

Resources and the kernel log are checked as in
[LSE_Atomics_Stability_Validation](../LSE_Atomics_Stability_Validation/README.md),
with faults attributed to pointer authentication, signal, user fault or CPU
hotplug handling. The first failing iteration is reported and its evidence
kept. Without the `paca` hwcap the test is skipped.
The skip reason names the cause: a kernel command line override (such as
`arm64.nopauth`), a disabled kernel option, which is a platform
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
[PAuth_Concurrency_Validation](../../Concurrency/PAuth_Concurrency_Validation/README.md#prerequisites),
plus root and a hotpluggable secondary CPU for the hotplug rounds. Evidence
is under `./results/PAuth_Stability_Validation/run-*`, and the result in
`PAuth_Stability_Validation.res`.
