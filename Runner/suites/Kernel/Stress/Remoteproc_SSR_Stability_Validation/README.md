# Remoteproc SSR stability validation

`Remoteproc_SSR_Stability_Validation` restarts the selected remote processors
over and over and checks that every restart is complete and that nothing
leaks. One iteration restarts each selected processor once, in turn. The run
ends after `--iterations` iterations, or earlier when `--duration` seconds
have passed, and stops at the first failing restart, which it reports as
`First failing iteration: iteration=N processor=<name>: <problems>`.

Every restart must:

- reach `running` again within `--timeout` (graceful stop/start, or the
  automatic recovery after a debugfs crash report);
- delete every QRTR server of the processor's node and register each again,
  as QRTR clients and the PDR client (notifier service 66) observe it through
  the name service (`qrtr_lookup.py --watch`);
- bring back every RPMsg channel the processor had at the start of the run;
- leave the QRTR servers of every other node registered;
- log `remote processor <name> is now up` (and `handling crash #N` in crash
  mode), no failed qcom_sysmon request or event, and no BUG/WARNING/Oops
  attributed to remoteproc, q6v5, sysmon, QRTR, GLINK, SMP2P, FastRPC, PDR or
  RPMsg;
- raise the processor's SMP2P `q6v5 ready` interrupt and, in graceful mode,
  no `q6v5 wdog` or `q6v5 fatal` interrupt.

Resource health is measured from the end of iteration 1, because a first
restart can allocate state that stays: allocated file handles
(`/proc/sys/fs/file-nr`), unreclaimable slab and the task count must not grow
beyond the limits. The baseline and the end values are each the minimum of
five snapshots one second apart, so that clients reconnecting right after a
restart do not count as growth while a leak stays in every snapshot. When a
counter grew too much, the log names the processes whose open file
descriptors grew (`process_fd_growth.log`) and prints `iterations.tsv`, so
that a userspace holder can be told from a kernel-internal leak. Each
restart's values are kept in `iterations.tsv`.

## Parameters

| CLI option | YAML parameter | Default (YAML) | Meaning |
|---|---|---|---|
| `--mode` | `SSR_STAB_MODE` | `stop-start` | `stop-start` or `crash` |
| `--processors` | `SSR_STAB_PROCESSORS` | every running processor except `modem` | comma-separated remoteproc names |
| `--iterations` | `SSR_STAB_ITERATIONS` | `10` (`5`) | iterations, 1 to 1000 |
| `--duration` | `SSR_STAB_DURATION` | `0` (`240`) | no new iteration after this many seconds, 0 for no limit |
| `--timeout` | `SSR_STAB_TIMEOUT` | `60` | deadline of each restart step |
| `--max-file-growth` | `SSR_STAB_MAX_FILE_GROWTH` | `64` | allowed file handle growth |
| `--max-slab-growth-kb` | `SSR_STAB_MAX_SLAB_GROWTH_KB` | `4096` | allowed unreclaimable slab growth |
| `--max-task-growth` | `SSR_STAB_MAX_TASK_GROWTH` | `16` | allowed task count growth |
| `--res-suffix` | `SSR_STAB_RES_SUFFIX` | empty | appends `_NAME` to the result name |

`Remoteproc_SSR_Stability_Validation.yaml` runs graceful restarts.
`Remoteproc_SSR_Stability_Validation_Crash.yaml` runs crash restarts and
needs a fresh-boot job of its own.

## Run

```sh
cd Runner/suites/Kernel/Stress/Remoteproc_SSR_Stability_Validation
./run.sh --iterations 20 --processors adsp,cdsp
./run.sh --mode crash --iterations 5 --processors cdsp
```

The result is `Remoteproc_SSR_Stability_Validation[_<SUFFIX>].res`. It is
SKIP without root, QRTR or `python3`, or without a restartable processor. The
safety notes of `Remoteproc_SSR_Recovery_KPI` apply.
