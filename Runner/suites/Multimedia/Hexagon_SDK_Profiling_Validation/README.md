# Hexagon_SDK_Profiling_Validation

Functional validation of the Hexagon SDK profiling example (PR54670, PR54674).
Config 2/overlay build required (FastRPC/DSP). One variant per invocation, one
YAML per variant: `default`, `uncached`, `powerboost`, `ion_disable`, `check_mem`.

## Payload

No image ships the Hexagon SDK examples. The suite uses `--sdk-dir DIR` (YAML
`SDK_DIR`, an example tree you pushed to the target), else `--app-dir DIR` (YAML
`APP_FALLBACK_DIR`, the top directory of the `hexagon-sdk-examples.tar.gz` payload
the CI controller staged). Nothing is downloaded on the target. Layout:
`profiling/profiling`, `profiling/libprofiling.so` and `profiling/libprofiling_skel.so`,
or `profiling/hexagon_v<NN>/libprofiling_skel.so` per Hexagon architecture. The
directory matching the architecture each DSP runs (read from the ELF header of its
firmware, else of its FastRPC shell) is put first on `DSP_LIBRARY_PATH` and
`ADSP_LIBRARY_PATH`, and the example directory on `LD_LIBRARY_PATH`, for that
domain's runs only. No payload: SKIP naming both options. A given path without the
example, or a payload without a skeleton for any runnable domain: FAIL.

## Standalone usage

```
./run.sh --variant powerboost --sdk-dir /path/to/hexagon-sdk-examples
```

Options map 1:1 to YAML params: `--variant VARIANT`, `--sdk-dir SDK_DIR`,
`--app-dir APP_FALLBACK_DIR`,
`--example EXAMPLE_NAME` (default `profiling`), `--skel SKEL_NAME`
(default `libprofiling_skel.so`), `--domain-name DOMAIN_NAME`,
`--pd-mode PD_MODE`, `--tolerance-pct TOLERANCE_PCT` (20), `--timeout TIMEOUT` (120).
An empty DOMAIN_NAME runs every supported domain; `--help` prints the usage and exits 0.
The example is invoked as `EXAMPLE -d <domain> -U <pd> [variant flag]`, the
variant flags being `--uncached`, `--powerboost`, `--disable_ion` and `--check_mem`.

## Behaviour

The skeleton directory of each domain is added to `DSP_LIBRARY_PATH` (see Payload). Domains and PDs come from
`lib_fastrpc.sh` discovery (healthcheck, else remoteproc plus `/dev/fastrpc-*`).
The report is parsed for per-call rows `<idx> <hlos_us> <dsp_us> <overhead_us>`
and, for `check_mem`, `leak` lines. PASS: every call completes with positive
timings; powerboost median round trip is not slower than default beyond
TOLERANCE_PCT; uncached is not faster than cached beyond it; check_mem reports
no leak; the domain's kernel log window shows no FastRPC/remoteproc fault block
and no crash or recovery of that domain (`results/<name>/*/kfaults_<domain>/`). Timings are logged
as `[KPI]` lines and in `results/<name>/*/kpi.tsv`.
FAIL: run failure or timeout, violated relation, explicit leak, fault, an
unreadable kernel log, an option without a value, and a
provided example that does not follow the payload contract below (rejects a
flag, prints no per-call rows, or no leak/no-leak line for check_mem).

## SKIP reasons

Not root; no payload given through `--sdk-dir` or `--app-dir`; no runnable FastRPC domain; PD mode unsupported by the domain.

Payload contract for the profiling example: it accepts -d domain, -U pd,
--uncached, --powerboost, --disable_ion and --check_mem, and prints per-call
rows '<idx> <hlos_us> <dsp_us> <overhead_us>'. A provided example that does not
is a payload defect and FAILs with the decisive log line. A leak is
counted only for a non-zero count/size or an explicit "leak detected/found"
message; banners are ignored. Zero DSP time or overhead is accepted; the HLOS
round trip must be positive.

No image ships the payload: until the CI controller stages
`hexagon-sdk-examples.tar.gz` every suite SKIPs in CI. Open gap: a
concurrency suite (several clients on one domain, cdsp and adsp together),
pending a verified payload.

Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
SPDX-License-Identifier: BSD-3-Clause
