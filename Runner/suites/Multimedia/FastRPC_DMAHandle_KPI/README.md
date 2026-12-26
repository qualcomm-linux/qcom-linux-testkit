# FastRPC_DMAHandle_KPI

Wall time of one dmahandle group run (process start, DSP session, dma-buf allocation, test, exit) with warm-up and several samples; median, min and max in ms per domain, PD and group are written to results/FastRPC_DMAHandle_KPI/kpi.tsv. An optional --goal-ms bounds the median.

Real-world scenario: Latency of the dma-buf handle path as seen by a client.

Level: kpi. Build: Config 2/overlay (the FastRPC base-test binary with
the dmahandle groups and the DSP test skels are not in the base image).
PRDs: PR54672, PR54674.

## What is checked

Groups are chosen by keyword (basic) among the dmahandle groups printed by
`fastrpc_test -l groups`, for every running DSP domain (ADSP, CDSP, CDSP1,
GDSP0 as discovered by `lib_fastrpc.sh`) and every supported signed/unsigned
PD. Per run: the Unity summary (`N Tests M Failures K Ignored`) and exit
status, the kernel log window of the run (fault blocks attributed to
FastRPC, DSP, remoteproc, SMMU or dma-buf through `kernel_fault_report`, DSP
crash/recovery messages, SMMU context faults, FastRPC error lines) and the domain
remoteproc staying `running`. The console prints the per-test lines, summary
counters, kernel window verdict and remoteproc state for every run, also on
PASS.

## Parameters

| Option | YAML param | Default | Meaning |
|---|---|---|---|
| `--bin` | `FASTRPC_TEST_BIN` | `fastrpc_test` in PATH | base-test binary |
| `--skel-dir` | `FASTRPC_TEST_SKEL_DIR` | runtime layout | DSP test skel directory |
| `--url` | `FASTRPC_TEST_URL` | none | tarball with binary and skels |
| `--domain` | `DOMAIN_NAME` | all running | one domain |
| `--pd-mode` | `PD_MODE` | both | signed-only, unsigned-only, both |
| `--groups` | `GROUPS_OVERRIDE` | keyword selection | exact group names |
| `--timeout` | `TIMEOUT` | 120 | seconds per group run |
| `--samples` | `SAMPLES` | 5 | measured runs per group |
| `--warmup` | `WARMUP` | 1 | discarded warm-up runs |
| `--goal-ms` | `GOAL_MS` | unset | optional goal for the median group time in ms |

`FASTRPC_TEST_PD_FLAG` (`-u` default, `-U` for the legacy flag) selects the
PD option spelling of the binary.

## Standalone usage

```sh
cd Runner/suites/Multimedia/FastRPC_DMAHandle_KPI
FASTRPC_TEST_BIN=/opt/fastrpc/fastrpc_test FASTRPC_TEST_SKEL_DIR=/opt/fastrpc/dsp \
    ./run.sh --domain cdsp --pd-mode unsigned-only --samples 5 --warmup 1
cat FastRPC_DMAHandle_KPI.res
```

Run as root. No LAVA, network or controller is needed. Evidence is kept in
`results/FastRPC_DMAHandle_KPI/`.

## SKIP conditions

Each SKIP names the missing item: not root; `FASTRPC_TEST_BIN <path> not
found`; binary without `-l groups` or without any dmahandle group; no group
for a keyword; `/dev/dma_heap/system` absent; no running domain remoteproc
or `/dev/fastrpc-*` endpoint; PD not supported by the domain; test binary
unable to drive a domain; all tests ignored; clients that did not overlap
(concurrency). A failing test, hang, missing summary, kernel fault, DSP
crash or remoteproc not running is a FAIL.

## Notes

The dmahandle payload is not published yet. Group names are discovered from
`-l groups` (names containing `dmahandle`), so the output format of that
listing and of the verbose Unity lines is an assumption to confirm with the
payload. Use `--groups` to name groups explicitly.
