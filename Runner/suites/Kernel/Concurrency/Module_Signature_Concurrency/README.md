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
- `--allow-taint` (`ALLOW_TAINT`), default `1`

## Behaviour

One Python process starts N threads behind a barrier so the finit_module calls overlap, each loading a different variant of the same module. Every thread must get its variant's verdict; no module may remain, taint must be unchanged when all were rejected, and the kernel log must be clean. Rounds run idle and under busy-loop CPU load. With enforcement off a final round races N loads of the same unsigned copy: exactly one succeeds, the others get EEXIST or EBUSY (taints the kernel, see `--allow-taint`). N is bounded by nproc (max 8 by default). SKIP: not root, no python3, no CONFIG_MODULE_SIG, no candidate module.
