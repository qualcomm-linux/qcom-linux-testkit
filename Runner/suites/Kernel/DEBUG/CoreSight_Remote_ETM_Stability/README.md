Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
SPDX-License-Identifier: BSD-3-Clause

# CoreSight_Remote_ETM_Stability

Level: stability. Debug build validation of the CoreSight remote ETM (ETM on the
ADSP, CDSP or modem processor, enabled by the kernel through a QMI request and
streamed through the CoreSight funnels into a TMC sink). Requirement: PR40252,
PR40253.

Repeats enable/capture/disable rotating over every remote ETM for `--iterations` or `--duration` (default 120 s). Every capture needs remote data, the source and sink must read 0, the processor must stay running; every `--health-every` captures and at the end file handles, slab, kernel memory and tasks are compared with the start. The first failing capture is reported and its evidence kept.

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
cd Runner/suites/Kernel/DEBUG/CoreSight_Remote_ETM_Stability
./run.sh
```

| Option | Default | Mapping |
|---|---|---|
| `--dsp` | `` | YAML `DSP_FILTER` |
| `--activity-cmd` | `` | YAML `ACTIVITY_CMD` |
| `--buffer-size` | `0x40000` | YAML `BUFFER_SIZE` |
| `--seconds` | `2` | YAML `CAPTURE_SECS` |
| `--iterations` | `0` | YAML `ITERATIONS` |
| `--duration` | `120` | YAML `DURATION` |
| `--health-every` | `10` | YAML `HEALTH_EVERY` |
| `--max-file-growth` | `256` | YAML `MAX_FILE_GROWTH` |
| `--max-slab-growth-kb` | `16384` | YAML `MAX_SLAB_GROWTH_KB` |
| `--max-kernel-growth-kb` | `65536` | YAML `MAX_KERNEL_GROWTH_KB` |
| `--max-task-growth` | `32` | YAML `MAX_TASK_GROWTH` |

Evidence is written under `results/CoreSight_Remote_ETM_Stability/` and every step, readback,
captured trace-ID table and kernel fault block is also printed to the console.
Results: `CoreSight_Remote_ETM_Stability.res` (PASS, FAIL or SKIP).
