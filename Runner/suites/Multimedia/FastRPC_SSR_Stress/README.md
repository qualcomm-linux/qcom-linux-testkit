# FastRPC_SSR_Stress

Checks that FastRPC recovers from repeated restarts of a DSP:

1. On a boot where the DSP has not crashed yet, check that the DSP is running
   and that a baseline FastRPC transaction succeeds. A failed baseline fails
   the test before any restart.
2. Restart the DSP through its remoteproc `state` file (`stop`, then `start`),
   then retry FastRPC transactions until one succeeds, within a bounded
   recovery time. Each attempt is bounded by the transaction timeout and by the
   recovery time left, and a success past the recovery time fails the cycle.
3. Check that the DSP is running and did not crash in this boot, as the boot
   readiness check does, so that a crash during the restart or the
   transactions fails the cycle, even when the DSP recovered from it and a
   transaction then succeeded.
4. Check that no kernel fault, such as an oops, a lockdep report, an SMMU
   context fault or a DSP-reported NoC error, was logged during the cycle. A
   cycle where the kernel log does not allow this check also fails.
5. Repeat for the requested number of cycles, stopping at the first failure.

The DSP is the ADSP or the CDSP, selected with `--domain-name adsp|cdsp`. The
test restarts the remoteproc of exactly that FastRPC domain: on SoCs with two
CDSPs, `cdsp` is the one named `cdsp` or `cdsp0`, not `cdsp1`. Some SoCs have
only one of them, e.g. Shikra has a CDSP and no ADSP, and the other DSP's
definitions then report SKIP. A transaction is one `fastrpc_test` run on the
DSP in a signed protection domain, as in the `fastrpc_test` suite, and
succeeds when `fastrpc_test` exits 0 and reports success.

This test restarts a DSP, which stops the services it provides, e.g. audio, so
it is meant for dedicated stress or nightly jobs. It needs root,
`fastrpc_test` and its DSP libraries in the image, and readable timestamped
kernel logs for the fault check. Restarting through `stop` and `start` asks the
DSP to shut down gracefully; crashing it is a different scenario, for a
separate test. The kernel fault check needs a readable kernel log with printk
timestamps that still holds the end of the snapshot taken before each restart.

```sh
cd Runner/suites/Multimedia/FastRPC_SSR_Stress
./run.sh
./run.sh --cycles 50 --settle 2
./run.sh --domain-name cdsp --result-name FastRPC_SSR_Stress_CDSP
CYCLES=20 RECOVERY_TO=60 ./run.sh
```

| Option | Variable | Default | |
|---|---|---|---|
| `--domain-name NAME` | `DOMAIN_NAME` | `adsp` | DSP to restart, `adsp` or `cdsp` |
| `--cycles N` | `CYCLES` | 10 | restart cycles, at most 1000 |
| `--boot-to SEC` | `BOOT_TO` | 30 | boot readiness deadline before the baseline |
| `--stop-to SEC` | `STOP_TO` | 10 | remoteproc stop timeout |
| `--start-to SEC` | `START_TO` | 20 | remoteproc start timeout |
| `--recovery-to SEC` | `RECOVERY_TO` | 30 | deadline for a transaction after a restart |
| `--timeout SEC` | `TIMEOUT` | 60 | timeout of each transaction, capped after a restart by the recovery time left |
| `--settle SEC` | `SETTLE` | 5 | delay between cycles |
| `--bin-dir DIR` | `BIN_DIR` | `/usr/bin` | directory containing `fastrpc_test` |
| `--result-name NAME` | | `FastRPC_SSR_Stress` | testcase to report, also naming its result file and diagnostics directory |

Command-line options win over variables. The LAVA definitions pass each of
their parameters on to `run.sh` as the matching option.

There are four LAVA definitions, two for each DSP:

- `FastRPC_SSR_Stress.yaml` (ADSP) and `FastRPC_SSR_Stress_CDSP.yaml` wait 5s
  between cycles, to let the drivers settle after each recovery, and report
  `FastRPC_SSR_Stress` and `FastRPC_SSR_Stress_CDSP`.
- `FastRPC_SSR_Stress_NoSettle.yaml` (ADSP) and
  `FastRPC_SSR_Stress_CDSP_NoSettle.yaml` do not wait between cycles, stopping
  the DSP again right after it recovered, to expose races, and report
  `FastRPC_SSR_Stress_NoSettle` and `FastRPC_SSR_Stress_CDSP_NoSettle`.

Each cycle is recorded as a result: its stop and start times, the time from the
restart to the first successful transaction and the number of attempts, or the
step that failed. Each passing cycle is also logged as a
`[FASTRPC-SSR] cycle=N stop=Xs start=Ys recovery=Zs attempts=A` line. The
result is `<result name>.res` in this directory, e.g.
`FastRPC_SSR_Stress.res`.

Diagnostics are kept under the invocation CWD in
`results/<result name>/run-*/`: boot readiness in `boot/`, the baseline
transaction in `baseline.log`, and for each cycle in `cycle<N>/` the kernel
log snapshots before and after the restart, the post-restart DSP health check
in `restart-health/`, the output of each transaction attempt in
`transaction<N>.log`, the start and end times, timeout, exit status
and outcome of each attempt in `attempts.log` and, on a fault,
`kernel_faults.log`. A DSP that does not recover also gets a remoteproc dump.
A DSP stopped by the test is restarted on exit.

On a failed baseline or recovery, the attempts and the output of the last
transaction are replayed on the console, as are kernel faults and the kernel
errors the scans find, with LAVA protocol records escaped in the replayed
lines.

PASS: the baseline and every cycle pass. FAIL: the DSP is enabled in the
device tree but has no remoteproc, which keeps its probe messages in `probe/`,
no remoteproc for the DSP and the device tree could not be scanned to tell
whether it is enabled, the DSP is not ready or crashed earlier in this boot,
the baseline fails, or a cycle fails. SKIP: no `fastrpc_test`, or no
remoteproc for the DSP and a scan of the device tree finds none enabled.

Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
SPDX-License-Identifier: BSD-3-Clause
