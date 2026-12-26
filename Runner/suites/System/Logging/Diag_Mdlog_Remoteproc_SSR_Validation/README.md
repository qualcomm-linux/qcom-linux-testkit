# Diag_Mdlog_Remoteproc_SSR_Validation

Checks that `diag_mdlog` keeps logging while remote processors crash and
recover (PR45507).

Destructive: the suite crashes remote processors and sequences each crash and
recovery itself. In LAVA, dispatch it on lemans-evk (iq-9075) with
`fresh_boot` selected.
Config 2/overlay image only: diag_mdlog is shipped by libdiag-bin, which only
the overlay image adds (meta-qcom-distro qcom-multimedia-proprietary-image.bb),
so the base image SKIPs with "diag_mdlog is not installed".

## What it validates

A live `diag-router` is reused, otherwise an installed one is started and
stopped at the end; without one a SKIP line says its survival is not checked. `diag_mdlog` is started into the suite's evidence directory. The output
must grow before any crash; when it does not, output growth after a recovery
is not asserted and a SKIP line says so, while every other check still runs.
For each iteration the suite writes the crash type to the remoteproc debugfs
`crash` control (`rproc_report_crash()`, which runs the kernel recovery
handler) of the modem or, when no modem is restartable, of every running
remoteproc with recovery enabled. Each cycle must show:

- `handling crash #N in <name>` followed by `remote processor <name> is now up`
  on that remoteproc in the kernel log and sysfs `state` `running` within
  `--recovery-timeout`;
- `diag_mdlog` still alive;
- the `diag-router` found or started before the first crash, if any, still alive;
- its output grown within `--growth-timeout` of the recovery;
- no kernel fault block attributed to remoteproc, q6v5, sysmon, rpmsg, glink,
  smp2p, qrtr or DIAG in the cycle's kernel log. Other faults are printed as
  a warning and not counted.

At the end `diag_mdlog` is stopped with SIGINT, then SIGTERM; needing SIGKILL
FAILs. The first failing cycle stops the run and keeps its evidence. A table
of iteration, processor, recovery seconds, kernel-timestamped recovery
milliseconds, output bytes and growth wait is printed, with a per-processor
summary. The debugfs crash control raises the crash in the kernel only, the
firmware does not fault.

## Standalone usage

```sh
cd Runner/suites/System/Logging/Diag_Mdlog_Remoteproc_SSR_Validation
./run.sh --iterations 3
```

| Option | Default |
| --- | --- |
| `--iterations N` | 3 |
| `--processors LIST` | modem, else every restartable processor |
| `--recovery-timeout S` | 60 |
| `--growth-timeout S` | 30 |
| `--qdss-mask MASK` | none (-q only when given; needs CoreSight tmc_etr0) |
| `--crash-type N` (0 MMU, 1 watchdog, 2 fatal error) | 1 |
| `--file-size MB` / `--file-count N` | 20 / 10 |
| `--keep-logs 0\|1` | 0 |
| `--stop-timeout S` | 10 |

The LAVA YAML passes the same values (`ITERATIONS`, `PROCESSORS`, ...). The
result is `Diag_Mdlog_Remoteproc_SSR_Validation.res`, evidence is under
`results/`. Root is required. A bad option publishes FAIL.

## SKIP reasons

- `diag_mdlog` is not installed;
- not root;
- no running remoteproc with recovery enabled and a writable debugfs crash
  control (a named `--processors` entry that is not restartable is recorded
  as SKIP);
- another `diag_mdlog` session already owns the peripherals.

Repetition with a resource leak gate is in
`Diag_Mdlog_Remoteproc_SSR_Stability`, recovery time in
`Diag_Mdlog_Remoteproc_SSR_KPI`. Crashing several processors at once is not
covered: it takes down shared glink and QRTR peers and is a separate
destructive objective.
