Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
SPDX-License-Identifier: BSD-3-Clause

# CoreSight Source x Sink Matrix

## Overview
Enumerates every CoreSight trace source and every sink reachable from it through the sysfs topology (`connections/out:*`, following links such as an ETF in front of an ETR), then exercises each source x sink pair:

1. reset (`/sys/bus/coresight/reset_source_sink`), and require both controls to read 0;
2. enable the sink, require `enable_sink` to read back 1;
3. enable the source, require `enable_source` to read back 1 and a trace ID (`mgmt/trctraceid`, or `traceid`);
4. generate activity: a pinned CPU loop for ETMv4/ETE, 32-byte STM class device writes for the STM, `integration_test` writes for TPDM;
5. disable the source (readback 0), read the sink character device, disable the sink (readback 0);
6. require non-empty data that carries the source trace ID: ETM/ETE data must contain an alignment synchronization packet unless the sink wrapped (then the trace ID bytes alone prove the pair), STM data at least the bytes written unless the sink wrapped. A TMC sink counts as wrapped when its status register reports Full (`mgmt/sts` bit 0, read before the sink is read) or the read returned the whole buffer: an ETB/ETF read can come back shorter than the buffer after a wrap.

Every command is printed as a `run:` line before it runs, then the step, the value written, the readback and the errno text are printed for every pair, so a failure such as an ETM enable that the driver refuses with "Operation not supported" shows the exact pair and message in the LAVA log.

## Build requirement
Debug build validation only (`distro=debug`): CoreSight (`CONFIG_CORESIGHT`, `CONFIG_CORESIGHT_LINK_AND_SINK_TMC`, `CONFIG_CORESIGHT_SOURCE_ETM4X`, `CONFIG_CORESIGHT_STM` with `CONFIG_STM_PROTO_BASIC` and configfs for STM writes, `CONFIG_CORESIGHT_TPDM` for TPDM).

## Usage
```
./run.sh [--iterations N] [--include-tpdm 0|1] [--sources LIST] [--sinks LIST] [--workload N] [--stm-messages N] [--decode-bytes N]
```
| Option | YAML parameter | Default |
|---|---|---|
| `--iterations` | `ITERATIONS` | 1 |
| `--include-tpdm` | `INCLUDE_TPDM` | 0 |
| `--sources` | `SOURCES` | every source |
| `--sinks` | `SINKS` | every reachable sink |
| `--workload` | `WORKLOAD` | 10000 |
| `--stm-messages` | `STM_MESSAGES` | 64 |
| `--decode-bytes` | `DECODE_BYTES` | 262144 (0 decodes the whole capture) |

Only the first `--decode-bytes` of each capture are decoded. A capture that did not fill its buffer starts with the source's first packets, so the trace ID and the ETM alignment synchronization packet are checked in that window, and a 4 MB ETR buffer no longer takes minutes per pair. The STM byte count is checked only when the whole capture was decoded.

TPDM pairs are off by default because TPDM route scans have reset some SoCs. Repetition with resource-health checks lives in `CoreSight-Source-Sink-Matrix-Stability` (default 20 iterations).

## Standalone usage
Copy the repository to the target and run, as root, `cd Runner/suites/Kernel/DEBUG/CoreSight-Source-Sink-Matrix && ./run.sh`. No LAVA, network or controller is needed. The verdict is in `CoreSight-Source-Sink-Matrix.res` and evidence (raw sink data, trace IDs, per-pair logs, kernel log windows) under `results/CoreSight-Source-Sink-Matrix/run-*`.

## Results
- PASS: every selected pair enabled, read back and produced data with its trace ID, and no CoreSight kernel error was logged.
- FAIL: a `--sources` or `--sinks` name selects no pair, a pair did not enable or read back, the sink returned no data or no data for the source trace ID, ETM data of an unwrapped capture had no synchronization packet, or the kernel logged a CoreSight fault. A FAIL is never replaced by a later PASS or SKIP.
- SKIP: no CoreSight bus described by the device tree, no trace source, no source reaches a sink with a character device, components were already active (existing tracing is not touched), or the STM cannot be written (only the STM pairs are skipped, with the reason).
- The known `timeout while waiting for TMC to be Ready` message of an ETF (qualcomm-linux/kernel#1726) is a warning.
- The kernel-log scan prints its window, rules, every benign and counted line with its rule, and a summary (`[CORESIGHT-KLOG-*]` lines). The clock is seeded (`ensure_reasonable_clock`, `wait_for_time_sync`) before the first pair.

All state is restored: sources, sinks and the cpuidle states held during an ETM pair, the STP policy and `coresight_ctcu` module this test created.

## Failed enables and known gaps
A failed `enable_sink` or `enable_source` FAIL prints the write return code, the readback and the kernel's error text (errno string) on the console, so an `Unsupported`/`EOPNOTSUPP`-style refusal, as seen for ETM enable with every sink on one SoC, is explained by the log. A pair that passed in an earlier iteration and is busy later FAILs with the active `enable_*` flags. On a failed ID check the capture layout scan reads at most `CORESIGHT_LAYOUT_CAP` bytes (default 1048576).

Open gaps (not in this series): error and boundary paths (source without sink, double enable, invalid values), per-source reset behaviour, sink read semantics and a throughput KPI.

## Run time

The functional matrix has no `--max-seconds` guard. The default `ITERATIONS=1` with `DECODE_BYTES=262144` is the CI-safe setting. `ITERATIONS` above 1 or `DECODE_BYTES=0` (whole ETR capture) can exceed the 20 minute LAVA test timeout on large ETR sinks and are not CI-safe; use `CoreSight-Source-Sink-Matrix-Stability`, which has `--max-seconds`, for repetition.

## License
SPDX-License-Identifier: BSD-3-Clause
