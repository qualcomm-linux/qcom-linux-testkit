# System_Shutdown_Validation

Destructive, phased validation of an orderly power-off (`systemctl poweroff`,
else `shutdown -h now`, else `poweroff`). Base build.
`System_Shutdown_Force_Validation` covers the forced power-off (`poweroff -f`)
with the same phases and evidence sources. The board is
powered off, so run it only on a board whose power the job can cycle, in a job
of its own.

The reset state, boot ID, kernel log mark, pstore and journal lookups, the
shutdown capture unit, the trigger and the evidence collection come from
`Runner/utils/lib_reboot_cycle.sh` (`shutdown_*`); the state is
`$STATE_DIR/state.env`.

## Phases

| Phase | What it does | Result name |
| --- | --- | --- |
| `arm` | records the mode, boot_id, the state dir's filesystem and block device in `$STATE_DIR/state.env` on persistent storage and installs the shutdown capture unit (below); SKIPs without root and FAILs on a volatile state dir | `System_Shutdown_Validation` |
| `trigger` | only when this boot is armed: saves the journal cursor, a kernel log mark and the uptime, marks the boot triggered, syncs, powers off. Otherwise it does nothing and publishes nothing | `System_Shutdown_Trigger`, written only when the power-off did not start (FAIL) |
| `verify` | after the next boot requires a new boot_id and judges the shutdown from the capture (else a persistent journal) and pstore console records, and the filesystems of the new boot | `System_Shutdown_Validation` |
| `auto` (default) | no state: arm then trigger; armed on this boot: trigger; otherwise verify | |

## Shutdown evidence

Yocto images keep the journal on a volatile mount (`/var/log` links to
`/var/volatile/log`), and their pstore backend may keep panic dumps only
(efi_pstore), so the previous boot's journal is usually gone after the power
cycle. On a systemd image the arm phase therefore installs the runtime unit
`/run/systemd/system/testkit-system-shutdown-capture.service`. It has
`DefaultDependencies=no`, `Before=basic.target sysinit.target shutdown.target`
and `RequiresMountsFor=$STATE_DIR`, so in an orderly shutdown it stops only
after every normal service has stopped, while `$STATE_DIR` is still mounted
read-write. Its stop command does nothing unless the state says this boot was
triggered. It then saves, with a 20 s timeout each:

* `journalctl --after-cursor=<cursor saved by the trigger>`, so only the
  shutdown window, to `shutdown-journal.log` (journalctl's stderr goes to
  `shutdown-journal.log.err`, never into the capture) and its exit code as
  `capture_journal_rc`;
* `systemctl list-jobs`, the pending jobs, to `shutdown-jobs.log`;
* the capture uptime, then syncs. The unit is gone after the reset.

The capture point is before the late part of the shutdown: unmounts, swap,
session scopes and other units without default dependencies stop after it.
The capture cannot show them, and neither can a persistent journal: journald
moves it back to `/run` (systemd-journal-flush `--relinquish-var`) before `/var`
is unmounted. Only a console record of the previous boot holds them.

The `/usr/lib/systemd/system-shutdown/` hooks are not used: they run after
the filesystems are read-only, so they cannot save anything.
`reboot_journal_bind` (persistent journal on the state dir) is not used
either: it needs a mount unit in `/etc/systemd/system` that also changes the
next boot and must be restored, it loses the same late window (journald
leaves `/var` before the bind is unmounted), and a forced cut may lose its
unsynced tail. When there is no capture and the image or a bind keeps a
persistent journal, verify reads that journal instead.

Verify reads, cut to the lines after the trigger (the kernel log mark, else
the trigger uptime):

* the capture, when its `capture_journal_rc` is 0; any other code (124 is the
  timeout) makes the capture incomplete, which is FAIL. Without a capture, the
  persistent journal of the boot that holds the mark, if any;
* `console-*` pstore records in `/sys/fs/pstore` and `/var/lib/systemd/pstore`
  that hold this trigger's kernel log mark. A record without the mark is from
  another boot and is not used. ramoops keeps its records in DRAM, which a
  real power-off rarely keeps, so expect no console record after most power
  cycles; the checks it would prove are then reported as not proven.

## Standalone usage

As root on the target console, from the same directory each time (evidence
goes to `./results/System_Shutdown_Validation/run-*`; the state stays in the
state dir, default `/var/lib/system_shutdown_validation`):

```
./run.sh --phase arm
./run.sh --phase trigger --shutdown-wait 120
# the board powers off; power it on again and log in
./run.sh --phase verify
```

A plain `./run.sh` does arm and trigger in one command, and after the next
boot resolves to verify.

`--dry-run 1` installs no capture unit, powers nothing off and leaves no
armed state: `./run.sh --dry-run 1` arms and prints the trigger command, then
removes the state. A state armed by `--phase arm --dry-run 1` is removed by the
next trigger, which then does nothing, so a later plain `./run.sh` never
powers the board off from it. Without root and without `--state-dir`, a dry
run keeps its state under `./results/System_Shutdown_Validation/dry-run-state`.

Options (YAML param in brackets): `--phase` auto|arm|trigger|verify [PHASE],
`--state-dir` [STATE_DIR] default
`/var/lib/system_shutdown_validation`, `--shutdown-wait` seconds [SHUTDOWN_WAIT]
default 120 and at least 30, `--dry-run 0|1`. `--prev-log` (a console log of
the previous boot), `--cur-log`, `--pstore-dir`, `--mounts-file` and
`--unit-dir` judge logs collected elsewhere. A bad option publishes FAIL.

## LAVA

`System_Shutdown_Validation.yaml` declares `testkit: reboot: mode: power-cycle`
with `PHASE` and `STATE_DIR` params. Its steps run the selected phase, publish
`System_Shutdown_Validation.res`, then run the trigger as the last step; the
trigger publishes `System_Shutdown_Trigger.res` only when the power-off did not
happen. This repository's PR CI builds the whole sequence in one isolated job:
the arm action's timeout is the selection's `minutes` (pass 5, the default is
20), and `testkit.reboot.minutes` (5) is the verify action's timeout.

Any other job that runs this definition (meta-qcom lava-test-plans, qcom-next)
needs, in one job on the same board:

1. a test action with `PHASE: arm` as the last action of its boot, with a short
   timeout (5 minutes is enough) and `skip: true`: the board powers off, so the
   test shell never reports the end of its run;
2. a boot action with `reset: true` that powers the board on and logs in again;
3. a test action with `PHASE: verify`, which publishes the verdict.

Pass the same `STATE_DIR` to both test actions, or leave it unset in both to
use the default. The `System_Shutdown_Validation` result of the verify action
decides the verdict; the arm result only says the state was written.

## Verdict

* new boot_id required; an unchanged boot_id after a trigger is FAIL, and so
  is a state armed by another suite (another mode in the same state dir). A
  state still armed on a new boot is FAIL (the board was reset before the
  trigger ran), and so is a trigger that stopped because the capture unit was
  not active.
* a trigger that saw the board still running after `--shutdown-wait` is FAIL
  in the verify phase too, after the board was reset by other means.
* the capture must exist and be complete (systemd stopped every
  normal service and journalctl exited 0), the pending jobs or the logs must
  show `poweroff.target` (a reboot or halt target is FAIL), and no failed or
  timed-out stop job may follow the trigger in the capture, the journal or the
  console record. "A stop job is running" is a warning only. The time from the
  trigger to the capture is printed. Failed unmounts are judged only from a
  console record.
* `reboot: Power down` is required in a selected console record. The kernel
  prints it after journald has stopped, so the journal and the capture cannot
  hold it.
* current boot: no ext4 journal recovery, orphan cleanup or "not cleanly
  unmounted". This is FAIL, also on a filesystem the
  suite does not own.
* a PASS names every check that could not be proven, for example
  `not proven: kernel power-down (no console record); unmounts and units that
  stop after the capture point (no console record)`.

The state and the capture are copied into the evidence directory and removed
on every verify outcome, so the next run starts clean.

## SKIP and FAIL without a power-off

SKIP only when the user rules the power-off out:

* not root;
* a state from a dry run (the state is removed, arm again).

FAIL, because no power-off can be checked:

* the state dir is on tmpfs/ramfs and would not survive the power-off;
* no state to verify, or armed but never triggered on this boot (arm and
  trigger again).

Without a capture unit (systemd is not PID 1), a journal or a console record
of the previous boot, the checks those sources would prove are reported as
not proven in the PASS line; they are not a SKIP.

## Image applicability

Traced at meta-qcom 57fe715f and meta-qcom-distro 6e214da. Every image runs
the linux-qcom 6.18 kernel (`recipes-kernel/linux/linux-qcom_6.18.bb`, SRCREV
76cf458b). It is configured from `defconfig`, `kernel/configs/hardening.config`,
`arch/arm64/configs/prune.config` and `arch/arm64/configs/qcom.config`. Two
builds add fragments:

- debug (`ci/debug.yml`, `DEBUG_BUILD = "1"`): `kernel/configs/debug.config`
  and `arch/arm64/configs/qcom_debug.config`;
- RT (`linux-qcom-rt_6.18.bb`): `arch/arm64/configs/rt.config`.

The base image is `qcom-multimedia-image`. The overlay image is
`qcom-multimedia-proprietary-image`, which does `require
qcom-multimedia-image.bb`, so userspace is the same on both. The distro sets
`INIT_MANAGER = "systemd"` in `conf/distro/include/qcom-base.inc`.

| Image | Verdict | Packaging |
|---|---|---|
| base | runs | `systemctl`, `journalctl` and `poweroff` from systemd (`INIT_MANAGER = "systemd"`, `qcom-base.inc`); the evidence unit is installed under `/etc/systemd/system` at run time; `CONFIG_EXT4_FS=y` (`defconfig`) for the state directory's journal replay check |
| overlay | runs | as base |
| debug | runs | as base |
| RT | runs | as base |
