# Force_Reboot_Stability

Stability level of the forced reboot check: `ITERATIONS` (default 3) cycles of
`reboot -f`, each verified with the same per-boot checks as
[Force_Reboot_Validation](../../Baseport/Force_Reboot_Validation/README.md) (new and unique
boot id, intact synced payload, writable root, no filesystem error, no new
pstore crash record, previous boot log without orderly stop or oops, or those
checks named as unproven when no previous-boot log was kept). The first
failing cycle stops the run with FAIL and names its number. Destructive, base
image, lemans-evk `fresh_boot` only.

The results are `Force_Reboot_Stability` (verify) and
`Force_Reboot_Stability_Arm` (arm). Each verify arms the next cycle until
`ITERATIONS` cycles were verified; the last verify publishes the final PASS.
A failed cycle stops the sequence with FAIL. When the job still has verify
steps left, an orderly fallback reboot is scheduled, and each later verify
FAILs naming the stopped cycle, since its own cycle was not run, and reboots
for the next one, so every boot step of the job completes. `--iterations`
must be at least 2: one cycle is Force_Reboot_Validation. The per-cycle
checks, SKIP and FAIL reasons and LAVA job order are those of the Validation
README; repeat the boot and verify actions `ITERATIONS` times.

## Standalone usage

    ./run.sh --phase arm                 # resets after 5 s
    ./run.sh --phase verify              # after boot, arms the next cycle
    ./run.sh --phase verify              # repeat until all cycles are verified

Options: `--iterations` (default 3, at least 2), `--state-dir`, `--delay`,
`--boot-timeout`, `--trigger`, `--require-prev-log`, `--payload-kib`,
`--fallback-reboot`.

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
