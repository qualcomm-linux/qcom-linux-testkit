# FastRPC_CPZ_KPI

Measures the migrate_to_cpz wall time (ms, process start to exit, so binary load and DSP session setup are included) after warm-up over several verified samples per domain x PD and reports min/median/max in `kpi_results.tsv`.

Build requirement: Config 2/overlay image only (FastRPC/DSP). Level: kpi.

## Payload

No image ships the CPZ test. The suite takes `migrate_to_cpz` from `--bin` (YAML
`CPZ_BIN`: the binary, or the directory holding it, pushed to the target), else from
`--app-dir` (YAML `APP_FALLBACK_DIR`: the top directory of the `fastrpc-cpz.tar.gz`
payload the CI controller staged). Nothing is downloaded on the target. Layout:

    migrate_to_cpz                            HLOS application (ARM64)
    libmigrate_to_cpz.so                      its FastRPC stub
    libmigrate_to_cpz_skel.so                 DSP skeleton, one architecture
    hexagon_v<NN>/libmigrate_to_cpz_skel.so   or one per Hexagon architecture

For each domain the skeleton directory is chosen from the Hexagon architecture the
DSP runs, read from the ELF header of the firmware its remoteproc loaded (else of its
FastRPC shell), never from the board name, and put first on `DSP_LIBRARY_PATH` and
`ADSP_LIBRARY_PATH` for that domain's runs; the binary directory goes on
`LD_LIBRARY_PATH`. `--skel-name` changes the skeleton file name.

## Parameters

| Option / YAML param | Default | Meaning |
|---|---|---|
| `--bin` / CPZ_BIN | null | migrate_to_cpz pushed to the target (binary or directory) |
| `--app-dir` / APP_FALLBACK_DIR | null | top directory of the CI-staged `fastrpc-cpz.tar.gz` |
| `--skel-name` / SKEL_NAME | libmigrate_to_cpz_skel.so | DSP skeleton the binary loads |
| `--args` / ARGS | `-d @DOMAIN@ -U @PD@` | argument template, word-split |
| `--success-regex` / SUCCESS_REGEX | success or `[PASS]` | success line, case-insensitive |
| `--domain-name` / DOMAIN_NAME | discover | adsp, cdsp, cdsp1, gdsp0, gdsp1 |
| `--pd-mode` / PD_MODE | both | signed-only, unsigned-only or both |
| `--timeout` / TIMEOUT | 120 | bound of one run (s) |
| `--warmup` / WARMUP | 1 | warm-up runs, not measured |
| `--samples` / SAMPLES | 5 | measured runs |
| `--max-median-ms` / MAX_MEDIAN_MS | 0 | median goal, 0 = report only |

## Verdicts

Each run must exit 0 with a success line and no `[FAIL]` line or non-zero failure
counter, the kernel log delta of the run (`kernel_log_mark` window) must hold no
FastRPC/remoteproc fault block and no crash or recovery of the selected DSP, and
its remoteproc must still be running.
PASS: every warm-up and sample passed and the median meets the goal (when set).
A sample that fails its checks invalidates the measurement (FAIL).
FAIL also: a timeout or signal, an unreadable kernel log, a given `--bin` that does
not exist, a payload without a skeleton for any runnable domain (or for the requested
one), an invalid option.

Before the runs the suite probes the running FastRPC driver for a CPZ migration
path: fastrpc driver symbols in `/proc/kallsyms` whose name holds `cpz` or
`migrat` (the probe result is printed as `[CPZ-PROBE]`). The qcom-next FastRPC
driver (`drivers/misc/fastrpc.c`) has none: its ioctl switch has no CPZ request,
only the secure device node and `FASTRPC_ATTR_SECUREMAP` mappings. When the probe
finds no such symbol, a run in which the DSP or kernel refused the migration is a
SKIP quoting the probe and that line. The refusal must be explicit: an
"unsupported" reply or 0x80000414, the QuRT CPZ migration codes 0x80000559 or
0x80000555, or a refused secure-heap allocation. Paths and words naming the tool
are ignored, so a banner or the payload directory is no evidence. Any other failed
run still FAILs: exit 126/127, a loader error, a usage or unknown-option reply (a
wrong `--args` template), a FastRPC open or skeleton load error, or a failure
without a refusal line; so do a hang, a signal, a kernel fault, a DSP crash or a
stopped remoteproc. When the probe finds the path, or cannot run (no readable
kallsyms), any run without success is a FAIL.

SKIP: not root; no payload given through `--bin` or `--app-dir`; no runnable domain
or PD; no CPZ path in the FastRPC driver (above). On qcom-next kernels this SKIP is
expected until the driver gains that path.

## Standalone usage

    cd Runner/suites/Multimedia/FastRPC_CPZ_KPI
    ./run.sh --bin /path/to/fastrpc-cpz [--domain-name cdsp] --samples 10

The result is written to `FastRPC_CPZ_KPI.res`; every command, the run output tail, the
selected skeleton directory and the DSP architecture source are printed to stdout,
the evidence is kept below `results/FastRPC_CPZ_KPI/` in the directory the suite
is started from.

Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
SPDX-License-Identifier: BSD-3-Clause
