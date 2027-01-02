# FastRPC_PD_Session_Control_Lifecycle_Validation

Session lifecycle: CYCLES cycles of opening and closing a FastRPC session on every runnable
domain and PD with the image `fastrpc_test`. Odd cycles run the targets in discovery order, even
cycles in reverse, so signed and unsigned sessions follow each other both ways. One warm-up
cycle (not counted) takes the baseline.

Build requirement: Config 2/overlay (DSP firmware, `fastrpc_test` and the FastRPC runtime). Level: functional.

## Verdict

PASS: every run succeeds with a clean kernel log and a running DSP, and after each cycle no
`fastrpc_test` client still holds a `/dev/fastrpc*` descriptor and the number of `fastrpc_test`
processes does not exceed the post-warm-up baseline. Every holder of a `/dev/fastrpc*` descriptor is
printed with its pid and comm; holders the suite did not start (the `*rpcd` daemons, or a `fastrpc_test` already running before the warm-up) are not counted. FAIL names the cycle. The BUDGET guard stops new cycles and still publishes the
verdict of the cycles that ran; a BUDGET too small for one counted cycle is a FAIL naming --budget.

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
| `CYCLES` | `--cycles` | `6` | Open/close cycles per domain and PD |
| `BUDGET` | `--budget` | `600` | Run-time budget (s), no new cycle starts past it |

## Standalone usage

Copy the `Runner` tree to the target, then as root:

```sh
cd Runner/suites/Multimedia/FastRPC_PD_Session_Control_Lifecycle_Validation
./run.sh
./run.sh --domain-name cdsp --pd-mode unsigned-only
```

The result is written to `FastRPC_PD_Session_Control_Lifecycle_Validation.res` next to `run.sh` (`FastRPC_PD_Session_Control_Lifecycle_Validation PASS|FAIL|SKIP`), evidence to `results/FastRPC_PD_Session_Control_Lifecycle_Validation/run-*` below the current directory.
`TIMEOUT` and `PD_MODE` are also read from the environment when the option is absent, with the same defaults as the LAVA job; this suite runs only the image `fastrpc_test`.
No LAVA service or network is needed. The shared `--payload-*` and `--group-flag` options are accepted but not used by this suite.

## Notes

- Only the image `fastrpc_test` (`-d <domain> -U <pd> -t linux`) is used.
- Kernel evidence is the fault-block split of `kernel_fault_report` over the step window, attributed to FastRPC and remoteproc symbols only, plus crash/recovery messages of the domain remoteproc.

Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
SPDX-License-Identifier: BSD-3-Clause
