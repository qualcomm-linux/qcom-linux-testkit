Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
SPDX-License-Identifier: BSD-3-Clause

# TPDA Control Interface

Checks the TPDA sysfs controls documented in
`Documentation/ABI/testing/sysfs-bus-coresight-devices-tpda` on one TPDM to
TPDA route (the first with a readable sink, or `--tpdm`). Only one route is
enabled, because enabling TPDMs route after route has reset some SoCs. When
no TPDA is registered and the driver is built as a module, `coresight-tpda`
is loaded first and unloaded at the end.

While the TPDA is idle:

- `freq_ts_enable`, `trig_freq_enable`, `trig_flag_ts_enable`,
  `trig_async_enable` and `cmbchan_mode` store booleans: 1, 0, 2 and 0x10
  read back 1, 0, 1 and 1, and non-numeric input is refused without
  changing the stored value;
- `syncr_count` refuses 4096 and non-numeric input, and `syncr_mode` refuses
  non-numeric input;
- `global_flush_req`, `port_flush_req`, `syncr_mode` and `syncr_count`
  cannot be read, and flush requests are refused.

With the route enabled:

- the SYNC registers are readable; their values are kept for restoring;
- the SYNC mode 0 and count (`--sync-count`, default 256) stored before
  enabling are read back from hardware;
- flush requests of 0 are refused; a global flush request and a flush
  request for the TPDM's input port complete and clear within
  `--flush-timeout` seconds;
- after the route is disabled the SYNC registers are refused again;
- on a second enable, SYNC mode 1 and a stored count of 0 read back as
  mode 1 and the maximum count 4095.

Finally, with every trigger and channel option set, TPDM integration-test
data must still reach the sink under a single trace ID that grew over a
control capture. The option values are restored and the CoreSight kernel
log must stay clean. The bus must be idle, because the SYNC settings are
only programmed on the first enable of a TPDA; otherwise the test reports
SKIP. A kernel without the interface reports SKIP; one that exports only
part of it is reported as FAIL.

## Prerequisites

- A debug build with the CoreSight TPDM and TPDA drivers (meta-qcom
  `DEBUG_BUILD=1`), validated on `distro=debug` images, and root.

## Usage

```sh
./run.sh
./run.sh --tpdm tpdm@4003000 --sync-count 1024
```

| Option | Default | Meaning |
|---|---|---|
| `--tpdm NAME` | first route with a readable sink | TPDM device or DT node name |
| `--sync-count N` | 256 | SYNC count stored before the first enable, 1 to 4094 |
| `--flush-timeout S` | 2 | Seconds a flush request may take |

The YAML parameters `TPDM` and `SYNC_COUNT` map to these options. Evidence
is kept under `results/TPDA-Control-Interface/`.
