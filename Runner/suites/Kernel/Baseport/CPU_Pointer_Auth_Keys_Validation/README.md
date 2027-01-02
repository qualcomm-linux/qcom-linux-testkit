# CPU pointer authentication keys validation

Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
SPDX-License-Identifier: BSD-3-Clause

Uses pointer authentication from user space with all five keys
(`idregs-arm64 pac`). With FEAT_PAuth in the EL0 ID view, on every online CPU:

- APIA, APIB, APDA and APDB sign a pointer and authenticate it back, each key
  signs on at least one CPU, and APGA gives a nonzero PACGA;
- an authentication with a wrong modifier faults for every key (SIGILL with
  FEAT_FPAC, SIGSEGV on the poisoned pointer without);
- every CPU gives the same PAC for each key;
- `PR_PAC_RESET_KEYS` changes all five keys (the kernel writes the key registers
  at EL1, so EL3 must not trap them);
- the `paca` and `pacg` hwcaps are set, and generic authentication comes with
  address authentication.

Without FEAT_PAuth (Armv8.2 cores such as Cortex-A78 and A55) no hwcap may be set
and no CPU may sign. `PAuth_Concurrency_Validation` covers APIA and APGA under
concurrency and `Kernel_PAuth_Validation` the kernel's own return-address
signing; KVM guests are covered by `KVM_Guest_Pointer_Auth_Validation`.

```sh
cd Runner/suites/Kernel/Baseport/CPU_Pointer_Auth_Keys_Validation
./run.sh [--binary PATH] [--binary-dir DIR] [--timeout S]
cat CPU_Pointer_Auth_Keys_Validation.res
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
also kept under `results/CPU_Pointer_Auth_Keys_Validation/run-*` in the invocation directory. Results:
`CPU_Pointer_Auth_Keys_Validation.res` beside `run.sh`. The suite only reads registers and runs
instructions in child processes; it changes no system state.

## Image applicability

| Image | Result |
|---|---|
| Yocto base and overlay | runs with the staged or explicit tool |
| Debian, Ubuntu, CentOS | runs with an explicit or installed tool, no package exists |
