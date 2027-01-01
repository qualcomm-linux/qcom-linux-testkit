# Reboot_Back_To_Back_Functional_Validation

Base image (systemd, no overlay packages needed). **Destructive: reboots the target.**
Level: functional (post-reboot health baseline over several back-to-back orderly
reboots). PRD: PR69536, PR69538. The reboot mechanics (warm, forced, panic) belong
to the sibling reboot suites; this suite owns what the system looks like after
each reboot.

## Phases

1. **arm** (`--phase arm`): waits for `systemctl is-system-running` to settle and
   records it, the failed units, remoteprocs (name and state), network interfaces
   with carrier (not `lo`), whole block devices, counts of `/dev/input/event*`,
   `/dev/snd/*`, `/dev/video*`, `/dev/media*` and the bound drivers
   (`/sys/bus/*/drivers/*` with a bound device) plus the pstore records (in
   `/sys/fs/pstore` and in the systemd-pstore archive `/var/lib/systemd/pstore`,
   name and cksum) and the arm `boot_id`. It publishes `<name>_Arm`, never the verdict name.
2. **trigger** (`--phase trigger`, the last YAML step, after `send-to-lava.sh`):
   when a reboot is pending, schedules a background reboot after
   `--reboot-delay` (default 20 s) and returns, so the next login boot of the
   job waits for the target. No result file. Nothing happens when the arm phase
   did not pass or after the last cycle.
3. **verify** (`--phase verify`) in the next boot: `boot_id` is new (differs
   from the arm boot and every verified boot); the system reaches `running`
   within `--boot-timeout` (default 180 s; `degraded` only when the baseline was
   degraded and there is no new failed unit); no failed unit beyond the
   baseline; within `--restore-timeout` (60 s) every baseline running
   remoteproc is running, every carrier interface and block device is back and
   no device-node class shrank and every bus/driver pair bound at arm is bound
   again; `reboot.log` holds the reboot request of this run's trigger in the
   previous boot (a power reset, watchdog or crash before it leaves none); when
   the journal keeps the previous boot, it shows an orderly shutdown and its
   kernel messages have no panic or oops (shutdown evidence: PID 1 reaching a
   reboot or shutdown target, journald stopping, `systemd-shutdown` or the
   kernel restart line); no new pstore crash record (`dmesg-*` in
   `/sys/fs/pstore` or the systemd-pstore archive, and the archive's
   `dmesg.txt`), compared with the previous cycle, so one record is reported
   once; no
   `Kernel panic`, `Oops`, `Unable to handle kernel`, `BUG:` or
   `Internal error:` in the boot log. Each verify prints one
   `[REBOOT-CYCLE] cycle=<n>/<CYCLES> boot_id=... previous_boot_id=...
   boot_finished=... running_polled_uptime=... wait_running=... restore=...
   verify=... checks: ...` line.
4. Verify phases 1 to CYCLES-1 publish `<name>_Cycle<n>` and keep a reboot
   pending, also after a failed cycle, so the remaining boots of the job run.
   Verify phase CYCLES publishes `<name>`, the verdict, and prints
   `[REBOOT-VERDICT] verified_new_boots=<k>/<CYCLES> ...` and the
   min/median/max boot finish uptime in ms. The KPI is systemd's
   `FinishTimestampMonotonic` (the end of the boot transaction), not the time
   this phase first polled, which comes after the login and the test shell
   start; the polled uptime is the fallback, and the source is printed.

`--phase auto` (default) verifies a fresh pending reboot, otherwise arms.
Every arm and verify phase first seeds the wall clock once (`ensure_reasonable_clock`:
the RTC, then the kernel build time) and waits, bounded by `TIME_SYNC_WAIT`, for a
running time service (`wait_for_time_sync`), so the console timestamps are readable.
Freshness never compares wall-clock times, because the target clock steps at
NTP sync between boots. A state written in the current boot is fresh for
`STATE_MAX_AGE` seconds of uptime. A state from an earlier boot is fresh when
`journalctl --list-boots` places that boot at index -1 (the previous boot).
With a volatile journal it is fresh when the current boot is at most
`STATE_MAX_AGE` seconds up.

## Standalone usage

    ./run.sh --phase arm --state-dir /var/lib/rbb --cycles 5
    ./run.sh --phase trigger --state-dir /var/lib/rbb     # reboots in 20 s
    # after each boot, until the verdict of cycle 5:
    ./run.sh --phase auto --state-dir /var/lib/rbb
    ./run.sh --phase trigger --state-dir /var/lib/rbb

Result: `Reboot_Back_To_Back_Functional_Validation.res` in the current
directory (holding the `_Arm`, `_Cycle<n>` or verdict id of the phase that ran),
evidence under `results/Reboot_Back_To_Back_Functional_Validation` and the
per-cycle record in `<state-dir>/boots.tsv`. `REBOOT_CMD` overrides the reboot
command.

## Parameters

`PHASE`, `CYCLES` (5), `STATE_DIR`, `BOOT_TO` (180 s), `RESTORE_TO` (60 s),
`STATE_MAX_AGE` (3600 s of uptime), `REBOOT_DELAY` (20 s); same names as the options.
`TIME_SYNC_WAIT` (20 s, 0 = no wait) bounds the wait for the time service.

## LAVA

The YAMLs declare `testkit: {reboot: {mode: warm, cycles: CYCLES, minutes: 10}}`.
The Testkit PR controller then builds an isolated fresh-boot job: the arm phase
(`PHASE=arm`, test action timeout with `skip: true`), then CYCLES times a login
boot without reset and a verify phase (`PHASE=verify`, the same `STATE_DIR`);
every verify but the last has a skippable timeout because it arms the next
reboot. Do not pass `PHASE` or `STATE_DIR` in the selection, the controller sets
them; CYCLES is 1 to 20 there.

Other workflows (lava-test-plans, qcom-next jobs) build the same layout: this
definition with `PHASE: arm`, then CYCLES pairs of a `minimal` boot with
`auto_login` and no reset and this definition with `PHASE: verify`, all with
one persistent `STATE_DIR`. The arm and every verify but the last are the only
definition of their test action, with a short timeout and `skip: true`, because
the reboot follows the action 20 s later. Do not add a `hard_reset` or power
action between them: the verify phases then see a reset that is not this run's
warm reboot and fail. A login boot that times out means the warm reboot did not
happen, which is a failure of the cycle, not a reason to reset the board. Run
the suite in its own job, or with the arm as the first test definition after
the deploy and boot, and run no other definition between the arm and the last
verify: the baseline would otherwise hold another suite's state (a loaded
module, a started remoteproc) that a reboot clears. Only the result of the last verify,
`<name>`, is the verdict; `<name>_Arm` and `<name>_Cycle<n>` are per-phase
evidence. A job with fewer verify phases than CYCLES has no verdict.

## Image matrix

systemd, remoteproc, the net, block, input, sound and video class nodes are part
of the base image (kernel config and `packagegroup-qcom-*` base images); a node
class absent in the baseline is not required afterwards. No overlay or debug
package is needed.

## Verdicts

- PASS (`<name>`, last verify): CYCLES distinct new boot_ids were verified in
  sequence (cycle 1 to CYCLES, each once) and every cycle restored the baseline.
- FAIL (`<name>`): fewer than CYCLES distinct new boot_ids verified in sequence,
  or any cycle failed: unchanged or repeated `boot_id`, no reboot request of
  this run before the new boot, no orderly shutdown in a persistent journal of
  the previous boot, system not running
  within BOOT_TO, a new failed unit, a missing remoteproc/interface/block
  device/node/driver, a new pstore crash record, panic or oops, unreadable boot
  log, KPI goal exceeded, a state directory that is read-only or a user that is
  not root after the reboot. Also a verify phase with no armed baseline or no
  pending reboot before it (the job layout did not run the arm and reset).
- `<name>_Cycle<n>` PASS/FAIL: that cycle alone; `<name>_Arm` PASS/FAIL: the
  baseline was recorded and the reboot armed.
- SKIP (`<name>_Arm`): not root, no writable state directory, state directory on
  tmpfs, no systemctl at arm.

## Variants

`Reboot_Back_To_Back_Stability.yaml` (level stability, CYCLES=10, own result
`Reboot_Back_To_Back_Stability` and state dir) and `Reboot_Back_To_Back_KPI.yaml`
(level kpi, own result `Reboot_Back_To_Back_KPI`, `--max-running-uptime` /
`MAX_RUNNING_UPTIME` goal, 0 = report only, FAIL when a cycle exceeds a supplied
goal). They run this same run.sh with `--result-name`.

## Limits

Reboot mechanics (forced, panic) belong to the sibling reboot suites. A volatile
journal (the Yocto default) leaves the trigger's `reboot.log` request as the
only restart evidence; the orderly-shutdown check then does not run (logged).
