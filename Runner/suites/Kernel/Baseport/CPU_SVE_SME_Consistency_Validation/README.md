# CPU SVE and SME consistency validation

Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
SPDX-License-Identifier: BSD-3-Clause

Checks SVE, SVE2, SME and SME2 by use (`idregs-arm64 el0` and `vec`). For each,
the EL0 ID view, the AT_HWCAP bits and the `/proc/cpuinfo` hwcap must agree. For
SVE and SME, RDVL and RDSVL must run on every online CPU exactly when the feature
is present (a fault means a CPTR_EL3, CPTR_EL2 or CPACR_EL1 trap; a run without
the feature means Linux is not told about it), report one vector length on all
CPUs, and `PR_SVE_GET_VL`/`PR_SME_GET_VL` must return that length and
`/proc/sys/abi/{sve,sme}_default_vector_length` must exist. When absent, the
prctl calls must fail. Boards without SVE or SME PASS on consistent absence.

```sh
cd Runner/suites/Kernel/Baseport/CPU_SVE_SME_Consistency_Validation
./run.sh [--binary PATH] [--binary-dir DIR] [--timeout S]
cat CPU_SVE_SME_Consistency_Validation.res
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
also kept under `results/CPU_SVE_SME_Consistency_Validation/run-*` in the invocation directory. Results:
`CPU_SVE_SME_Consistency_Validation.res` beside `run.sh`. The suite only reads registers and runs
instructions in child processes; it changes no system state.

## Image applicability

| Image | Result |
|---|---|
| Yocto base and overlay | runs with the staged or explicit tool |
| Debian, Ubuntu, CentOS | runs with an explicit or installed tool, no package exists |
