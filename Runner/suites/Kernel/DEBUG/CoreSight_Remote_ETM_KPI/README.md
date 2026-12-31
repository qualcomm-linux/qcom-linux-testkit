Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
SPDX-License-Identifier: BSD-3-Clause

# CoreSight_Remote_ETM_KPI

Level: kpi. Debug build validation of the CoreSight remote ETM (ETM on the
ADSP, CDSP or modem processor, enabled by the kernel through a QMI request and
streamed through the CoreSight funnels into a TMC sink). Requirement: PR40252,
PR40253.

Measures the `enable_source` write latency (the QMI round trip to the processor), the `disable_source` latency and the remote trace rate (remote bytes / traced window) over `--samples` captures after `--warmup`, per remote ETM, reporting median/min/max in `results/.../kpi.tsv` and on the console. Goals `--min-kbps` and `--max-enable-ms` are optional and off by default; the rate is a lower bound when a sample filled the sink. Workload: processor own execution or `--activity-cmd`; build: debug.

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
cd Runner/suites/Kernel/DEBUG/CoreSight_Remote_ETM_KPI
./run.sh
```

| Option | Default | Mapping |
|---|---|---|
| `--dsp` | `` | YAML `DSP_FILTER` |
| `--activity-cmd` | `` | YAML `ACTIVITY_CMD` |
| `--buffer-size` | `0x40000` | YAML `BUFFER_SIZE` |
| `--seconds` | `3` | YAML `CAPTURE_SECS` |
| `--samples` | `5` | YAML `SAMPLES` |
| `--warmup` | `1` | YAML `WARMUP` |
| `--min-kbps` | `0` | YAML `MIN_KBPS` |
| `--max-enable-ms` | `0` | YAML `MAX_ENABLE_MS` |

Evidence is written under `results/CoreSight_Remote_ETM_KPI/` and every step, readback,
captured trace-ID table and kernel fault block is also printed to the console.
Results: `CoreSight_Remote_ETM_KPI.res` (PASS, FAIL or SKIP).
