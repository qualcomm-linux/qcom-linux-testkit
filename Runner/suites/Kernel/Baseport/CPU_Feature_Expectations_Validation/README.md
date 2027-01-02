# CPU feature expectations validation

Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
SPDX-License-Identifier: BSD-3-Clause

Decodes the AArch64 ID registers into Arm `FEAT_*` names
(`cpu_idregs_feature_table` in `Runner/utils/lib_cpu_idregs.sh`, fields from the
Arm ARM as `arch/arm64/tools/sysreg` encodes them). Two views are read: MRS from
EL0 (user-visible fields only) and, when `/dev/kvm` is usable, KVM_GET_ONE_REG of
a fresh vCPU (hidden fields too, minus what KVM keeps from guests), with
ID_AA64MMFR2_EL1.NV probed through KVM. A feature is `present` when a view shows
it, `absent` when every view that can show its fields shows none, `unknown`
otherwise. Checks:

- every capability the kernel logged as `CPU features: detected: ...` (mapped in
  `cpu_idregs_cpucap_table`) does not decode as absent. Per-CPU capabilities
  (hardware dirty bit management, AMU) are not mapped, and a line logged
  `on CPU<list>` is not judged: the system-wide field reads the lowest value;
- with KVM, a vCPU with `KVM_ARM_VCPU_HAS_EL2` can be created exactly when KVM
  offers `KVM_CAP_ARM_EL2`;
- every FEAT in `--expected` (YAML `EXPECTED`) is present, so a feature the
  silicon has but the firmware hides FAILs; none in `--absent` (YAML `ABSENT`)
  is present. Both lists are empty by default; set them per board in the job
  from the SoC documentation. Unknown names FAIL. A requested feature no view can
  show (a hidden field on an EL1 boot without KVM) SKIPs unless something failed.
  With the "SSBS not fully self-synchronizing" erratum or ARM erratum 2658417
  the kernel hides SSBS or BF16 from EL0, so without KVM those features are not
  judged by either check (`cpu_idregs_erratum_hidden`).

```sh
cd Runner/suites/Kernel/Baseport/CPU_Feature_Expectations_Validation
./run.sh [--expected "FEAT_LSE FEAT_PAuth"] [--absent "FEAT_SME"] [--binary PATH] [--binary-dir DIR] [--timeout S]
cat CPU_Feature_Expectations_Validation.res
```

## idregs-arm64

No image ships `idregs-arm64` (meta-qcom, meta-qcom-distro, Debian, Ubuntu and
CentOS have no package for it). The operator builds it as a static ARM64
binary. The runner takes, in this order:

1. `--binary PATH` (YAML `BINARY`),
2. an installed `idregs-arm64` on `PATH`,
3. `--binary-dir DIR/idregs-arm64` (YAML `APP_FALLBACK_DIR`), the copy LAVA PR
   validation stages in `/home/testkit-media/tools/Kernel`. The staged file has
   no execute bit; the runner adds it when it runs as root.

Without any of them the suite SKIPs and names these options. The tool's output
starts with `idregs 1`; any other format FAILs instead of being guessed.

Every check prints its values and the raw tool lines to the console; evidence is
also kept under `results/CPU_Feature_Expectations_Validation/run-*` in the invocation directory. Results:
`CPU_Feature_Expectations_Validation.res` beside `run.sh`. The suite only reads registers and runs
instructions in child processes; it changes no system state.

## Image applicability

| Image | Result |
|---|---|
| Yocto base and overlay | runs with the staged or explicit tool |
| Debian, Ubuntu, CentOS | runs with an explicit or installed tool, no package exists |
