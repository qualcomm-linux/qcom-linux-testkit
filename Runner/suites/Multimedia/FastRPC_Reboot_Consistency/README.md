# FastRPC_Reboot_Consistency

Config 2/overlay build required (FastRPC image with `fastrpc_test` and the DSP
skeleton libraries). **Destructive: reboots the target.**

Checks that FastRPC comes back the same after a reboot:

1. **arm** (`--phase arm`): discovers the runnable DSP domains (fastrpc-healthcheck,
   else remoteproc + `/dev/fastrpc-*`), runs `fastrpc_test` on every domain x
   supported PD, and records the pass matrix, the subtest counts and the DSP
   firmware identity (remoteproc names and firmware, socinfo image versions when
   debugfs exposes them) in `--state-dir`. A failing baseline FAILs.
2. **trigger** (`--phase trigger`): schedules a background reboot (`--reboot-delay` / `REBOOT_DELAY`, default 20 s, 0 to 3600) when a reboot is pending and returns, so the test action ends normally and the job's login boot action waits for the target. It writes no result and records `triggered=EPOCH` in the state; the reboot outcome goes to `reboot.log` in the state dir. A verify that runs before the reboot happened waits for it (delay + 120 s) and prints that log, then FAILs only if the boot_id still did not change.
3. **verify** (`--phase verify`), in the next boot: the `boot_id` changed, the same
   domain set is runnable (waiting up to `--ready-timeout`), the same matrix passes
   with the same subtest counts, the firmware identity is unchanged, and the new
   boot log has no kernel fault on the FastRPC/DSP paths (`kernel_fault_report`).
4. Steps 2 and 3 repeat for `--cycles` cycles; the verdict of the last cycle
   covers all of them, and any failing cycle ends the run.

`--phase auto` (default) verifies when a fresh pending reboot exists, otherwise arms.

## Standalone usage

    ./run.sh --phase arm --state-dir /var/tmp/frrc --cycles 3
    ./run.sh --phase trigger --state-dir /var/tmp/frrc     # reboots
    ./run.sh --phase verify --state-dir /var/tmp/frrc      # after each boot
    # or after every boot, until the final verdict: ./run.sh --phase auto

`REBOOT_CMD` overrides the reboot command. Result: `FastRPC_Reboot_Consistency.res`
in the current directory, evidence under `results/FastRPC_Reboot_Consistency`.

## Parameters

`PHASE`, `CYCLES` (3), `STATE_DIR` (/var/tmp/FastRPC_Reboot_Consistency),
`BIN_DIR` (/usr/bin), `TIMEOUT` (120 s per run), `READY_TO` (60 s),
`HEALTHCHECK_TIMEOUT` (15 s), `REBOOT_DELAY` (20 s), `MAX_FIRST_SUCCESS` (0 = report only, see the `_KPI` suite), `STATE_MAX_AGE` (3600 s, `auto` discards an older
unverified pending state). All have the same names as run.sh options.

## LAVA

Dispatch with `fresh_boot` on the overlay image. The definition's last step
reboots; the job needs a login boot action after it (hard_reset fallback), and
the definition is repeated CYCLES + 1 times (arm, then one verify per cycle).

## Verdicts

- PASS: every cycle reproduced the baseline.
- FAIL: missing or extra domain, a combination no longer passing or with other
  subtest counts, changed firmware identity, unchanged `boot_id`, a kernel fault
  in the new boot, or a failing baseline.
- SKIP: not root, `fastrpc_test` or the skeleton/test libraries absent, no
  runnable domain, or verify without an armed baseline.

See also the `FastRPC_Reboot_Consistency_Stability` (10 cycles) and `FastRPC_Reboot_Consistency_KPI` entry points.
