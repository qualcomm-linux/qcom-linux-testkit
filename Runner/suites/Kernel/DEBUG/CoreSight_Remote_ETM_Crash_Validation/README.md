Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
SPDX-License-Identifier: BSD-3-Clause

# CoreSight_Remote_ETM_Crash_Validation

Level: functional (destructive, phased). Debug build validation of the CoreSight remote ETM (ETM on the
ADSP, CDSP or modem processor, enabled by the kernel through a QMI request and
streamed through the CoreSight funnels into a TMC sink). Requirement: PR40252,
PR40253.

Arms a remote ETM into a sink with the processor running, crashes the processor with the remoteproc debugfs `crash` control (`remoteproc_crash_recover`: waits for "handling crash" and "is now up" and `running`), then verifies that the processor runs, that the trace gathered before the crash is retained in the sink with the remote trace ID, and that a fresh capture after the restart is non-empty. Destructive: isolate it in its own LAVA job (lemans-evk fresh_boot). Modem is crashed only with `--dsp modem`. The board is not rebooted, the processor restarts through remoteproc recovery (policy must be `enabled`).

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
cd Runner/suites/Kernel/DEBUG/CoreSight_Remote_ETM_Crash_Validation
./run.sh
```

| Option | Default | Mapping |
|---|---|---|
| `--phase` | `all` | CLI only: the YAML runs all phases in one boot |
| `--state-dir` | `results/CoreSight_Remote_ETM_Crash_Validation/state` under the working directory | CLI only |
| `--recovery-timeout` | `60` | YAML `RECOVERY_TIMEOUT` |
| `--dsp` | `` | YAML `DSP_FILTER` |
| `--activity-cmd` | `` | YAML `ACTIVITY_CMD` |

Evidence is written under `results/CoreSight_Remote_ETM_Crash_Validation/` and every step, readback,
captured trace-ID table and kernel fault block is also printed to the console.
Results: `CoreSight_Remote_ETM_Crash_Validation.res` (PASS, FAIL or SKIP).

Phases for a standalone run (no reboot, the processor restarts):

```sh
./run.sh --phase arm      # enable sink and remote ETM, load the processor, save state
./run.sh --phase trigger  # crash the processor, wait for recovery
./run.sh --phase verify   # read the retained trace, trace again, restore
./run.sh                  # all three phases in one run (LAVA default)
```
