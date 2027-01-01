# Module_Signature_Stability

Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
SPDX-License-Identifier: BSD-3-Clause

Level: Stability. Build: image base (no overlay or debug config needed). Requires root, python3 and an installed, unloaded, dependency-free module under /lib/modules/$(uname -r).

## Standalone usage

```sh
cd Runner/suites/Kernel/Stress/Module_Signature_Stability
./run.sh --iterations 50
cat Module_Signature_Stability.res
```

The YAML parameters map one to one to the options below, with the same defaults. No LAVA, network or controller is needed.

## Parameters

- `--iterations` (`ITERATIONS`), default `50`
- `--duration` (`DURATION`), default `0`
- `--allow-taint` (`ALLOW_TAINT`), default `0` (an accepted unsigned load taints the kernel with E and would fail the Enforcement suite's bit 13 pre-check if that ran later in the same boot; set 1 to include the unsigned and tampered loads, which may load with enforcement off)
- `--slab-max-kb` (`SLAB_MAX_KB`), default `2048` (trend limit in kB over the run, not a measured per-board value)
- `--require-sig-support` (`REQUIRE_SIG_SUPPORT`), default `1` (FAIL when the kernel does not verify module signatures, CONFIG_MODULE_SIG=n; `0` SKIPs then). Unlike `--require-enforcement` of Module_Signature_Enforcement_Validation it does not require sig_enforce: a verifying but unenforced kernel runs the enforcement-off verdicts here, and the Enforcement suite owns the enforcement verdict.

## Behaviour

The variants cycled are `garbage` and `marker-only` (no real signature, rejected by the signature parser with EBADMSG under any policy), `badlen` when the candidate is signed, and, when enforcement is on or `--allow-taint 1`, `tamper` (signed candidate) and `strip`. Each iteration loads one variant in turn and asserts the verdict, then samples descriptors of the shell, the processes this suite started that are still running (descendants of its shell, judged against iteration 1 and listed with their command lines when they grow), the system-wide process count (logged only), /proc/modules lines, MemAvailable, SUnreclaim and the taint word, printing one table row per iteration. The first failing iteration is reported. The candidate must not be listed in /proc/modules after any iteration. Other modules loaded or removed by udev and driver probing during the run (the board may still be settling after boot) are not attributed to the suite: the changed names are logged and the baseline moves with them. Only bit 13 (E, unsigned module) of the taint word is judged: it may rise in an iteration whose unsigned load was accepted (enforcement off) and must not rise after a rejected load or clear. Kernel memory (MemTotal minus free, cache, anon, reclaimable and per-CPU lists) and SUnreclaim are judged on the trend over all iterations (`system_resource_trend_growth`): FAIL only when the median and the trimmed mean of the per-iteration growth both exceed `--slab-max-kb` over the run; MemAvailable is logged only. Every iteration log, the resource series and any attributed kernel fault block are printed to the console. Faults are attributed to the module load and signature path only; unrelated warnings are logged as a warning. Use `--duration` for a soak. kmemleak is not read (debug builds only). SKIP conditions as the concurrency suite.
