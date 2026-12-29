# IPI_Delivery_Validation

Checks that arm64 inter-processor interrupts (IPIs) are delivered. The IPI
rows (`IPI0:` ... `IPIn:`) of `/proc/interrupts` count Rescheduling,
Function call, CPU stop, Timer broadcast, IRQ work and CPU wake-up IPIs per
CPU.

Steps (`Runner/utils/ipi_client.py` does the pinned work):

1. Inventory: every selected CPU must have a counter in every IPI row, and
   the Rescheduling and Function call rows must exist.
2. Wakeup ping-pong: for every ordered CPU pair (a, b), a pinned waker on a
   and a pinned sleeper on b pass a byte through two pipes `--rounds` times.
   The sleeper's Rescheduling + Function call growth must be at least
   `--min-growth`. `try_to_wake_up()` of an idle remote CPU sends the
   call-function IPI through the wakelist when the CPUs do not share a cache
   (`ttwu_queue_cond()`), and the reschedule IPI from `resched_curr()`
   otherwise, so both rows are judged together instead of assuming one.
3. membarrier: one busy thread per CPU except the issuer; the issuer calls
   `membarrier(PRIVATE_EXPEDITED)` `--calls` times. Each busy CPU's Function
   call count must grow by at least `--min-growth`. A second issuer covers
   the first CPU.
4. Kernel log window: no `Unknown IPI`, RCU stall or IPI-path fault.

The wakeup round-trip median/min/max is printed as `PP-SUMMARY` (collect
only, no threshold).

## Standalone usage

```
./run.sh [--cpus LIST] [--rounds N] [--calls M] [--min-growth G] [--timeout S] [--include-isolated]
```

Defaults: online CPUs without isolated and nohz_full CPUs, 1000 rounds,
1000 calls, growth 10, 600 s. The YAML params `IPI_ROUNDS`, `IPI_CALLS`,
`IPI_MIN_GROWTH`, `IPI_TIMEOUT` and `IPI_CPUS` map to these options.
Evidence: `results/IPI_Delivery_Validation/run-*/`. Needs python3.

## Results

SKIP: python3 missing, no `IPI<n>` rows in `/proc/interrupts`, fewer than two
eligible CPUs, cpuidle driver `haltpoll` (polling idle takes no IPI), or
membarrier PRIVATE_EXPEDITED not offered (that phase only).
FAIL: a CPU without IPI counters, a missing Rescheduling/Function call row,
a ping-pong or membarrier phase that did not complete, a targeted CPU whose
counters grew less than `--min-growth`, or an IPI/RCU fault in the kernel
log.

Related suites: `Kernel/Stress/IPI_Delivery_Stability` (repetition) and
`Kernel/KPI/IPI_Delivery_KPI` (wakeup round-trip latency). Not covered
(open gaps): CPU hotplug of each CPU followed by a repeat of the checks, and
all-pairs concurrency with a parallel membarrier issuer.
