# PDR across SSR validation

`PDR_SSR_Notification_Validation` checks Protection Domain Restart (PDR)
notifications across a remote processor subsystem restart (SSR). It restarts
each selected processor and requires that the processor's PDR notifier goes
away and comes back, that the PDR clients recover, and that the PD locator
still returns the same domain list.

The generic crash-recovery checks (crash counters, RPMsg channels and child
devices restored, repeated crash rounds) belong to
`Remoteproc_Restart_Validation`. This suite covers only what PDR adds on top of
a restart.

## How PDR is observed

The kernel PDR client, `drivers/soc/qcom/pdr_interface.c`, works in three
steps:

1. It asks the PD locator (QRTR service 64, version 1, instance 1) for the
   domains of a service.
2. It looks up the notifier (QRTR service 66, `QMI_SERVICE_ID_SERVREG_NOTIF`)
   whose instance is the domain's instance.
3. It reports the PD down when the name service deletes that notifier
   (`pdr_notifier_del_server()`). It reports the PD up after the notifier is
   registered again and the listener registration succeeds.

The name service sends every registration and deletion to the open lookups
(`net/qrtr/ns.c`, `lookup_notify()`). The bundled client
`Runner/utils/qrtr_lookup.py --watch` keeps its lookup open after the listing
and prints each later event as:

`EVENT <ms> <new|del> <service> <version> <instance> <node> <port>`

So the suite sees the same notifier events as the kernel PDR client, through
the public QRTR control protocol, and needs no debug interface for this part.

Processors and PDs are paired dynamically.

- The domains come from a read-only `SERVREG_LOC_GET_DOMAIN_LIST` query
  (`Runner/utils/pd_mapper_client.py`). The kernel mapper is asked for
  `tms/servreg`; a userspace mapper is asked for a service from the running
  processors' registry files.
- Domain names have the form `msm/<processor>/<pd>`. In
  `drivers/soc/qcom/qcom_pd_mapper.c`, `<processor>` is the remoteproc name,
  which `qcom_q6v5_pas.c` sets to the sysmon name. A processor named
  `<name>0`, such as `gpdsp0`, also matches `msm/<name>/...`.
- A processor is eligible only when it is running and a notifier for one of its
  PD instances is registered in the live QRTR topology.

The suite never selects a processor by its remoteproc index.

## Checks

Discovery runs without `--exercise 1` and is read-only:

- one PD locator `64:1:1` is registered, and it returns a domain list;
- at least one selected running processor has a registered PDR notifier.

With `--exercise 1`, each eligible processor is restarted `--rounds` times.
The suite stops at the first failed restart. Each restart must meet every
condition below within `--timeout` seconds:

- The notifier for every PD instance is deleted, and then registered again
  later.
- The remoteproc state is `running` again.
- The number of APR/GPR devices (`/sys/bus/aprbus/devices`) is back to its
  value before the restart. `apr_pd_status()` removes these devices when their
  PD goes down and registers them again when PDR reports it up.
- The PD locator `64:1:1` was not deleted.
- The kernel log has `remote processor <name> is now up`. In crash mode it also
  has `handling crash #N in <name>`.
- The kernel log has no `PDR: ... failed` or `PDR: ... disabled` error, and no
  fault block (BUG, WARNING, Oops) that names PDR, QRTR, remoteproc, q6v5,
  sysmon, GLINK, APR or pmic_glink.
- The restarted processor raises its SMP2P `q6v5 ready` interrupt at least
  once. Every q6v5 processor has its own `q6v5 ready` line, so the suite
  counts only the line whose chip column names the processor's SMP2P device
  (such as `smp2p-adsp`), found through the processor's `supplier:` device
  link. Without that link, it counts every `q6v5 ready` line. Firmware can
  raise ready more than once while it boots, so only a missing ready
  interrupt fails.
- The `q6v5 wdog` and `q6v5 fatal` interrupts do not change on any processor,
  because neither mode makes the firmware raise them.

After all restarts:

- every QRTR server registered before the restarts is registered again within
  `--timeout` seconds (ports may change; servers of a restarted processor can
  take several seconds to return);
- the PD locator returns the same domain list.

## Output

Each restart produces one PASS or FAIL line, for example:

```
processor=adsp round=1 mode=crash: notifier unregistered and registered again, running again within 6020ms, notifier=QRTR-66 nodes=5 instance=74 del_ms=190 new_ms=1170 down_ms=980 ms_from=request aprbus_devices=2->2 smp2p=smp2p-adsp ready_delta=4 wdog_delta=0 fatal_delta=0
```

- `notifier=QRTR-66 nodes=` names the notifier service and the QRTR nodes
  that host it.
- For each PD instance, `del_ms` and `new_ms` are the milliseconds from the
  restart request to the deletion and the new registration of its notifier,
  and `down_ms` is how long the notifier was unregistered. The client records
  `/proc/uptime` on its `WATCH begin` line for this. Without it, the times
  count from the start of the watch, shown as `ms_from=watch-start`. A
  missing event is shown as `missing`.
- `running again within` is measured with one-second polling.
- `smp2p=` names the SMP2P device whose `q6v5 ready` interrupts are counted;
  `ready_delta`, `wdog_delta` and `fatal_delta` are the interrupt changes.

A FAIL line names the failed checks and adds the same evidence. Before it,
the suite replays the round's PD locator and notifier QRTR events
(`[PDR-SSR-QRTR-EVENTS]`), the kernel lines of the processor and PDR
(`[PDR-SSR-KERNEL]`) and the kernel fault blocks (`[PDR-SSR-FAULT]`). It
prints each line only once.
The final result line repeats the first FAIL line.

Cleanup logs what it does. `[PDR-SSR-CLEANUP]` reports a QRTR watch it
stopped, for example after a signal, and each processor it had to start
again. After any restart, `[PDR-SSR-FINAL]` lists the state of every
remoteproc.

## Restart modes

- `crash` (default) writes `1` (watchdog) to
  `/sys/kernel/debug/remoteproc/remoteprocN/crash`.
  `remoteproc_debugfs.c` passes that to `rproc_report_crash()`, so the kernel
  runs the real crash handler, coredump and automatic recovery. The firmware
  itself does not crash. The suite requires `recovery` to be `enabled` and
  `coredump` not to be `inline`, read from sysfs or, if sysfs lacks them, from
  debugfs. It never changes either policy. It returns SKIP when the policy or
  the debugfs control does not allow a recovery.
- `stop-start` writes `stop` and then `start` to `/sys/class/remoteproc/*/state`.
  This is a graceful shutdown that sysmon acknowledges.

## YAML files

`PDR_SSR_Notification_Validation.yaml` crash-restarts every eligible
processor except `modem`. Each per-processor YAML pins one processor through
`PDR_SSR_PROCESSORS` and names its result with `PDR_SSR_RES_SUFFIX`, so it
writes `PDR_SSR_Notification_Validation_<SUFFIX>.res`:

| YAML | Processor | Lab boards with the processor |
|---|---|---|
| `PDR_SSR_Notification_Validation_ADSP.yaml` | `adsp` | every board except shikra |
| `PDR_SSR_Notification_Validation_CDSP.yaml` | `cdsp` | every board except rb1 |
| `PDR_SSR_Notification_Validation_CDSP1.yaml` | `cdsp1` | iq-9075-evk, qcs9100-ride-sx |
| `PDR_SSR_Notification_Validation_GPDSP0.yaml` | `gpdsp0` | iq-8275-evk, iq-9075-evk, qcs8300-ride-sx, qcs9100-ride-sx |
| `PDR_SSR_Notification_Validation_GPDSP1.yaml` | `gpdsp1` | iq-9075-evk, qcs9100-ride-sx |
| `PDR_SSR_Notification_Validation_MODEM.yaml` | `modem` | rb1-core-kit; shikra-evk lists it, but it is offline after boot |

These are the processors that `qcom_pd_mapper.c` at `40a0ee4d8923` gives PD
domains on the lab SoCs. There is no YAML for:

- `wpss` (rb3gen2) and `lpaicp` (shikra), which serve no PD domain, so they
  have no PDR notifier;
- `soccp` (glymur, kaanapali), which is `attached`: the boot firmware
  starts it before Linux, and the suite restarts only processors that Linux
  booted.

On a board without the pinned processor, the YAML returns SKIP with the
reason: the processor is not a remoteproc on the target (with the list of
remoteprocs), it is not running (with its state), it serves no PD domain, or
it registers no PDR notifier.

The processors' firmware is in the base image, so none of these YAMLs needs
the overlay image.

## Safety and LAVA isolation

The suite runs only when `--exercise 1` is given, and it must run as root.

- Every YAML enables the exercise, so run each one only in a fresh-boot job
  by itself.
- The CI dispatcher flags each YAML as risky because `PDR_SSR_MODE` is `crash`.
  It then requires an explicit selection with `fresh_boot`, for example
  `{"Runner/suites/Kernel/Baseport/PDR_SSR_Notification_Validation": {"path": "Runner/suites/Kernel/Baseport/PDR_SSR_Notification_Validation/PDR_SSR_Notification_Validation.yaml", "group": "pre-merge-basic", "fresh_boot": true}}`.
  Without that selection the PR preparation step stops with
  `needs an explicit fresh_boot selection`. This is expected. A list of
  such selections for the suite gives one fresh-boot job per YAML.
- With `coredump` set to `enabled`, every crash builds a coredump.
  `drivers/base/devcoredump.c` keeps at most one dump per failing device until
  it is read or times out, so repeated rounds do not accumulate dumps.
- The debugfs crash report does not panic the kernel. A processor that fails to
  recover stays `crashed`, so the suite stops at the first failure, and cleanup
  reports a failure if it cannot return the processor to `running`.
- `modem` is restarted only when `--processors` names it.
- A restart of `adsp` drops the services hosted on it until recovery: audio,
  sensors and, through `pmic_glink`, the USB Type-C and charger services on
  boards that use them, such as hamoa and glymur. Do not run the suite where
  the LAVA link depends on that USB-C port.
- On the qcom-next debug images, a crash-mode restart of `adsp` resets the
  whole SoC into RAM-dump mode on glymur-crd, kaanapali-mtp, sm8750-mtp,
  rb1-core-kit and rb3gen2-core-kit, a few hundred milliseconds after
  `recovering adsp`. The job then ends incomplete and the board needs a power
  cycle. A graceful stop and start of `adsp` recovers on the same boards, so
  use `--mode stop-start` there until the crash path is fixed.

## Parameters

| CLI option | YAML parameter | Default | Meaning |
|---|---|---|---|
| `--exercise 0\|1` | `PDR_SSR_EXERCISE` | `0` (YAML `1`) | `1` restarts the selected processors |
| `--processors LIST` | `PDR_SSR_PROCESSORS` | every eligible processor except `modem` | comma-separated remoteproc names |
| `--mode MODE` | `PDR_SSR_MODE` | `crash` | `crash` or `stop-start` |
| `--rounds N` | `PDR_SSR_ROUNDS` | `1` | restarts per processor, 1 to 100 |
| `--timeout S` | `PDR_SSR_TIMEOUT` | `60` | deadline for each restart, 1 to 600 seconds |
| `--res-suffix NAME` | `PDR_SSR_RES_SUFFIX` | empty | appends `_NAME` to the result name, `.res` file and evidence directory; letters, digits, `_` and `-` |

## Run

```sh
cd Runner/suites/Kernel/Baseport/PDR_SSR_Notification_Validation
./run.sh                                       # discovery only
./run.sh --exercise 1                          # crash-recover every eligible processor once
./run.sh --exercise 1 --processors cdsp --mode stop-start --rounds 5
./run.sh --exercise 1 --processors adsp --res-suffix ADSP
```

## Results

The result file is `PDR_SSR_Notification_Validation.res`, or
`PDR_SSR_Notification_Validation_<SUFFIX>.res` with `--res-suffix`. The
suite returns SKIP in these cases:

- QRTR, the PD locator or `python3` is unavailable;
- no selected processor has a registered PDR notifier; when `--processors`
  names the processors, the SKIP gives the reason for each;
- no selected processor could be restarted in the chosen mode;
- the suite is not running as root.

A processor named in `--processors` that cannot be restarted is a SKIP line
when other processors can be.

An unknown option or an option without its value is a FAIL written to the
result file (with the `--res-suffix` name when it was parsed before the
error), so a mistyped job parameter still shows up as a failed testcase.

Evidence goes under
`results/PDR_SSR_Notification_Validation[_<SUFFIX>]/run-*/`:

- the initial and final QRTR topologies;
- the domain lists (`pd_domains_*.tsv.returned`);
- one directory per round, `<processor>/round-N/`, with the watched QRTR
  events (`qrtr_events.log`), the kernel log of the round, and any PDR errors
  or fault blocks.

## Sources

The checks follow the qualcomm-linux kernel at `40a0ee4d8923`:

- `drivers/soc/qcom/pdr_interface.c`, `drivers/soc/qcom/pdr_internal.h`,
  `include/linux/soc/qcom/pdr.h`
- `drivers/soc/qcom/qcom_pd_mapper.c`, `drivers/soc/qcom/apr.c`,
  `drivers/soc/qcom/pmic_glink.c`
- `drivers/remoteproc/remoteproc_core.c`, `remoteproc_debugfs.c`,
  `remoteproc_sysfs.c`, `qcom_q6v5.c`, `qcom_q6v5_pas.c`
- `net/qrtr/ns.c`
