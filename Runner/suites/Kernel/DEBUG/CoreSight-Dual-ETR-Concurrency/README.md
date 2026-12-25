# CoreSight-Dual-ETR-Concurrency

Debug build validation (distro debug) of two TMC-ETR sinks used at once.

## What it checks

1. **enable_sink selection flags toggled concurrently**: two workers start
   together and write `enable_sink` 1 then 0 on ETR0 and ETR1, `--iterations`
   times each, reading back after every write. When no iteration saw both sinks selected at once, the toggle is rerun with ten times the iterations; if there is still no overlap a WARN says so and the case records no PASS; the routed capture remains the concurrency check. A rejected write or wrong
   readback FAILs and both flags must end at 0. `enable_sink` only selects the
   sink for the next source enable (`sysfs_sink_activated` in
   coresight-sysfs.c), so this case checks sysfs state handling, not ETR
   hardware. The hardware concurrency is case 2.
2. **Two sources, two ETRs, traced at once**: the kernel binds a sysfs source
   to the first activated sink on its output connections when the source is
   enabled, and keeps that path. So the first source (the STM, else a CPU
   ETM/ETE) is enabled with only ETR A activated, then ETR A's flag is cleared,
   ETR B is activated and the second source (a CPU ETM/ETE) is enabled. Both
   then trace together, both ETRs capturing. The TMC_CTL value of both ETRs
   after each enable is printed. Behind a shared replicator both ETRs receive
   all trace, and the TMC control unit (CTCU) keeps only the trace IDs of each
   ETR's own paths. Each ETR must hold its own source's trace ID (CPU: data
   plus an alignment synchronization packet; STM: at least the bytes written,
   or any data when the ETR wrapped) and none of the other source's ID. Shared
   trace IDs FAIL. A foreign ID in an ETR is a CTCU filtering defect.
3. **TPDM route (opt-in, `--tpdm 1`)**: a TPDM with `integration_test` routed to
   one ETR and a CPU source to the other, with the same per-source activation.
   The TPDM ETR must hold data and its main trace ID must not appear in the CPU
   ETR. Off by default because TPDM route scans reset some SoCs.

All CPUs are held out of power-down idle during the captures. Both captures
are decoded whole, so `--buffer-size` (default 1 MiB) bounds the run time. The
CoreSight kernel log window is scanned for faults.

## Parameters

| Option | YAML param | Default |
|---|---|---|
| `--iterations` | `ITERATIONS` | 50 |
| `--tpdm` | `TPDM` | 0 |
| `--workload` | `WORKLOAD` | 2000 |
| `--stm-messages` | `STM_MESSAGES` | 200 |
| `--tpdm-writes` | `TPDM_WRITES` | 50 |
| `--buffer-size` | `BUFFER_SIZE` | 0x100000 |

## SKIP reasons

- no CoreSight bus, not root, or fewer than two TMC-ETRs with a character device
  (the ETR and sink list is printed);
- no two sources reach different ETRs with only their own ETR activated
  (ETRs and sources printed); the suite then SKIPs (or FAILs on a recorded
  FAIL) even when the selection flag toggle passed, because that toggle
  enables no ETR hardware;
- a sink or source already enabled by someone else.

## Standalone usage

```
cd Runner/suites/Kernel/DEBUG/CoreSight-Dual-ETR-Concurrency
./run.sh --iterations 50 --tpdm 0
cat CoreSight-Dual-ETR-Concurrency.res
```

Runs as root without LAVA. Evidence is under `results/CoreSight-Dual-ETR-Concurrency`.
Requires the debug build.
