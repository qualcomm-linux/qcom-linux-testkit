# Module_Signature_Enforcement_Validation

Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
SPDX-License-Identifier: BSD-3-Clause

Level: Functional (L0 and functional, 5 load variants plus config, taint and signature-sample checks). Build: image base (no overlay or debug config needed). Requires root, python3 and an installed, unloaded, dependency-free module under /lib/modules/$(uname -r).

## Standalone usage

```sh
cd Runner/suites/Kernel/Baseport/Module_Signature_Enforcement_Validation
./run.sh --require-enforcement 0
cat Module_Signature_Enforcement_Validation.res
```

The YAML parameters map one to one to the options below, with the same defaults. No LAVA, network or controller is needed.

## Parameters

- `--require-enforcement` (`REQUIRE_ENFORCEMENT`), default `0`
- `--allow-taint` (`ALLOW_TAINT`), default `1`
- `--sample` (`SAMPLE`), default `20`

## Behaviour

Functional cases: CONFIG_MODULE_SIG, sig_enforce presence, CONFIG_MODULE_SIG_FORCE vs enforcement, enforcement requirement, taint bit 13, E taint in /sys/module/*/taint, installed-module signature sample (when CONFIG_MODULE_SIG_ALL=y), then five variants of one unused module: `badlen` and `marker-only` (always EBADMSG), `tamper` (EKEYREJECTED, or ENOKEY when enforced), `garbage` (EKEYREJECTED/ENOKEY when enforced, ENOEXEC otherwise) and `strip` (rejected with EKEYREJECTED/ENOKEY (EPERM under lockdown) when enforced; loaded with E taint on module and bit 13 when not enforced, then unloaded). A rejected load must leave no module and no taint change; no Oops/BUG/WARNING may appear in the kernel log.

Enforcement is `sig_enforce=Y`, `module.sig_enforce` on the command line or lockdown integrity/confidentiality.

FAIL: unsigned module accepted under enforcement, taint E present, wrong errno, config inconsistent, signed modules required but absent. SKIP: not root, no python3, no loadable unused module, kernel without CONFIG_MODULES.

When enforcement is off and `--allow-taint 1`, the unsigned load taints the kernel with E until reboot; only library, crypto, filesystem and network modules are used for that case. Use `--allow-taint 0` to avoid it. A kernel without module signature support (CONFIG_MODULE_SIG=n, no sig_enforce parameter) skips the trailer-dependent variants and loads the unsigned module without asserting the E taint, because the kernel only sets TAINT_UNSIGNED_MODULE from the CONFIG_MODULE_SIG check.
