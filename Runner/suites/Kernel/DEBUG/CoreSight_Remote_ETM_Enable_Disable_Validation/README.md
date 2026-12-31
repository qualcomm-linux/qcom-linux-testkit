Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
SPDX-License-Identifier: BSD-3-Clause

# CoreSight_Remote_ETM_Enable_Disable_Validation

Level: functional (control paths, negative, lifecycle). Debug build validation of the CoreSight remote ETM (ETM on the
ADSP, CDSP or modem processor, enabled by the kernel through a QMI request and
streamed through the CoreSight funnels into a TMC sink). Requirement: PR40252,
PR40253.

Per remote ETM: (1) `enable_source=1` with no sink activated must be refused (`coresight_enable_sysfs()` builds a path to an activated sink and returns -EINVAL without one); (2) a non-numeric value must be refused (kstrtoul) and leave the source at 0; (3) enable, repeat the enable, then disable until the source reads 0 (at most two writes, a source still enabled is stuck); (4) `--cycles` enable/disable cycles with readback; (5) the sink is released.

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
cd Runner/suites/Kernel/DEBUG/CoreSight_Remote_ETM_Enable_Disable_Validation
./run.sh
```

| Option | Default | Mapping |
|---|---|---|
| `--dsp` | `` | YAML `DSP_FILTER` |
| `--buffer-size` | `0x40000` | YAML `BUFFER_SIZE` |
| `--cycles` | `5` | YAML `CYCLES` |

Evidence is written under `results/CoreSight_Remote_ETM_Enable_Disable_Validation/` and every step, readback,
captured trace-ID table and kernel fault block is also printed to the console.
Results: `CoreSight_Remote_ETM_Enable_Disable_Validation.res` (PASS, FAIL or SKIP).
