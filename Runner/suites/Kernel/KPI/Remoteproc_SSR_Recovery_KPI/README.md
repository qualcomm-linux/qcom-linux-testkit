# Remoteproc SSR recovery KPI

`Remoteproc_SSR_Recovery_KPI` measures how long a subsystem restart (SSR) of
each remote processor takes until the processor and its clients are usable
again. It is collection-only by default; a goal is an optional parameter.

Each selected processor is restarted `--warmup` times without measurement and
then `--samples` times. For every sample the suite records, in milliseconds:

| Metric | From | To |
|---|---|---|
| `stop` | `stop` written to `/sys/class/remoteproc/*/state` | state `offline` (graceful mode) |
| `start` | `start` written | state `running`, which covers firmware load, authentication and boot (graceful mode) |
| `crash_recovery` | crash reported through debugfs | state `running` again (crash mode) |
| `kernel_boot` | printk time of `powering up <name>` (or `handling crash #N in <name>`) | printk time of `remote processor <name> is now up` |
| `qrtr_back` | start request (or crash report) | the last QRTR server of the processor's node registered again |
| `pdr_back` | start request (or crash report) | the last PDR notifier (QRTR service 66) of the processor registered again |
| `rpmsg_back` | start request (or crash report) | every RPMsg channel of the processor present again |
| `fastrpc_back` | start request (or crash report) | the first successful `fastrpc_test` transaction on the processor's FastRPC domain (`--fastrpc`) |
| `recovery` | stop or crash request | the latest of running and every measured client path |

The QRTR times come from the name service notifications that
`Runner/utils/qrtr_lookup.py --watch` receives (`net/qrtr/ns.c` sends a
`DEL_SERVER` and `NEW_SERVER` to every lookup), stamped with `/proc/uptime`.
The processor's QRTR node is the node whose servers were deleted. RPMsg
channels are the devices under the remoteproc device, which `qcom_common.c`
registers as the parent of its GLINK and SMD edges.

Resolution: the `stop` and `start` writes and the crash recovery are polled
every 50 ms and the RPMsg channels every 100 ms; the kernel and QRTR times are
printk and name-service timestamps with millisecond resolution.

The log prints a `[SSR-KPI-TABLE]` table per processor with samples, minimum,
median and maximum, and the evidence directory keeps `kpi_samples.tsv`,
`kpi.tsv` and `provenance.tsv` (kernel, machine, image, mode, sample counts).

Every sample must also be a correct restart, or the suite fails and stops: the
processor runs again, its QRTR servers and RPMsg channels come back within
`--timeout`, the kernel logs `is now up` (and `handling crash #` in crash
mode), no qcom_sysmon request fails, no q6v5 driver logs a stop handshake
error (`timed out on wait`, `port failed halt`, `failed to shutdown`), no
kernel fault block (BUG, WARNING, Oops, lockup, hung task) appears in the
restart window in any driver, since a restart reaches every client driver,
the processor's SMP2P `q6v5 ready` interrupt fires and, in graceful mode, no
`q6v5 wdog` or `q6v5 fatal` interrupt fires.

## Parameters

| CLI option | YAML parameter | Default | Meaning |
|---|---|---|---|
| `--mode` | `SSR_KPI_MODE` | `stop-start` | `stop-start` or `crash` (debugfs crash report, automatic recovery) |
| `--processors` | `SSR_KPI_PROCESSORS` | every running processor except `modem` | comma-separated remoteproc names |
| `--samples` | `SSR_KPI_SAMPLES` | `5` | measured restarts per processor, 1 to 50 |
| `--warmup` | `SSR_KPI_WARMUP` | `1` | unmeasured restarts first, 0 to 5 |
| `--timeout` | `SSR_KPI_TIMEOUT` | `60` | deadline of each step in seconds |
| `--fastrpc` | `SSR_KPI_FASTRPC` | `auto` | `1` requires `fastrpc_test` (both multimedia images, see Images), `0` skips the FastRPC metric |
| `--bin-dir` | none | `/usr/bin` | directory of `fastrpc_test` |
| `--max-recovery-ms` | `SSR_KPI_MAX_RECOVERY_MS` | unset | optional goal for the median `recovery` |
| `--res-suffix` | `SSR_KPI_RES_SUFFIX` | empty | appends `_NAME` to the result name |

## Images

The remoteproc, sysmon, QRTR and RPMsg paths are kernel drivers that both
multimedia images ship. `fastrpc_test` and its DSP test libraries come from
the `fastrpc-tests` package of meta-qcom `fastrpc_1.0.10.bb`
(`FILES:${PN}-tests`), which meta-qcom-distro
`packagegroup-qcom-test-pkgs` adds on aarch64
(`RDEPENDS:${PN}:append:aarch64 = " fastrpc-tests "`), and
`qcom-multimedia-image.bb` installs that packagegroup:

| Image | remoteproc, QRTR, RPMsg | `fastrpc_test` |
|---|---|---|
| `qcom-multimedia-image` (base) | shipped | shipped (`packagegroup-qcom-test-pkgs`) |
| `qcom-multimedia-proprietary-image` (overlay) | shipped | shipped (built on the base image) |

An image without `fastrpc_test` makes the `_FastRPC` definition FAIL, since
both images are expected to ship it.

## YAML files

- `Remoteproc_SSR_Recovery_KPI.yaml`: graceful restarts, base image.
- `Remoteproc_SSR_Recovery_KPI_FastRPC.yaml`: graceful restarts with the
  FastRPC metric, both multimedia images.
- `Remoteproc_SSR_Recovery_KPI_Crash.yaml`: crash restarts. It needs a
  fresh-boot job of its own: crash recovery is skipped when `recovery` is not
  `enabled` or `coredump` is `inline`, and the suite never changes either.

## Run

```sh
cd Runner/suites/Kernel/KPI/Remoteproc_SSR_Recovery_KPI
./run.sh --processors cdsp --samples 10
./run.sh --mode crash --processors gpdsp0 --samples 3
./run.sh --fastrpc 1 --processors adsp,cdsp
```

The result is `Remoteproc_SSR_Recovery_KPI[_<SUFFIX>].res`. It is SKIP
without root, without a running restartable processor, or when no selected
processor can be crash-restarted in crash mode.
A processor that Linux powered up in this boot and that is not running (no
shutdown logged since) makes it FAIL instead, naming that kernel line.

## Safety

Restarting `adsp` drops audio, sensors and, through `pmic_glink`, USB Type-C
and charger services until it recovers; do not run it where the LAVA link
depends on that port. On glymur, kaanapali, rb3gen2 and sm8750 a host-side
ADSP crash report resets the whole SoC instead of recovering the ADSP
(qualcomm-linux/kernel#1825), so crash mode there ends the job; on rb1 a
board reset after ADSP restarts is under investigation. The crash definitions
are therefore validated on iq-9075-evk, where the ADSP recovers.

## Sources

qualcomm-linux kernel: `drivers/remoteproc/remoteproc_core.c`,
`remoteproc_debugfs.c`, `qcom_common.c`, `qcom_q6v5.c`, `qcom_q6v5_pas.c`,
`qcom_sysmon.c`, `net/qrtr/ns.c`, `drivers/soc/qcom/pdr_interface.c`,
`drivers/misc/fastrpc.c`.
