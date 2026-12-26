# FastRPC_DMAHandle_Concurrency

Overlapping dmahandle clients: N clients of the same group on one domain and PD started together, then one client per selected group together, plus the binary's own concurrency group. Every client is judged separately, the runs must overlap in time, the kernel log must be clean and the remoteproc running.

Real-world scenario: Several applications share the DSP and the system dma-buf heap at the same time.

Level: concurrency. Build: Config 2/overlay (the FastRPC base-test binary with
the dmahandle groups and the DSP test skels are not in the base image).
PRDs: PR54672, PR54674.

## What is checked

Groups are chosen by keyword (concurrency, basic, sanity) among the dmahandle groups printed by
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
| `--clients` | `CLIENTS` | auto | concurrent clients; auto (or 0) = the online CPUs of the DUT, at most the generic bound of 4, at least 2 |

`FASTRPC_TEST_PD_FLAG` (`-u` default, `-U` for the legacy flag) selects the
PD option spelling of the binary.

## Standalone usage

```sh
cd Runner/suites/Multimedia/FastRPC_DMAHandle_Concurrency
FASTRPC_TEST_BIN=/opt/fastrpc/fastrpc_test FASTRPC_TEST_SKEL_DIR=/opt/fastrpc/dsp \
    ./run.sh --domain cdsp --pd-mode unsigned-only --clients auto
cat FastRPC_DMAHandle_Concurrency.res
```

Run as root. No LAVA, network or controller is needed. Evidence is kept in
`results/FastRPC_DMAHandle_Concurrency/`.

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
