Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
SPDX-License-Identifier: BSD-3-Clause

# CoreSight_Remote_ETM_Concurrency

Level: concurrency. Debug build validation of the CoreSight remote ETM (ETM on the
ADSP, CDSP or modem processor, enabled by the kernel through a QMI request and
streamed through the CoreSight funnels into a TMC sink). Requirement: PR40252,
PR40253.

Traces every remote ETM that shares one sink together with up to `--max-cpu-sources` CPU ETMs (`coresight_multi_capture`, pinned CPU workloads running) and requires data for every source ID in the shared capture; a remote source without an exported ID is attributed by IDs that belong to no CPU source. SKIP when no CPU ETM reaches the remote ETMs' sink.

## Prerequisites and image matrix

| Image | Expectation |
|---|---|
| Debug (distro debug, debug.config + qcom_debug.config) | Runs. Needs the posted remote ETM driver (`qcom,coresight-remote-etm`, `CONFIG_CORESIGHT_REMOTE_ETM` or the downstream equivalent), an enabled DT node per remote ETM, a running remoteproc for its processor, a TMC sink with a `/dev/tmc_*` node and root. |
| Base / overlay without debug | Not validated: CoreSight is a debug-build feature, the controller dispatches distro debug. |

The binding `qcom,coresight-remote-etm.yaml` is on qcom-next, the driver is
not (FROMLIST/downstream). Until it lands the suite SKIPs naming the missing
driver or node; a DT node plus a driver enabled in the kernel config with no
registered device is a FAIL. A processor that is not running is a SKIP for
that instance, no reachable sink with TMC devices present is a FAIL.

## Standalone usage

Runs without LAVA, the controller or a network, with the same verdict:

```sh
cd Runner/suites/Kernel/DEBUG/CoreSight_Remote_ETM_Concurrency
./run.sh
```

| Option | Default | Mapping |
|---|---|---|
| `--dsp` | `` | YAML `DSP_FILTER` |
| `--buffer-size` | `0x40000` | YAML `BUFFER_SIZE` |
| `--max-cpu-sources` | `auto`: every CPU ETM on a schedulable CPU that reaches the remote ETMs' sink | YAML `MAX_CPU` |
| `--workload` | `20000` | YAML `WORKLOAD` |
| `--bg-workers` | `auto`: one per online CPU that is not traced | YAML `BG_WORKERS` |
| `--activity-cmd` | `` | YAML `ACTIVITY_CMD` |

Evidence is written under `results/CoreSight_Remote_ETM_Concurrency/` and every step, readback,
captured trace-ID table and kernel fault block is also printed to the console.
Results: `CoreSight_Remote_ETM_Concurrency.res` (PASS, FAIL or SKIP).
