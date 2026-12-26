# Hexagon_SDK_Profiling_Validation

Functional validation of the Hexagon SDK profiling example (PR54670, PR54674).
Config 2/overlay build required (FastRPC/DSP). One variant per invocation, one
YAML per variant: `default`, `uncached`, `powerboost`, `ion_disable`, `check_mem`.

## Standalone usage

```
./run.sh --variant powerboost --sdk-dir /opt/hexagon-sdk-examples
```

Options map 1:1 to YAML params: `--variant VARIANT`, `--sdk-dir SDK_EXAMPLES_DIR`,
`--sdk-url SDK_EXAMPLES_URL` (tar fetched with `extract_tar_from_url`),
`--example EXAMPLE_NAME` (default `profiling`), `--skel SKEL_NAME`
(default `libprofiling_skel.so`), `--domain-name DOMAIN_NAME`,
`--pd-mode PD_MODE`, `--tolerance-pct TOLERANCE_PCT` (20), `--timeout TIMEOUT` (120).
Variant flags are overridable by env: `FLAG_UNCACHED`, `FLAG_POWERBOOST`,
`FLAG_ION_DISABLE`, `FLAG_CHECK_MEM`. The example is invoked as
`EXAMPLE -d <domain> -U <pd> [variant flag]`.

## Behaviour

The skel directory is added to `DSP_LIBRARY_PATH`. Domains and PDs come from
`lib_fastrpc.sh` discovery (healthcheck, else remoteproc plus `/dev/fastrpc-*`).
The report is parsed for per-call rows `<idx> <hlos_us> <dsp_us> <overhead_us>`
and, for `check_mem`, `leak` lines. PASS: every call completes with positive
timings; powerboost median round trip is not slower than default beyond
TOLERANCE_PCT; uncached is not faster than cached beyond it; check_mem reports
no leak; no FastRPC/DSP kernel fault appears during the run. Timings are logged
as `[KPI]` lines and in `results/<name>/*/kpi.tsv`.
FAIL: run failure or timeout, violated relation, explicit leak, fault. An unrecognised check_mem report SKIPs (format unconfirmed).

## SKIP reasons

Not root; `<dir>/<example> not found` or skel missing (SDK payload not in the
image yet); no runnable FastRPC domain; PD mode unsupported by the domain.

Payload assumptions: the example CLI flags (-d domain, -U pd, --uncached,
--powerboost, --disable_ion, --check_mem; override with FLAG_*) and the per-call
report rows '<idx> <hlos_us> <dsp_us> <overhead_us>' are not traced to an SDK
source (the SDK is not available to this lane). When the example rejects a flag
or prints no such rows the suite SKIPs naming this, never FAILs. A leak is
counted only for a non-zero count/size or an explicit "leak detected/found"
message; banners are ignored. Zero DSP time or overhead is accepted; the HLOS
round trip must be positive.

The payload is not shipped in any image yet: until an image or SDK_EXAMPLES_URL
provides it every suite SKIPs. Open gaps: payload image/recipe, and a
concurrency suite (several clients on one domain, cdsp and adsp together),
pending a verified payload.

Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
SPDX-License-Identifier: BSD-3-Clause
