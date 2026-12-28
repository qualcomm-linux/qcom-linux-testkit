# IPI_Delivery_Stability

Repeats the IPI delivery checks of `IPI_Delivery_Validation` (pinned wakeup
ping-pong over every ordered CPU pair, `membarrier(PRIVATE_EXPEDITED)` from
two issuer CPUs) so that a delivery that works once but degrades with
repetition is found. Every iteration asserts, on each targeted CPU, that the
Rescheduling+Function call (ping-pong) or Function call (membarrier) IPI
count grew by at least `--min-growth`, that no `ipi_client.py` process is
left, and the run ends with a kernel log window check for `Unknown IPI`, RCU
stalls and IPI-path faults. System-wide resource counters (file handles,
tasks, slab) are printed per iteration and at the end but are not a gate. The
first failing iteration stops the run and is named.

## Standalone usage

```
./run.sh [--iterations N] [--duration S] [--cpus LIST] [--rounds N] [--calls M] [--min-growth G] [--timeout S] [--include-isolated]
```

Defaults: 5 iterations, no duration, 200 rounds, 200 calls, growth 10, 300 s
per client run. YAML params `ITERATIONS`, `DURATION`, `IPI_ROUNDS`,
`IPI_CALLS`, `IPI_MIN_GROWTH`, `IPI_TIMEOUT` and `IPI_CPUS` map to the
options. With `--duration` the run lasts for the longer of the iterations and
the duration. Evidence: `results/IPI_Delivery_Stability/run-*/iter-N/`.

SKIP: python3 missing, no IPI rows, fewer than two eligible CPUs, haltpoll
cpuidle. membarrier unsupported skips only that part.
