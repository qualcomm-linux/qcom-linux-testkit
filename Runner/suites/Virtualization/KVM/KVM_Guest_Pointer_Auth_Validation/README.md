# KVM guest pointer authentication validation

Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
SPDX-License-Identifier: BSD-3-Clause

Runs a minimal guest at EL1 with the MMU off (`idregs-arm64 pac`). The guest
programs its own keys, signs the pointer 0x80000000 with APIA, APIB, APDA and
APDB, authenticates it back and with a wrong modifier, runs PACGA and reports
through MMIO stores.

- A vCPU created without the ptrauth features must take UNDEFs (ESR 0x2000000)
  and sign nothing, on any host.
- When KVM offers `KVM_CAP_ARM_PTRAUTH_ADDRESS` and `_GENERIC`, a vCPU with them
  must sign, authenticate back, reject the wrong modifier (or take an FPAC fault,
  EC 0x1c) and give a nonzero PACGA. A host with exactly one address
  algorithm and the generic authentication of the same algorithm (APA with
  GPA, API with GPI or APA3 with GPA3) whose KVM does not offer them FAILs
  (`kvm_has_full_ptr_auth` in `arch/arm64/kvm/arm.c`); any other combination
  gets no ptrauth vCPU by design.

`/dev/kvm` exists only when Linux boots at EL2 (the el2kvm DTB, see
`KVM_EL2_DTB`) with `CONFIG_KVM`. The host check is `kvm_check_host_ready`
(`lib_kvm.sh`): without KVM the suite SKIPs with that reason.

```sh
cd Runner/suites/Virtualization/KVM/KVM_Guest_Pointer_Auth_Validation
./run.sh [--binary PATH] [--binary-dir DIR] [--timeout S]
cat KVM_Guest_Pointer_Auth_Validation.res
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
also kept under `results/KVM_Guest_Pointer_Auth_Validation/run-*` in the invocation directory. Results:
`KVM_Guest_Pointer_Auth_Validation.res` beside `run.sh`. The suite only reads registers and runs
instructions in child processes; it changes no system state.

## Image applicability

| Image | Result |
|---|---|
| Yocto base and overlay | runs with the staged or explicit tool |
| Debian, Ubuntu, CentOS | runs with an explicit or installed tool, no package exists |
