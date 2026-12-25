# Force_Reboot_Boot_Time_KPI

KPI level of the forced reboot check. Destructive, base image, lemans-evk
`fresh_boot` only. Workload: `ITERATIONS` (default 5) cycles of `reboot -f`
each checked like a
[Force_Reboot_Validation](../../Baseport/Force_Reboot_Validation/README.md)
cycle. After every reset the
verify phase reads systemd's `FinishTimestampMonotonic` (seconds since the
kernel started, a time-to-ready value). The last verify discards the first
`WARMUP` cycles (default 1) and prints the per-cycle table, then
median/min/max in seconds, saved as `kpi-samples.txt` and `kpi-summary.txt`
under `results/Force_Reboot_Boot_Time_KPI/`.

PASS: every cycle passes the functional checks and the measurement completed.
FAIL: a functional check fails, systemd does not report boot completion within
120 s, no sample is left after the warm-up (`ITERATIONS` must exceed `WARMUP`),
or the median exceeds the optional `--max-boot-seconds` goal. No goal is set by
default, because none was derived from measurements. SKIP reasons are those of
Force_Reboot_Validation, plus no `systemctl`, checked at arm before any reset.
`--iterations` not greater than `--warmup` FAILs before any reset. The value excludes bootloader and firmware time that
precedes the kernel.

## Standalone usage

    ./run.sh --phase arm --iterations 5 [--max-boot-seconds S] [--warmup 1]
    ./run.sh --phase verify              # after each boot, until the table prints

Options are those of the Validation runner plus `--iterations`,
`--max-boot-seconds` and `--warmup`; the YAML params have the same names in
upper case. Repeat the boot and verify actions `ITERATIONS` times in a LAVA
job.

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
