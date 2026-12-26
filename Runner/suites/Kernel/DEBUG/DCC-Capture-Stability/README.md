Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
SPDX-License-Identifier: BSD-3-Clause

# DCC Capture Stability

Debug build validation. Repeats the DCC capture lifecycle `ITERATIONS` times
(default 20, max 1000) on one free link list: `config_reset`, program one
GCC GPLL0 mode word on AHB, enable, check `ready`, read SRAM, software
trigger, check that fill-pattern words were replaced, disable. Default lists
are disabled for the run and restored from a snapshot on exit.

After the loop it checks the runner shell's own descriptor growth
(`MAX_FD_GROWTH`, default 0; a sanity check only, not a driver signal), growth
of kmemleak reports mentioning dcc when `/sys/kernel/debug/kmemleak` exists,
SUnreclaim growth after the warm-up cycle (`MAX_SLAB_GROWTH_KB`, default 8192; MemAvailable is logged only, as a system-wide value it is not a leak gate), that debugfs and
`/dev/dcc_sram` remain, restore of the default lists and absence of kernel
errors. A per-iteration table is printed and saved in `results/`.

SKIP: no DCC interface, no free list, or no enabled qcom GCC node.
