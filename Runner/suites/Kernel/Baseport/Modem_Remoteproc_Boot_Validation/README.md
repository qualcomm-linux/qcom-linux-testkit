Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
SPDX-License-Identifier: BSD-3-Clause

# Modem_Remoteproc_Boot_Validation

Validates that the modem (MPSS) remote processor booted through the Linux
remoteproc framework. The modem is described in the device tree by a
`qcom,*-mpss-pas` node, booted by `qcom_q6v5_pas` through TrustZone, or by a
`qcom,*-mss-pil` (or `qcom,q6v5-pil`) node, booted by `qcom_q6v5_mss`.

For every such node the test:

1. records its effective status. A node that is not enabled, for example
   `status = "fail"` on a board whose modem is known not to boot, is not
   checked;
2. requires an enabled node to have a remote processor registered under
   `/sys/class/remoteproc` whose device was probed from that node. Otherwise it
   reports whether the platform device is missing, unbound or deferred;
3. requires the processor to reach `running` within `--boot-to` seconds with no
   crash, watchdog or fatal error for it in the kernel log since boot, using
   the same boot readiness check as the DSP suites. Some modem drivers do not
   auto-boot the modem (for example `qcom,shikra-mpss-pas`) and leave starting
   it to userspace. A modem that is `offline` with no `powering up` or
   `Booting fw image` line for it in the kernel log since boot was never
   started, and is reported instead of being started by the test;
4. when the node has an enabled `glink-edge` or `smd-edge` child, requires the
   edge device the driver registers while the modem runs
   (`<device>:glink-edge` or `remoteprocN:smd-edge`) to carry at least one
   rpmsg channel. GLINK and SMD create a channel device only after the remote
   opens the channel, so this shows that the modem firmware brought up its
   IPC, for example `IPCRTR` for QRTR. The control devices `rpmsg_chrdev`,
   `rpmsg_ctrl` and `rpmsg_ns` are not counted.

The test is read-only. It does not stop, restart or crash the modem. Stop,
start and subsystem restart of the modem are covered by the remoteproc restart
and SSR notification suites with `--processors modem`. Run this test before
any of those in a plan, because a modem crash they cause is reported here as
a crash since boot.

## Usage

```sh
./run.sh
./run.sh --boot-to 60
```

| Parameter | Default | CLI option |
|---|---|---|
| `BOOT_TO` | `30` | `--boot-to` |

## Result

- PASS: every enabled modem is running with no crash since boot, and has
  opened rpmsg channels on its edge.
- FAIL: an enabled modem has no remote processor, is not running, crashed
  since boot, or has no edge or no channel. The modem's remoteproc state,
  recovery setting, registered devices and kernel log lines are replayed to
  the console.
- SKIP: the device tree describes no modem, describes it but does not enable
  it (the reason names the node and its status), or the only modem was never
  started since boot.

Evidence is kept under `./results/Modem_Remoteproc_Boot_Validation/run-*`:
`modem_nodes.txt`, `boot.log`, and per processor the boot readiness log, matched kernel
fault lines, `channels.txt`, and on failure `remoteproc-sysfs.txt` and
`remoteproc-kernel.log`.
