# FastRPC_PD_Session_Control_Run_Latency_KPI

KPI: wall time of one complete FastRPC test run (session open, tests, close) in milliseconds per runnable domain and PD,
measured with the 10 ms `/proc/uptime` clock. WARMUP runs are discarded, SAMPLES runs are reported as median, min and max
in `results/<suite>/run-*/kpi.tsv` and on the console. The workload is the payload group GROUP when provisioned and advertised,
else the image `fastrpc_test`, and is named in every line.

Build requirement: Config 2/overlay (DSP firmware, `fastrpc_test` and the FastRPC runtime). Level: kpi.

## Verdict

PASS: every run completed and passed (a failing run invalidates the measurement and FAILs). With MAX_MEDIAN_MS the median
must not exceed it. No goal is built in, derive one from several boards first.

## SKIP conditions

- a target whose every run reports each test not applicable (`[SKIP]`, `All tests were skipped`) gets a SKIP record and no PASS; the suite is a SKIP when no target has a passing run
- `fastrpc_test` or its runtime libraries missing
- no runnable domain/PD or not root

## Parameters

| YAML parameter | CLI option | Default | Meaning |
|---|---|---|---|
| `DOMAIN_NAME` | `--domain-name` | `unset` | Optional DSP domain name (adsp, cdsp, cdsp1, gdsp0 or gdsp1); empty = every runnable domain |
| `PD_MODE` | `--pd-mode` | `both` | both, signed-only or unsigned-only |
| `TIMEOUT` | `--timeout` | `120` | Bound of one test-binary run (s) |
| `BIN_DIR` | `--bin-dir` | `/usr/bin` | Directory of the image fastrpc_test |
| `FASTRPC_TEST_BIN` | `--payload-bin` | `unset` | Payload test binary with the PD/session groups |
| `FASTRPC_TEST_SKEL_DIR` | `--payload-skel-dir` | `unset` | DSP test skeletons of the payload |
| `FASTRPC_TEST_URL` | `--payload-url` | `unset` | Tarball with the payload, used when FASTRPC_TEST_BIN is empty |
| `FASTRPC_TEST_GROUP_FLAG` | `--group-flag` | `-g` | Payload option that selects a group |
| `SAMPLES` | `--samples` | `5` | Measured runs per target |
| `WARMUP` | `--warmup` | `1` | Discarded runs per target |
| `GROUP` | `--group` | `remote_session_control` | Payload group (image fastrpc_test when the payload is absent) |
| `MAX_MEDIAN_MS` | `--max-median-ms` | `unset` | Optional goal for the median run time (ms) |

## Standalone usage

Copy the `Runner` tree to the target, then as root:

```sh
cd Runner/suites/Multimedia/FastRPC_PD_Session_Control_Run_Latency_KPI
./run.sh --payload-bin /opt/fastrpc/fastrpc_test --payload-skel-dir /opt/fastrpc/skel
./run.sh --domain-name cdsp --pd-mode unsigned-only
```

The result is written to `FastRPC_PD_Session_Control_Run_Latency_KPI.res` next to `run.sh` (`FastRPC_PD_Session_Control_Run_Latency_KPI PASS|FAIL|SKIP`), evidence to `results/FastRPC_PD_Session_Control_Run_Latency_KPI/run-*` below the current directory.
The environment variables of the table (`FASTRPC_TEST_BIN`, `FASTRPC_TEST_SKEL_DIR`, `FASTRPC_TEST_URL`, `FASTRPC_TEST_GROUP_FLAG`, `TIMEOUT`, `PD_MODE`) are read when the option is absent, with the same defaults as the LAVA job.
No LAVA service or network is needed unless `--payload-url` is used.

## Notes

- The payload is the Qualcomm FastRPC test binary with the PD/session groups, selected by `--group-flag` (default `-g`) with `-d <domain> -U <pd> -t linux`; the interface is verified against the binary help before any group runs.
- Kernel evidence is the fault-block split of `kernel_fault_report` over the step window, attributed to FastRPC and remoteproc symbols only, plus crash/recovery messages of the domain remoteproc.

Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
SPDX-License-Identifier: BSD-3-Clause
