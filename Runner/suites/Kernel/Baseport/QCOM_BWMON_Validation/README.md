# Qualcomm BWMON validation

`QCOM_BWMON_Validation` validates enabled Qualcomm CPU and LLCC bandwidth
monitor nodes, their required `reg`, interrupt, interconnect, and OPP-table DT
resources, and binding to the upstream
`qcom-bwmon` driver.

When an image-provided workload is available, the suite runs a bounded memory
load using `stress-ng`, `stressapptest`, or `dd`. It samples the ICC summary and
checks for a BWMON interrupt-count increase. These runtime observations are
supplemental: no interrupt delta or vote increase is not a failure because the
device may already be at its current maximum OPP or may not cross a programmed
threshold during the sample window.

The workload must also report success itself. `stress-ng --vm --verify
--metrics-brief` must show no `fail:` line, no failed or untrustworthy
instance and nonzero bogo-ops for `vm`; `stressapptest` must end with
`Status: PASS`, no hardware incident and no miscompare. Otherwise the
workload subcheck FAILs with the tool's first reported failure, even when the
tool exited 0. A report that cannot be judged (no run summary, no `Status:`
line, or an unreadable log) also FAILs the workload subcheck, as "report
incomplete" with the reason.

## Configuration

```text
--load-seconds N
```

The equivalent LAVA environment variable is `LOAD_SECONDS`. The command-line
value takes precedence.

The test does not require exact bandwidth values, force an ICC vote, alter an
OPP table, or install a benchmark package. Missing optional workload and
debugfs support produce skipped subchecks. An absent BWMON node skips the
suite, while an applicable but unbound or malformed node fails it.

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
| base | runs | `CONFIG_QCOM_ICC_BWMON=m` (`defconfig`); `stress-ng` from `packagegroup-qcom-utilities-profile-utils`. No layer packages `stressapptest`, so the stress-ng memory load is used |
| overlay | runs | as base |
| debug | runs | as base |
| RT | runs | as base |
