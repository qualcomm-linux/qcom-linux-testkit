# Module_Signature_Concurrency

Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
SPDX-License-Identifier: BSD-3-Clause

Level: Concurrency. Build: image base (no overlay or debug config needed). Requires root, python3 and an installed, unloaded, dependency-free module under /lib/modules/$(uname -r).

## Standalone usage

```sh
cd Runner/suites/Kernel/Concurrency/Module_Signature_Concurrency
./run.sh --workers N
cat Module_Signature_Concurrency.res
```

The YAML parameters map one to one to the options below, with the same defaults. No LAVA, network or controller is needed.

## Parameters

- `--workers` (`WORKERS`), default `auto/none`
- `--rounds` (`ROUNDS`), default `5`
- `--load-cpus` (`LOAD_CPUS`), default `auto/none`
- `--allow-taint` (`ALLOW_TAINT`), default `0` (an accepted unsigned load taints the kernel with E and would fail the Enforcement suite's bit 13 pre-check if that ran later in the same boot; set 1 to include the unsigned and tampered loads, which may load with enforcement off)
- `--require-sig-support` (`REQUIRE_SIG_SUPPORT`), default `1` (FAIL when the kernel does not verify module signatures, CONFIG_MODULE_SIG=n; `0` SKIPs then). Unlike `--require-enforcement` of Module_Signature_Enforcement_Validation it does not require sig_enforce: a verifying but unenforced kernel runs the enforcement-off verdicts here, and the Enforcement suite owns the enforcement verdict.

## Behaviour

One Python process starts N threads behind a barrier so the finit_module calls overlap, each loading a different variant of the same module: `marker-only` (no real signature, rejected with EBADMSG by the signature parser under any policy; listed first, so every round runs it), `strip` and `garbage`, plus `tamper` and `badlen` when the candidate is signed; `strip` and `tamper` only when enforcement is on or `--allow-taint 1`. A variant that may load and loses the race to another load of the same module name may get EEXIST or EBUSY instead. Every thread must get its variant's verdict; no module may remain, taint must be unchanged when all were rejected, and the kernel log must be clean. Rounds run idle and under busy-loop CPU load. With enforcement off a final round races N loads of the same unsigned copy. The kernel treats overlapping loads of one file as idempotent (`idempotent_init_module()` in kernel/module/main.c): callers that wait on the first load get its result (0), and a caller arriving after it completed gets EEXIST or EBUSY. Every worker must report one of these, at least one must load, and /proc/modules must list exactly one instance (taints the kernel, see `--allow-taint`). N is bounded by nproc (max 8 by default). A kernel without module signature support verifies nothing: the suite FAILs under the default `--require-sig-support 1` and SKIPs with `0`. SKIP: not root, no python3, no candidate module.
