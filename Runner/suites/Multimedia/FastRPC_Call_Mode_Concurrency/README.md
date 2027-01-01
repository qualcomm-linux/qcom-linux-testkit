# FastRPC_Call_Mode_Concurrency

Level: concurrency. Build: Config 2/overlay (FastRPC/DSP) only. Scenario: Several clients on one DSP and several DSPs at the same time.

Overlapping FastRPC clients per domain x PD, by default (`--workers auto`) as many as half the DSP session capacity allows, all domains at once, each group; per-client verdicts, clean kernel log, remoteproc running, no leftover process.

## What it checks
1. Runnable targets: each DSP domain (ADSP, CDSP, CDSP1, GDSP0 ...) discovered by `lib_fastrpc.sh` whose remoteproc is `running` and has a `/dev/fastrpc-*` node, times the signed and unsigned PD it supports (`--pd-mode`).
2. Session budget: the clients started at once on one DSP are limited to half its session capacity (at least one): the enabled `compute-cb` nodes of its fastrpc node, read from the device tree (the kernel driver makes one session per compute-cb device). It gives each open one session and refuses the next with "No session available" (the client then fails with 0x72, AEE_ECONNREFUSED), and a starting libadsprpc client can hold two (its own and the temporary one of the capability query, quic/fastrpc `src/fastrpc_cap.c`). Over-subscription is not what this suite verifies, so a refusal within the budget is a FAIL. The `[CAP]` lines print the capacity, requested and running clients per DSP; a PD left with no client on a small DSP (GDSP with three context banks) is named there.
3. Each group (default `all`: the image `fastrpc_test` run once; `basic`, `inrout`, `sync`, `async`, `async_dma` for a staged payload with group selection) runs the payload bounded by `--timeout`; the `[PASS]`/`[FAIL]`/`[SKIP]` line of every test is parsed. A hang, a failing test, a non-zero exit or an output without any PASS line is a FAIL.
4. After each step the kernel-log delta must hold no fault block attributed to FastRPC, DSP, remoteproc or SMMU (`kernel_fault_report`), no remoteproc crash or recovery, no SMMU context fault, and, reported as a warning by default, FastRPC driver error lines (`--klog-fastrpc-errors fail` makes them fatal), and the domain remoteproc must still be `running`.

## Payload
By default the image `fastrpc_test` is used (Config 2/overlay image). A staged payload can be given instead with `--bin`/`FASTRPC_TEST_BIN`, its DSP test skeletons with `--skel-dir`/`FASTRPC_TEST_SKEL_DIR`, or a tar with `--url`/`FASTRPC_TEST_URL` (relative `--bin` and `--skel-dir` are then resolved inside the extracted tree). It is run as `BIN -d <domain> -U <0|1> <group-opt> <group>`; `--group-opt` (default `-g`) and `--extra-args` adapt that to the payload.

## Parameters
| Option | YAML param | Default | |
|---|---|---|---|
| `--bin` | `FASTRPC_TEST_BIN` | unset | `FASTRPC_TEST_BIN` |
| `--skel-dir` | `FASTRPC_TEST_SKEL_DIR` | unset | `FASTRPC_TEST_SKEL_DIR` |
| `--url` | `FASTRPC_TEST_URL` | unset | `FASTRPC_TEST_URL` |
| `--groups` | `CALL_GROUPS` | all (basic inrout sync async async_dma selectable for a staged payload) | `CALL_GROUPS` |
| `--domain-name` | `DOMAIN_NAME` | unset | `DOMAIN_NAME` |
| `--pd-mode` | `PD_MODE` | both | `PD_MODE` |
| `--timeout` | `TIMEOUT` | 120 | `TIMEOUT` |
| `--workers` | `WORKERS` | auto: half the DSP session capacity from the device tree split over its PDs (at most 8 per target), 2 per target when the device tree does not describe it; a number (1-8) is a per-target request, still capped by the capacity | `WORKERS` |

## Standalone usage
```
cd Runner/suites/Multimedia/FastRPC_Call_Mode_Concurrency
./run.sh --domain-name cdsp
cat FastRPC_Call_Mode_Concurrency.res
```
The same verdict is produced under LAVA; nothing needs the controller or a network (unless `--url` is used). Run as root.

## SKIP conditions
Not root; `fastrpc_test` absent (base image) or a given payload or skeleton directory missing (named in the message); kernel log unreadable; no domain with a running remoteproc and a FastRPC endpoint; every test of a group skipped as not applicable. A present domain that misbehaves FAILs.

## Output
The console shows the configuration, targets, every step, the parsed per-test table, the payload tail on a FAIL, the kernel window summary and the final counts. Evidence is under `results/FastRPC_Call_Mode_Concurrency/`.

## Payload contract and open gap
By default the suites run the image's own `fastrpc_test` (`/usr/bin`, quic/fastrpc `test/fastrpc_test.c`) as `fastrpc_test -d <domain> -U <0|1>`; it dlopen()s every test library it ships (calculator, hap_example, multithreading) and prints one `[PASS|FAIL|SKIP]` line per library, so group `all` passes no selector. Image matrix: `fastrpc_test` is packaged with the Config 2/overlay image only (FastRPC/DSP); on the base image the suites SKIP naming the missing binary. The `-g <group>` selector groups are an optional contract for a staged payload (`--bin`, `--group-opt`, `--extra-args`). The payload arch defaults to v68 as in the binary; select `--arch v75` (`FASTRPC_TEST_ARCH`) on a v75 DSP, the chosen arch is printed in `[CONFIG]`. On the stock image these suites verify the shipped test libraries per domain x PD; call-mode group coverage (sync, async, DMA) is an open gap until a payload with a selector is staged. The same tool, domain and PD are driven by FastRPC_Runtime_Validation; these suites add the kernel-log window, remoteproc state and lifecycle gates. Cleanup stops only the clients this run started. The `empty_skel_path` negative case must still pass with the image tool, since fastrpc_test appends its own test directory to the DSP path; with a staged `--skel-dir` it must fail or skip. A failing payload prints its tail, its `ERROR 0x...`/selector lines (`[PAYLOAD-ERR]`) and the libadsprpc journal entries of that run (`[PAYLOAD-JOURNAL]`, when journalctl exists).
