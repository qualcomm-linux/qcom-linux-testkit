# FastRPC_PD_Session_Control_Negative_Validation

Error and boundary paths of the FastRPC test client: invalid target (`-t`), invalid architecture
(`-a`), an unknown option, an invalid domain id (99), a domain id with no runnable target on
the board, and a caller `DSP_LIBRARY_PATH` prefix that points to an empty directory. Each case is bounded by TIMEOUT. A valid run
of every selected domain and PD follows to prove the session machinery is still usable.

Build requirement: Config 2/overlay (DSP firmware, `fastrpc_test` and the FastRPC runtime). Level: functional.

## Verdict

PASS: every case ends before TIMEOUT, not killed by a signal, the invalid-option cases exit
non-zero (`fastrpc_test.c` validates `-t`/`-a` and returns -1 for an unknown option), the invalid
and absent domain cases exit non-zero (the library cannot get the domain), no FastRPC or remoteproc
kernel fault is attributed, the DSP is still running and every recovery run passes.
`skel_path_empty_prefix` must fully pass: `fastrpc_test` appends its own test DSP directory to
`DSP_LIBRARY_PATH`, so an empty caller entry must not break skeleton lookup. An unreachable skeleton
is not covered here, because the image client always adds that fallback.

## SKIP conditions

- `fastrpc_test` missing from `--bin-dir`
- no runnable domain/PD or not root
- `absent_domain` is a SKIP record when every domain id 0-6 is runnable or has a `/dev/fastrpc-*` endpoint
- a target with no passing recovery run (and, for the first target, no passing `skel_path_empty_prefix` run) gets a SKIP record; the suite is a SKIP when no target passed

## Parameters

| YAML parameter | CLI option | Default | Meaning |
|---|---|---|---|
| `DOMAIN_NAME` | `--domain-name` | `unset` | Optional DSP domain name (adsp, cdsp, cdsp1, gdsp0 or gdsp1); empty = every runnable domain |
| `PD_MODE` | `--pd-mode` | `both` | both, signed-only or unsigned-only |
| `TIMEOUT` | `--timeout` | `120` | Bound of one test-binary run (s) |
| `BIN_DIR` | `--bin-dir` | `/usr/bin` | Directory of the image fastrpc_test |

## Standalone usage

Copy the `Runner` tree to the target, then as root:

```sh
cd Runner/suites/Multimedia/FastRPC_PD_Session_Control_Negative_Validation
./run.sh
./run.sh --domain-name cdsp --pd-mode unsigned-only
```

The result is written to `FastRPC_PD_Session_Control_Negative_Validation.res` next to `run.sh` (`FastRPC_PD_Session_Control_Negative_Validation PASS|FAIL|SKIP`), evidence to `results/FastRPC_PD_Session_Control_Negative_Validation/run-*` below the current directory.
`TIMEOUT` and `PD_MODE` are also read from the environment when the option is absent, with the same defaults as the LAVA job; this suite runs only the image `fastrpc_test`.
No LAVA service or network is needed. The shared `--payload-*` and `--group-flag` options are accepted but not used by this suite.

## Notes

- Only the image `fastrpc_test` (`-d <domain> -U <pd> -t linux`) is used.
- Kernel evidence is the fault-block split of `kernel_fault_report` over the step window, attributed to FastRPC and remoteproc symbols only, plus crash/recovery messages of the domain remoteproc.

Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
SPDX-License-Identifier: BSD-3-Clause
