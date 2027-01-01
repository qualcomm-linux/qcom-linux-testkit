# Module_Signature_Enforcement_Validation

Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
SPDX-License-Identifier: BSD-3-Clause

Level: Functional (L0 and functional, 5 load variants plus config, taint and signature-sample checks). Build: image base (no overlay or debug config needed). Requires root, python3 and an installed, unloaded, dependency-free module under /lib/modules/$(uname -r).

## Standalone usage

```sh
cd Runner/suites/Kernel/Baseport/Module_Signature_Enforcement_Validation
./run.sh --require-enforcement 1
cat Module_Signature_Enforcement_Validation.res
```

The YAML parameters map one to one to the options below, with the same defaults. No LAVA, network or controller is needed.

## Parameters

- `--require-enforcement` (`REQUIRE_ENFORCEMENT`), default `1` (unsigned modules must not load: FAIL when the kernel does not verify or enforce module signatures; `0` exercises an unenforced kernel against its own policy and SKIPs a kernel without signature support)
- `--allow-taint` (`ALLOW_TAINT`), default `1`
- `--sample` (`SAMPLE`), default `20`

## Behaviour

Functional cases: CONFIG_MODULE_SIG, sig_enforce presence, CONFIG_MODULE_SIG_FORCE vs enforcement, enforcement requirement, taint bit 13, E taint in /sys/module/*/taint, installed-module signature sample (when CONFIG_MODULE_SIG_ALL=y), then five variants of one unused module: `badlen` and `marker-only` (always EBADMSG), `tamper` (EKEYREJECTED, EPERM under lockdown), `garbage` (EKEYREJECTED when enforced, EPERM under lockdown, ENOEXEC otherwise) and `strip` (rejected with EKEYREJECTED when enforced, EPERM under lockdown; loaded with E taint on module and bit 13 when not enforced, then unloaded). A rejected load must leave no module and no taint change; no Oops/BUG/WARNING may appear in the kernel log.

Enforcement is `sig_enforce=Y`, `module.sig_enforce` on the command line or lockdown integrity/confidentiality.

FAIL: unsigned module accepted under enforcement, taint E present, wrong errno, config inconsistent, signed modules required but absent. FAIL also for a kernel without module signature support (CONFIG_MODULE_SIG=n and no sig_enforce) under the default `--require-enforcement 1`; SKIP: that kernel with `--require-enforcement 0`, not root, no python3, no loadable unused module (self-test and benchmark modules such as tcrypt, kunit and find_bit_benchmark are never picked when enforcement is off), no candidate module the helper can read (for example `.ko.zst` without zstd), kernel without CONFIG_MODULES.

When enforcement is off and `--allow-taint 1`, the unsigned load taints the kernel with E until reboot; only library, crypto, filesystem and network modules are used for that case. Use `--allow-taint 0` to avoid it; it skips the `strip` and `tamper` cases, which may load when enforcement is off. The taint lasts until reboot. When bit 13 is already set, the suite reads the kernel log line that names the module which set it: a module of the suites' own unsigned-load pool that is no longer loaded (an earlier `--allow-taint 1` run in the same boot) is logged as a warning, anything else FAILs with that line. A loaded module with the E taint always FAILs. A kernel without module signature support (CONFIG_MODULE_SIG=n, no sig_enforce parameter) does not ship the feature: the suite FAILs under the default `--require-enforcement 1` and SKIPs with `0`. The `tamper` variant with enforcement off also accepts a load with the E taint, the kernel result when the signing key is not in the trusted keyring (-ENOKEY is ignored without enforcement in module_sig_check).
