# Force_Reboot_Validation

Destructive, two-phase check that an unclean `reboot -f` (no service stop, no
orderly unmount) brings the target back with a new boot, an undamaged
filesystem and a clean previous-boot log. Base image; run it on a fresh boot
(lemans-evk `fresh_boot`), never in a shared multi-suite job.

## What it proves

Arm phase (result `Force_Reboot_Validation_Arm`):
- records the boot id, a kernel log marker, the pstore backend and record list
  and a `--payload-kib` payload with its checksum, then `sync`. The marker is
  written to a journal that survives the reset: the persistent journal when
  `/var/log/journal` exists, otherwise a journal directory bound below
  `--state-dir` (shared `lib_reboot_cycle.sh` helpers, as in
  Warm_Reboot_Cycle_Validation);
- records the armed boot's filesystem error lines and root mount options;
- schedules `reboot -f` in a detached process (`--trigger background`), after
  the `.res` file is written (`foreground`, standalone only: a LAVA step that
  sends the result afterwards never runs), or leaves it to you (`none`).

Verify phase (result `Force_Reboot_Validation`), per cycle:
1. the boot id differs from the armed one (and from every earlier cycle) within
   `--boot-timeout` seconds, otherwise FAIL "no reboot";
2. the synced payload checksum is intact, the state directory is writable and
   root is not read-only (unless it was read-only in the armed boot too);
3. the new boot kernel log has no filesystem error (EXT4/F2FS/XFS/BTRFS/FAT
   error, read-only remount, buffer I/O error) that the armed boot did not
   log. Lines both boots logged (a kept ext4 error count, a device that fails
   at every boot) are printed, not counted. Journal replay and orphan cleanup
   lines are printed and accepted;
4. pstore holds no crash dump of the armed boot: no record holding the marker
   (also after systemd-pstore archived it under `/var/lib/systemd/pstore`) and
   no record in `/sys/fs/pstore` that was not there at the arm. A backend
   that keeps oops dumps and holds none counts as proof of no oops (for
   efi_pstore only when the UEFI variable probe shows writes survive a reset).
   Records headed Shutdown, Restart, Halt or Poweroff are restart dumps
   (`printk.always_kmsg_dump`), printed and not counted;
5. the armed boot's log after the marker, from the kept journal or else from a
   pstore console record holding the marker (ramoops), has no orderly stop
   sequence (`systemd-shutdown`, shutdown/reboot targets, SIGTERM to
   remaining processes) and no kernel oops or panic.

When no such log exists, step 5 cannot run. The cycle then passes on checks
1-4 and the warning names what stays unproven: "no orderly stop" and, unless
pstore proved it in step 4, "no kernel oops". The final PASS lists those
cycles and the reason. `--require-prev-log 1` makes a missing log a FAIL.

A failed check makes the verify FAIL. An arm that ends without scheduling
`reboot -f` (SKIP or FAIL) schedules an orderly fallback reboot, so the boot
step of the job completes. `--fallback-reboot 0` disables it; `--trigger none`
never reboots. `Force_Reboot_Stability` (Kernel/Stress) repeats the cycle and
`Force_Reboot_Boot_Time_KPI` (Kernel/KPI) times the boot after it, both with
the same per-cycle checks from `lib_reboot_cycle.sh` (`reboot_force_*`).

## Standalone usage

As root, on a target with persistent storage:

    ./run.sh --phase arm                     # board resets after 5 s
    ./run.sh --phase verify                  # after boot

`--phase auto` runs verify when a pending marker exists, else arm. Options:
`--state-dir` (default `/var/lib/<suite name>`, so the three suites never share a marker),
`--delay`, `--boot-timeout`, `--trigger background|foreground|none`,
`--require-prev-log 0|1`, `--payload-kib`, `--fallback-reboot 0|1`. The same names are the YAML params
(upper case, `-` as `_`) with the same defaults.

## LAVA usage

Job order for other workflows (meta-qcom lava-test-plans, qcom-next): test
action with `PHASE=arm`, a boot action that waits for the target to return
(do not reboot in the foreground inside the test action), then one test action
with `PHASE=verify`. Check 5 needs no persistent journal on the image:
arm keeps one below `--state-dir` for the reset.

## SKIP and FAIL without a cycle

SKIP only when the image or the user rules the test out:

- not root; no `reboot` command or image utility (awk grep sed cat head wc
  tr yes find sort).

FAIL, because no cycle could be checked:

- `--state-dir` is on tmpfs/ramfs or cannot be created (no persistent marker
  storage);
- verify without an armed cycle (arm did not run, did not schedule its
  reset or its state was lost).

A missing previous-boot log is not a SKIP (see step 5).

## Not covered

Panic, watchdog bite and ramdump flows, EDL/fastboot entry and power-off are
other suites. When neither the kept journal nor a pstore console record holds
the armed boot's log, the absence of an orderly stop is not proven, and the
result says so.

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
| base | runs | `reboot`, `systemctl` and `journalctl` from systemd (`INIT_MANAGER = "systemd"`, `qcom-base.inc`); `sha256sum` from `coreutils` (`packagegroup-qcom-test-pkgs`); `CONFIG_EXT4_FS=y` (`defconfig`) |
| overlay | runs | as base |
| debug | runs | as base |
| RT | runs | as base |
