# FastRPC_PD_Session_Control_Concurrency

Concurrent FastRPC clients. A probe first releases CLIENTS clients (auto: 4, capped by 4 x online CPUs) of
every domain and PD together once: a client the DSP refuses as a whole (no test passed, "Unable to create
FastRPC session") marks that target's concurrent-session capacity, the number of clients it accepted. The DSPs
differ here (the ADSP of some SoCs accepts 2 or 3 user sessions at once, the CDSP more), so the count is measured,
never assumed. Scenarios, each ROUNDS times with the requested clients bounded by that capacity:
`same_target` (one domain and PD), `mixed_pd` (signed and unsigned clients of one domain), `cross_domain`
(one client per domain) and `under_load` (same target with a busy loop on every online CPU, BG_LOAD=1).
`same_target` and `under_load` use the target with the largest probed capacity.
Clients start behind a common gate and record start/end times. Each client runs the payload group GROUP
when the payload is provisioned and advertises it, else the image `fastrpc_test`.

Build requirement: Config 2/overlay image only on Yocto (DSP firmware, `fastrpc_test` and the FastRPC runtime); Debian ships the client in `fastrpc-tests`. Level: concurrency.

## Verdict

PASS: every client passes, the clients overlap in time (last start before first end), the kernel log is
clean, the DSPs keep running and no `fastrpc_test` client keeps a `/dev/fastrpc*` descriptor or outlives the
run (other descriptor holders, such as the `*rpcd` daemons or a `fastrpc_test` already running before the suite started, are printed and not counted). A round with a client
that reported every test not applicable is a SKIP record, not a PASS. Background load that cannot be started is
a FAIL of `under_load`.
A round whose clients, released together, did not overlap is a FAIL with the start and end times. At or below
the probed capacity a refused session is a FAIL; a probe client that fails for any other reason is a FAIL.

## SKIP conditions

- a target whose every run reports each test not applicable (`[SKIP]`, `All tests were skipped`) gets a SKIP record and no PASS; the suite is a SKIP unless at least one scenario round passed, the capacity probe never makes it a PASS
- no runnable domain/PD or not root
- `mixed_pd` SKIP when no domain offers both PDs
- `cross_domain` SKIP with a single runnable domain
- `same_target`, `mixed_pd` and `under_load` SKIP when the probe shows the DSP accepts fewer than 2 concurrent
  sessions there, or fewer than an explicit `--clients N` (the SKIP names the probed capacities)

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
| `CLIENTS` | `--clients` | `auto` | Parallel clients per scenario: `auto` = the probed session capacity, at most 4; or 2-16 |
| `ROUNDS` | `--rounds` | `2` | Rounds per scenario |
| `GROUP` | `--group` | `remote_session_control` | Payload group of every client (image fastrpc_test when the payload is absent) |
| `BG_LOAD` | `--bg-load` | `1` | 1 runs the CPU background-load scenario |

## Standalone usage

Copy the `Runner` tree to the target, then as root:

```sh
cd Runner/suites/Multimedia/FastRPC_PD_Session_Control_Concurrency
./run.sh --payload-bin /opt/fastrpc/fastrpc_test --payload-skel-dir /opt/fastrpc/skel
./run.sh --domain-name cdsp --pd-mode unsigned-only
```

The result is written to `FastRPC_PD_Session_Control_Concurrency.res` next to `run.sh` (`FastRPC_PD_Session_Control_Concurrency PASS|FAIL|SKIP`), evidence to `results/FastRPC_PD_Session_Control_Concurrency/run-*` below the current directory.
The environment variables of the table (`FASTRPC_TEST_BIN`, `FASTRPC_TEST_SKEL_DIR`, `FASTRPC_TEST_URL`, `FASTRPC_TEST_GROUP_FLAG`, `TIMEOUT`, `PD_MODE`) are read when the option is absent, with the same defaults as the LAVA job.
No LAVA service or network is needed unless `--payload-url` is used.

## Notes

- The payload is the Qualcomm FastRPC test binary with the PD/session groups, selected by `--group-flag` (default `-g`) with `-d <domain> -U <pd> -t linux`; the interface is verified against the binary help before any group runs.
- Kernel evidence is the fault-block split of `kernel_fault_report` over the step window, attributed to FastRPC and remoteproc symbols only, plus crash/recovery messages of the domain remoteproc.

Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
SPDX-License-Identifier: BSD-3-Clause
