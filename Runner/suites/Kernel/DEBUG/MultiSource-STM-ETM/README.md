# Multi-Source STM + ETM Test

## Overview
This test verifies that the CoreSight subsystem handles simultaneous trace data from multiple sources: the STM (System Trace Macrocell), written through its STM class device `/dev/stm0`, and a bounded set of CPU trace sources (ETMv4 or ETE). For each TMC sink that the STM and the CPU sources reach (for example `tmc_etf0`, `tmc_etr0`), every source's trace ID must carry its own data in the captured trace.

For reset safety the test never enables every trace source at once. By default it traces two CPU sources, spread from the lowest to the highest CPU, and the test shell and the STM writes run on a CPU that is not traced.

## Test Goals
- Trace the STM and several CPU trace sources at the same time into one sink.
- Decode the CoreSight formatter frames and check each source's trace ID: a CPU source must have data with an alignment synchronization packet, and the STM at least the bytes written to `/dev/stm0` (when the sink buffer wrapped, at least the 1024 bytes written after the CPU sources stopped).
- When a wrapped sink (such as a 64 KiB ETF) holds no data of a CPU source because newer trace overwrote it, capture that source alone into the same sink: SKIP for that sink when it traces alone, FAIL when it does not.
- Check that concurrent sources have distinct trace IDs.
- Check that the kernel logs no CoreSight errors during the captures. The `timeout while waiting for TMC to be Ready` message of an ETF is qualcomm-linux/kernel#1726 and is reported as a warning.
- Restore every source, sink, ETR buffer size, cpuidle state and STP policy the test changed.

## Prerequisites
- Validated on the debug build (`distro=debug` in LAVA, as for the other CoreSight suites), with:
  - `CONFIG_CORESIGHT`, `CONFIG_CORESIGHT_LINK_AND_SINK_TMC`, `CONFIG_CORESIGHT_SOURCE_ETM4X`
  - `CONFIG_CORESIGHT_STM`, `CONFIG_STM`, `CONFIG_STM_PROTO_BASIC` and `CONFIG_CONFIGFS_FS` for STM writes through an STP policy
- At least two CPU trace sources on schedulable CPUs.
- Root privileges, and `awk od cat taskset wc sort tail tr` in the image.

A SoC whose device tree describes no CoreSight (no enabled `arm,coresight-*` node) reports SKIP. A device tree with CoreSight nodes but no registered CoreSight bus reports FAIL.

## Usage
```
./run.sh [--etm-count N] [--etms LIST] [--sink NAME] [--workload N] [--stm-messages N] [--buffer-size BYTES]
```
- `--etm-count N`: CPU trace sources traced with the STM (default 2, and always fewer than every CPU source).
- `--etms LIST`: comma-separated CPU trace source names, for example `etm0,etm4`, instead of the runtime selection.
- `--sink NAME`: test only this sink. By default every TMC sink that the STM and the CPU sources reach, except `tmc_etf1`.
- `--workload N`: shell loop iterations of each pinned CPU workload (default 2000).
- `--stm-messages N`: 32-byte messages written to the STM while the CPU workloads run (default 200). 32 more follow once the CPU sources stop, so the newest part of a wrapped sink always holds STM data.
- `--buffer-size BYTES`: ETR buffer size during the captures, decimal or 0x hex, a multiple of the page size (default 0x1000000). The previous size and mode are restored afterwards.

The LAVA YAML exposes the same options as `ETM_COUNT`, `ETM_SOURCES`, `SINK`, `WORKLOAD`, `STM_MESSAGES` and `BUFFER_SIZE`.

## How It Works
1. Creates an STP policy with a default node when the STM has none, so `/dev/stm0` accepts writes. Loads `coresight_ctcu` when the device tree has a TMC control unit that is not registered.
2. For each sink, sets an ETR's buffer size, enables the sink, the selected CPU sources (holding their CPUs out of power-down idle) and the STM, and records each source's trace ID.
3. Starts a finite workload pinned to each traced CPU and writes the STM messages through one open file at the same time. Once the workloads finish it stops the CPU sources, writes the last STM messages and closes the STM device.
4. Reads the sink, restores the controls and checks each trace ID in the capture. A CPU source without data is captured alone afterwards, to tell a source that does not trace from data lost only concurrently.

Closing `/dev/stm0` drops the sysfs enable of the STM source on current kernels, because `stm_char_write()` assigns the STP output without the link callback while `stm_char_release()` still calls unlink. The test logs a warning when it sees this.

## Results
- `MultiSource-STM-ETM.res`: `MultiSource-STM-ETM PASS`, `FAIL` or `SKIP`.
- Evidence under `results/MultiSource-STM-ETM/run-*`: per sink the raw trace, the trace IDs found, the enabled sources and the STM bytes written, and the kernel log of the run.

## Return Code
The script exits 0 after writing the result file, for LAVA result processing.

## License

SPDX-License-Identifier: BSD-3-Clause-Clear
(c) Qualcomm Technologies, Inc. and/or its subsidiaries.
