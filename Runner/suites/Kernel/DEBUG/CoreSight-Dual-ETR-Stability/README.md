# CoreSight-Dual-ETR-Stability

Debug build validation (distro debug). Repeats the two-ETR routed capture of
CoreSight-Dual-ETR-Concurrency `--iterations` times (default 5). Each round
traces two sources into different ETRs together (STM and a CPU source, else
two CPU sources). Each source is enabled with only its own ETR activated,
because the kernel binds a sysfs source to the first activated sink when the
source is enabled. Each ETR must hold its own source's trace ID and none of
the other's; behind a shared replicator that is the TMC control unit's per-ETR
trace ID filter. After the run the open file descriptors of the test and both
sinks' enable state are checked, MemAvailable is reported (not gated: free
memory is system-wide and noisy), and the CoreSight kernel log window is
scanned for faults. The first failing round is named.

Both captures of every round are decoded whole, so `--buffer-size` (default
1 MiB) sets the round time. A round that could end past `--time-budget`
seconds (default 840, the longest round so far is the estimate) is not
started and FAILs, so the verdict is published within the LAVA test timeout.

Options: `--iterations`, `--workload`, `--stm-messages`, `--buffer-size`,
`--time-budget`. TPDM routes are not used; CoreSight-Dual-ETR-Concurrency has
the opt-in TPDM case.

SKIP: no CoreSight bus, not root, fewer than two TMC-ETRs, or no two sources
reaching different ETRs with only their own ETR activated (ETRs and sources
printed).

## Standalone usage

```
cd Runner/suites/Kernel/DEBUG/CoreSight-Dual-ETR-Stability
./run.sh --iterations 5
cat CoreSight-Dual-ETR-Stability.res
```
