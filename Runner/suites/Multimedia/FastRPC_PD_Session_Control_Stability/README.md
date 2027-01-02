# FastRPC_PD_Session_Control_Stability

Bounded repetition (ITERATIONS, or DURATION seconds) of FastRPC session workloads on every runnable domain and
PD. With the payload, each iteration rotates through STAB_GROUPS, else the image `fastrpc_test` runs. After each
iteration the suite records `/dev/fastrpc*` descriptors, leftover clients, task count, MemAvailable and kernel memory
(`system_resource_snapshot`).

Build requirement: Config 2/overlay (DSP firmware, `fastrpc_test` and the FastRPC runtime). Level: stability.

## Verdict

PASS: no run fails in any iteration, every target has at least one passing run, the kernel log is clean, the DSPs
keep running, no `fastrpc_test` client still holds a `/dev/fastrpc*` descriptor after an iteration (other holders such
as the `*rpcd` daemons or a `fastrpc_test` already running before the first iteration are printed and not counted) and the client count never exceeds the one after iteration 1. The first failing iteration is named. Kernel memory growth is logged and
judged with `system_resource_trend_growth` only when MAX_KERNEL_GROWTH_KB is set (no ceiling is invented). BUDGET stops new
iterations and still publishes the verdict; a BUDGET too small for one iteration is a FAIL naming --budget.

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
| `ITERATIONS` | `--iterations` | `5` | Iterations |
| `DURATION` | `--duration` | `0` | Run for this many seconds instead of ITERATIONS, 0 = off |
| `BUDGET` | `--budget` | `600` | Run-time budget (s) |
| `STAB_GROUPS` | `--groups` | `remote_session_control mcdm dl version` | Payload groups rotated per iteration |
| `MAX_KERNEL_GROWTH_KB` | `--max-kernel-growth-kb` | `unset` | Optional ceiling of steady kernel memory growth (kB); logged only when empty |

## Standalone usage

Copy the `Runner` tree to the target, then as root:

```sh
cd Runner/suites/Multimedia/FastRPC_PD_Session_Control_Stability
./run.sh --payload-bin /opt/fastrpc/fastrpc_test --payload-skel-dir /opt/fastrpc/skel
./run.sh --domain-name cdsp --pd-mode unsigned-only
```

The result is written to `FastRPC_PD_Session_Control_Stability.res` next to `run.sh` (`FastRPC_PD_Session_Control_Stability PASS|FAIL|SKIP`), evidence to `results/FastRPC_PD_Session_Control_Stability/run-*` below the current directory.
The environment variables of the table (`FASTRPC_TEST_BIN`, `FASTRPC_TEST_SKEL_DIR`, `FASTRPC_TEST_URL`, `FASTRPC_TEST_GROUP_FLAG`, `TIMEOUT`, `PD_MODE`) are read when the option is absent, with the same defaults as the LAVA job.
No LAVA service or network is needed unless `--payload-url` is used.

## Notes

- The payload is the Qualcomm FastRPC test binary with the PD/session groups, selected by `--group-flag` (default `-g`) with `-d <domain> -U <pd> -t linux`; the interface is verified against the binary help before any group runs.
- Kernel evidence is the fault-block split of `kernel_fault_report` over the step window, attributed to FastRPC and remoteproc symbols only, plus crash/recovery messages of the domain remoteproc.

Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
SPDX-License-Identifier: BSD-3-Clause
