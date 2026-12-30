# CPU ID register views validation

Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
SPDX-License-Identifier: BSD-3-Clause

Reads the AArch64 ID registers by MRS from EL0 on every online CPU and checks
them against each other and against the other kernel interfaces:

- every online CPU returns the same set of ID_AA64 registers, and each value is
  identical on all CPUs (the kernel emulates these reads with its sanitised
  system-wide value);
- MIDR_EL1 matches `/sys/devices/system/cpu/cpuN/regs/identification/midr_el1`,
  MPIDR_EL1 reads `0x80000000` and REVIDR_EL1 reads 0, as `emulate_id_reg` in
  `arch/arm64/kernel/cpufeature.c` emulates them;
- `/proc/cpuinfo` has one Features line, and its hwcaps are exactly those the
  EL0 ID fields imply (`arm64_elf_hwcaps` in cpufeature.c, names from
  `cpuinfo.c`). Each mismatch is printed as `reported-without-field` or
  `field-without-hwcap` with the register field and value.

```sh
cd Runner/suites/Kernel/Baseport/CPU_ID_Register_Views_Validation
./run.sh [--binary PATH] [--binary-dir DIR] [--timeout S]
cat CPU_ID_Register_Views_Validation.res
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
also kept under `results/CPU_ID_Register_Views_Validation/run-*` in the invocation directory. Results:
`CPU_ID_Register_Views_Validation.res` beside `run.sh`. The suite only reads registers and runs
instructions in child processes; it changes no system state.

## Image applicability

| Image | Result |
|---|---|
| Yocto base and overlay | runs with the staged or explicit tool |
| Debian, Ubuntu, CentOS | runs with an explicit or installed tool, no package exists |
