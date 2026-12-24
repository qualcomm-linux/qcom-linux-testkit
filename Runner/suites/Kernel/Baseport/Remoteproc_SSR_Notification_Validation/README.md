# Remoteproc SSR notification validation

`Remoteproc_SSR_Notification_Validation` checks the notifications that the
remoteproc subsystem restart (SSR) framework sends around a restart. It stops
and starts each selected remote processor and checks three things:

- the processor acknowledges the graceful shutdown request;
- every other running processor accepts the SSR events (verified only on
  kernels with dynamic debug, see below);
- the SMP2P handshakes between Linux and the processor are as expected.

Generic crash recovery and repeated crash rounds are covered by
`Remoteproc_Restart_Validation`. PDR across a restart is covered by
`PDR_SSR_Notification_Validation`.

## What the kernel does

`drivers/remoteproc/qcom_sysmon.c` adds a sysmon subdevice to every Qualcomm
PAS remote processor. During a stop and start of processor `T`:

- `sysmon_stop()` sends a graceful shutdown request to `T`. The SSCTL service
  (QRTR service 43) is used when `T` registers it; v2 servers use the
  `ssctl_id` instance from `qcom_q6v5_pas.c`. Otherwise the request goes over
  the sysmon RPMsg channel. A successful SSCTL request logs
  `shutdown request completed`.
- Notifiers send four SSR events about `T` to each other running processor:
  `before_shutdown`, `after_shutdown`, `before_powerup` and `after_powerup`.
  Each event a peer accepts through SSCTL v2 logs `subsystem event accepted`
  against that peer's platform device.
- `qcom_q6v5_request_stop()` skips the SMP2P stop request when sysmon has
  already acknowledged the shutdown. The firmware signals boot through the
  SMP2P `q6v5 ready` interrupt.

The success messages are `dev_dbg()`. The suite therefore enables dynamic
debug for `qcom_sysmon.c` for the duration of the run, and in cleanup restores
the sites that were not printing before.

Kernels built without `CONFIG_DYNAMIC_DEBUG`, such as the stock QLI images,
cannot print those messages. Every failed request or event is still logged
with `dev_err()`, and an acknowledged shutdown still skips the SMP2P stop
request. The suite then checks those two instead and records one SKIP line,
`Peer event acceptance not verified`, with the detected reason (no dynamic
debug control file, or no `qcom_sysmon.c` site in it, and the
`CONFIG_DYNAMIC_DEBUG` state). The cycle lines and the final PASS line say
that peer acceptance was not verified. A peer whose sysmon has neither an
SSCTL v2 connection nor an rpmsg endpoint drops the events without any log
(`qcom_sysmon.c`), so on such kernels that fault is not detected. Use a
kernel with `CONFIG_DYNAMIC_DEBUG` for full peer coverage.

## Checks

Discovery runs without `--exercise 1` and is read-only. It requires at least
one selected running processor with a writable state control, and at least two
running processors.

With `--exercise 1`, each selected processor goes through `--rounds`
stop/start cycles. The suite stops at the first failed cycle.

The target's QRTR node is the one node whose servers disappear while the
processor is stopped. A peer is a running processor on another node that
registers an SSCTL v2 server (service 43, version 2, non-zero instance).

Each cycle must meet every condition below:

- The stop reaches `offline` and the start reaches `running` within
  `--timeout` seconds.
- While the target is stopped, exactly one QRTR node disappears, and every
  peer keeps all of its QRTR servers.
- After the start, every server of the target's node is registered again
  within the deadline.
- When the target registered an SSCTL v2 server, its device logs
  `shutdown request completed` exactly once. Without dynamic debug, the
  target's `q6v5 stop` interrupt must stay unchanged instead.
- With dynamic debug, the number of peer devices that log
  `subsystem event accepted` equals the number of SSCTL v2 peers, and each of
  them logs it exactly 4 times.
- No sysmon error appears in the kernel log, for example
  `timeout waiting for sysmon ack`, `failed to send subsystem event`,
  `subsystem event rejected`, `shutdown request rejected` or
  `timeout waiting for ssctl service`.
- The kernel log has `remote processor <name> is now up`, and no fault block
  that names sysmon, remoteproc, q6v5, QRTR, GLINK or SMP2P.
- SMP2P interrupts. `ready`, `stop` and `handover` are counted on the target's
  own line, whose chip column names its SMP2P device (such as `smp2p-adsp`),
  found through the processor's `supplier:` device link. Without that link,
  every line with the action name is counted. `wdog` and `fatal` are counted
  over all processors:
  - `q6v5 ready` grows by at least 1, because firmware can raise it more than
    once while it boots;
  - `q6v5 wdog` and `q6v5 fatal` do not change;
  - `q6v5 stop` does not change when the SSCTL shutdown was acknowledged;
  - the `q6v5 handover` change is recorded only, because the kernel also
    handles a boot without a handover.

A check is left out when the image lacks the matching interrupt.

## Output

Each cycle produces one PASS or FAIL line, for example:

```
processor=adsp round=1: shutdown_acked=1, 3/3 SSCTL peers accepted 4 events, device=30000000.remoteproc qrtr_node=5 target_ssctl_v2=1 ssctl_peer_nodes=10,13,17 stop_ms=1010 total_ms=4120 smp2p=smp2p-adsp wdog_delta=0 fatal_delta=0 ready_delta=1 handover_delta=1 stop_delta=0
```

- `device=` and `qrtr_node=` identify the target; `target_ssctl_v2=1` means
  it registers an SSCTL v2 server, so its shutdown must be acknowledged.
- `ssctl_peer_nodes=` lists the QRTR nodes of the running peers that
  register an SSCTL v2 server.
- `stop_ms` is the time from the stop request to `offline`, and `total_ms`
  the time until the target is `running` and its QRTR servers are back.
  Both are measured with one-second polling.
- `smp2p=` names the SMP2P device whose interrupts are counted, followed by
  the interrupt changes.
- Without dynamic debug the line says `(SMP2P stop interrupt)` and
  `N SSCTL peers registered, peer event acceptance not verified`.

A FAIL line names the failed checks and adds the same fields. Before it, the
suite replays the accepted-event counts per peer (`[SSR-NOTIFY-PEERS]`), the
QRTR servers that peers lost (`[SSR-NOTIFY-QRTR-MISSING]`) or that the target
did not register again (`[SSR-NOTIFY-QRTR-NOT-RESTORED]`), the kernel lines
of the target, its device and sysmon (`[SSR-NOTIFY-KERNEL]`) and the kernel
fault blocks (`[SSR-NOTIFY-FAULT]`). It prints each line only once.
The final result line repeats the first FAIL line.

Cleanup logs what it does. `[SSR-NOTIFY-CLEANUP]` reports a processor it had
to start again and the restored dynamic debug flags, with the number of
sites switched off again. After any cycle, `[SSR-NOTIFY-FINAL]` lists the
state of every remoteproc.

## YAML files

`Remoteproc_SSR_Notification_Validation.yaml` cycles every running processor
except `modem`. Each per-processor YAML pins one processor through
`SSR_NOTIFY_PROCESSORS` and names its result with `SSR_NOTIFY_RES_SUFFIX`, so
it writes `Remoteproc_SSR_Notification_Validation_<SUFFIX>.res`:

| YAML | Processor | Lab boards with the processor |
|---|---|---|
| `Remoteproc_SSR_Notification_Validation_ADSP.yaml` | `adsp` | every board except shikra |
| `Remoteproc_SSR_Notification_Validation_CDSP.yaml` | `cdsp` | every board except rb1 |
| `Remoteproc_SSR_Notification_Validation_CDSP1.yaml` | `cdsp1` | iq-9075-evk, qcs9100-ride-sx |
| `Remoteproc_SSR_Notification_Validation_GPDSP0.yaml` | `gpdsp0` | iq-8275-evk, iq-9075-evk, qcs8300-ride-sx, qcs9100-ride-sx |
| `Remoteproc_SSR_Notification_Validation_GPDSP1.yaml` | `gpdsp1` | iq-9075-evk, qcs9100-ride-sx |
| `Remoteproc_SSR_Notification_Validation_MODEM.yaml` | `modem` | rb1-core-kit; shikra-evk lists it, but it is offline after boot |
| `Remoteproc_SSR_Notification_Validation_WPSS.yaml` | `wpss` | rb3gen2-core-kit |
| `Remoteproc_SSR_Notification_Validation_LPAICP.yaml` | `lpaicp` | shikra-evk |

There is no YAML for `soccp` (glymur, kaanapali). It is `attached`: the boot
firmware starts it before Linux, and the suite stops and starts only
processors that Linux booted.

On a board without the pinned processor, the YAML returns SKIP with the
reason: the processor is not a remoteproc on the target (with the list of
remoteprocs), it is not running (with its state), its state control is not
writable, or it has no parent device.

The processors' firmware is in the base image, so none of these YAMLs needs
the overlay image.

## Safety and LAVA isolation

The suite runs only when `--exercise 1` is given, and it must run as root.

- Every YAML enables the exercise. Run it in a fresh-boot job by itself, with
  an explicit selection:
  `{"Runner/suites/Kernel/Baseport/Remoteproc_SSR_Notification_Validation": {"path": "Runner/suites/Kernel/Baseport/Remoteproc_SSR_Notification_Validation/Remoteproc_SSR_Notification_Validation.yaml", "group": "pre-merge-basic", "fresh_boot": true}}`.
  The dispatcher's risky-word gate does not flag this suite, because it only
  stops and starts processors, but the isolation still protects the tests that
  would run after it. Several per-processor YAMLs may share one job, because
  each starts its processor again before it ends.
- Only a graceful stop and start is used; no crash is injected.
- `modem` is restarted only when `--processors` names it.
- Stopping `adsp` drops audio, sensors and, through `pmic_glink`, USB Type-C
  and charger services until it is running again. Stopping `wpss` drops Wi-Fi.
  The suite always starts the processor again, in the cycle or in cleanup.

## Parameters

| CLI option | YAML parameter | Default | Meaning |
|---|---|---|---|
| `--exercise 0\|1` | `SSR_NOTIFY_EXERCISE` | `0` (YAML `1`) | `1` stops and starts the selected processors |
| `--processors LIST` | `SSR_NOTIFY_PROCESSORS` | every running processor except `modem` | comma-separated remoteproc names |
| `--rounds N` | `SSR_NOTIFY_ROUNDS` | `1` | stop/start cycles per processor, 1 to 100 |
| `--timeout S` | `SSR_NOTIFY_TIMEOUT` | `60` | deadline for each stop, start and re-registration, 1 to 600 seconds |
| `--res-suffix NAME` | `SSR_NOTIFY_RES_SUFFIX` | empty | appends `_NAME` to the result name, `.res` file and evidence directory; letters, digits, `_` and `-` |

## Run

```sh
cd Runner/suites/Kernel/Baseport/Remoteproc_SSR_Notification_Validation
./run.sh                                    # discovery only
./run.sh --exercise 1                       # one cycle per eligible processor
./run.sh --exercise 1 --processors cdsp --rounds 10
./run.sh --exercise 1 --processors wpss --res-suffix WPSS
```

## Results

The result file is `Remoteproc_SSR_Notification_Validation.res`, or
`Remoteproc_SSR_Notification_Validation_<SUFFIX>.res` with `--res-suffix`.
The suite returns SKIP in these cases:

- fewer than two processors are running;
- no selected processor can be stopped; when `--processors` names the
  processors, the SKIP gives the reason for each;
- QRTR is unavailable.

A processor named in `--processors` that cannot be stopped is a SKIP line
when other processors can be.

An unknown option or an option without its value is a FAIL written to the
result file (with the `--res-suffix` name when it was parsed before the
error), so a mistyped job parameter still shows up as a failed testcase.

Evidence goes under
`results/Remoteproc_SSR_Notification_Validation[_<SUFFIX>]/run-*/<processor>/round-N/`:

- the QRTR topology before, while stopped and after;
- the `/proc/interrupts` totals before the cycle;
- the kernel log of the cycle;
- the accepted-event counts for each peer;
- the SSCTL peer nodes, the replayed kernel lines and any fault blocks.

## Sources

The checks follow the qualcomm-linux kernel at `40a0ee4d8923`:

- `drivers/remoteproc/qcom_sysmon.c`, `qcom_q6v5.c`, `qcom_q6v5_pas.c`
- `drivers/remoteproc/remoteproc_core.c`, `remoteproc_sysfs.c`
- `drivers/soc/qcom/smp2p.c`
- `include/linux/soc/qcom/qmi.h` (`QMI_SERVICE_ID_SSCTL` is `0x2b`)
- `net/qrtr/ns.c`
