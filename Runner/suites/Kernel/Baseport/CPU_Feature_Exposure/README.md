# CPU_Feature_Exposure

Per-CPU EL0/KVM feature exposure, PAC key and guest controls, and vector consistency.

Uses runtime discovery on Yocto, Debian, Ubuntu and CentOS. Without an image `idregs-arm64`, the bundled python3 client validates the EL0 view. Yocto uses the image-provided tools. On Debian, Ubuntu and CentOS a missing required command is installed through the shared package provider (`Runner/config/pkg_command_map.conf`); a command that is still missing produces SKIP.

| Option | Default |
|---|---|
| `--timeout` | `60` |
| `--idregs` | `auto` |
| `--feature-table` | `` |
| `--expect` | `` |

Direct runs use the CLI options below. Yocto YAML exposes each option as a named parameter. Optional parameters default to `null` and are omitted, preserving runtime discovery and runner defaults.

Run from this suite directory:

```sh
./run.sh
./run.sh --idregs bundled
./run.sh --idregs /usr/bin/idregs-arm64 --feature-table /usr/share/cpu-features/features.txt
./run.sh --expect present:FEAT_SVE,absent:FEAT_SME --feature-table /usr/share/cpu-features/features.txt
```

Requires Arm64. `--idregs auto` uses an image-installed `idregs-arm64` with
the Open Boot Stack idregs v1 output contract (`pac` and `vec` modes) when one
is on `PATH`, and otherwise the bundled `Runner/utils/arm64_hardening_client.py`
through `python3` with `ctypes`; `--idregs bundled` forces the bundled client
and `--idregs <command>` requires that helper (FAIL when it is not installed).
No target-side compilation is performed.

The bundled client maps small AArch64 routines executable and reads the ID
registers that the kernel emulates for EL0
(`Documentation/arch/arm64/cpu-feature-registers.rst`) with `MRS`, pinned to
every online CPU in the task's affinity mask. Each check is printed with its
raw evidence (`el0`, `ident`, `sysfs`, `field`, `vec`, `pac-absent`, `kvm`
lines in `idregs.log`) and recorded separately:

- `emulation`: `MRS` of `MIDR_EL1`, `MPIDR_EL1`, `REVIDR_EL1` and the
  `ID_AA64{PFR0,PFR1,ZFR0,SMFR0,DFR0,ISAR0,ISAR1,ISAR2,MMFR0,MMFR1,MMFR2}_EL1`
  registers succeeds on every CPU. A missing `cpuid` HWCAP is a SKIP.
- The sanitised `ID_AA64*` view is complete and identical on every CPU.
- `identification`: the emulated `MIDR_EL1` pinned to each CPU matches that
  CPU's `/proc/cpuinfo` implementer, variant, part and revision and, when
  exported, `/sys/devices/system/cpu/cpu*/regs/identification/midr_el1`;
  `revidr_el1` is readable hexadecimal; `MPIDR_EL1` and `REVIDR_EL1` read the
  kernel's emulated `0x80000000` and `0`.
- `hwcap-fields`: 41 `AT_HWCAP`/`AT_HWCAP2` bits (AES, PMULL, SHA1/2/3/512,
  CRC32, ATOMICS, FP/ASIMD and their half-precision forms, RDM, DP, FHM, SM3/4,
  JSCVT, FCMA, LRCPC/ILRCPC, DCPOP/DCPODP, FLAGM/FLAGM2, FRINT, SB, BF16, DGH,
  I8MM, RNG, BTI, SSBS, DIT, USCAT, ECV, AFP, SVE, SME, PACA, PACG) equal the
  kernel rule "field at least the minimum" of `arm64_elf_hwcaps[]` on the
  emulated register fields, and `/proc/cpuinfo` Features lists each set bit on
  every CPU and no cleared one.
- `masked-fields`: hypervisor and system fields the kernel hides from EL0
  (`ISAR0.TLB`, `MMFR0.FGT/EXS`, `MMFR2.FWB/IDS/NV`) read as 0.
- `vector-sve` and `vector-sme`: with the HWCAP, `RDVL`/`RDSVL` on every CPU
  returns the `PR_SVE_GET_VL`/`PR_SME_GET_VL` length; without it, the
  instruction raises SIGILL on every CPU.
- PAC: with `paca`, the existing `pac-worker` signs and authenticates on every
  CPU, checks fork inheritance, `PR_PAC_RESET_KEYS` and that a forged pointer
  and a corrupted return address trap; without `paca`, `pac-absent` requires
  `PACIA` to trap or leave the pointer unchanged on every CPU.
- `kvm`: with `/dev/kvm`, a VM with one default vCPU is created and its
  `ID_AA64*` registers are read with `KVM_GET_ONE_REG`. No HWCAP-mapped guest
  field may exceed the host EL0 field. BF16, SSBS, SVE, SME and BTI are not
  compared: errata workarounds clear the BF16 and SSBS user view only
  (`user_feature_fixup()`), and the host shows SVE, SME and BTI only when its
  kernel is built with them (`FTR_VISIBLE_IF_IS_ENABLED`), while a guest can
  still see the CPU's fields. Without `/dev/kvm`, for example on a
  hypervisor-managed boot, or when `/dev/kvm` is not read-write for the user,
  this check is a SKIP.

The installed `idregs-arm64` path keeps its original assertions, including the
KVM guest PAC positive and negative controls that need a guest payload. The
suite-local `cpu_feature_decode.awk` decodes an optional nine-column
`features.txt` table, from `--feature-table`, next to the helper or under
`/usr/share/cpu-features`, against either path's `el0`/`kvm` lines for
`--expect`. Expectations come from the build/job, not a SoC table. KVM masking
can differ legitimately from EL0. Mixed address/generic PAC capabilities skip
the all-key helper check. The kernel log window starts at a kmsg mark written
by this suite and is judged with the shared hardening_scan_kernel_faults: fault
blocks naming the trap, signal, pointer authentication or CPU feature code,
unhandled user exceptions of python3 tasks and CPU capability conflicts FAIL.
Faults of other drivers are logged as warnings only. Existing
arm64 selftest coverage remains in `Kernel_Selftests`.

The separate [CPU_Feature_Reporting](../CPU_Feature_Reporting/README.md)
suite checks `/proc/cpuinfo` consistency, requested kernel-reported flags and
affinity, which need no python3. Plans run the two suites side by side.

PASS requires executed functional evidence. Missing optional utilities, hardware or assets produce an actionable SKIP. Malformed options, failed applicable operations, missing completion evidence, mismatched results or failed state restoration produce FAIL. Logs and temporary files are under `./results/CPU_Feature_Exposure/run-*`, each invocation starts fresh. The shared result file is `./CPU_Feature_Exposure.res`. The kernel window is retained as `kernel.log`, with `kernel-faults.log` and `kernel-other.log`.

Reference: [Open Boot Stack scripts](https://github.com/EmbeddedAndroid/test-definitions/tree/ddad80e29f576d8ae95bbea6b209c3c3449bbd87/automated/linux). Source analysis is not DUT validation. State-changing tests require isolated hardware with no competing lifecycle/policy manager.


Yocto parameters:

| Parameter | Default | CLI option |
| --- | --- | --- |
| `TIMEOUT` | `60` | `--timeout` |
| `IDREGS` | `null` (`auto`) | `--idregs` |
| `FEATURE_TABLE` | `null` | `--feature-table` |
| `EXPECT` | `null` | `--expect` |

Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
SPDX-License-Identifier: BSD-3-Clause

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
| base | runs | no image packages `idregs-arm64` (not in meta-qcom or meta-qcom-distro), so the bundled client runs on `python3` (pulled in by `gstreamer1.0-python` and `python3-dbus` in `packagegroup-qcom-test-pkgs`) |
| overlay | runs | as base |
| debug | runs | as base |
| RT | runs | as base |
