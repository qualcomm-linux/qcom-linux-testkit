# FastRPC_Perf_Latency_KPI

Config 2/overlay build required (FastRPC/DSP payload). Measure FastRPC latency and throughput of the stock fastrpc_test transaction (wall-clock latency, plus any metric lines of a richer payload) per DSP domain (ADSP, CDSP, CDSP1, GDSP0) and signed/unsigned PD: one warm-up run then N samples, median/min/max per metric parsed from the binary output, optional goal gating with GOAL_FILE, each run gated on a clean kernel-log delta and a running remoteproc. SKIPs naming the missing payload item or non-runnable domain.

Level: kpi. Engine: `Runner/utils/lib_fastrpc_perf.sh`. Build: image overlay (Config 2/overlay) carrying the Qualcomm FastRPC performance test payload.

Native distros: the Debian console image ships `/usr/bin/fastrpc_test` in its `fastrpc-tests` package. The Ubuntu IoT server image does not ([package-manifest-server.json](https://github.com/qualcomm-linux/qcom-distro-images/blob/507a873b4426808ee64be6e492863f0d7d295e68/config/resolute/iot/package-manifest-server.json)). When the default binary is missing, the engine installs the mapped `fastrpc` package set (`fastrpc-support fastrpc-tests`, `Runner/config/pkg_command_map.conf`) through `lib_pkg_provider.sh`, as `CDSP/fastrpc_test` does. This needs the board to reach the image's package source; a failed recovery is a FAIL. Yocto is image-managed: an image without the payload is a SKIP naming the missing binary.

## What is verified
For every selected domain (ADSP, CDSP, CDSP1, GDSP0 with a registered `/dev/fastrpc-*` endpoint), every protection domain the domain supports (signed `-U 0`, unsigned `-U 1`; ADSP is signed only) and every group, the binary is run under a timeout. A cell PASSes only when the binary exits 0, no `[FAIL]` line is printed, at least one `[PASS]` test is reported, the kernel-log delta of the run holds no fault block attributed to FastRPC/remoteproc/SMMU (`kernel_fault_report`), no DSP crash/recovery line and no FastRPC error, and the domain remoteproc is still running.

## Standalone usage
```
cd Runner/suites/Multimedia/FastRPC_Perf_Latency_KPI
FASTRPC_TEST_BIN=/path/fastrpc_test FASTRPC_TEST_SKEL_DIR=/path/skels ./run.sh [options]
```
Run as root. The verdict is written to `FastRPC_Perf_Latency_KPI.res`, evidence to `results/FastRPC_Perf_Latency_KPI/`.

## Parameters (YAML env / option / default)
| Env | Option | Default | Meaning |
|---|---|---|---|
| FASTRPC_TEST_BIN | --bin | `/usr/bin/fastrpc_test` | FastRPC test binary (stock fastrpc_test of the overlay image or the fastrpc-tests package) |
| FASTRPC_TEST_SKEL_DIR | --skel-dir | `` | directory with the DSP test skeletons |
| FASTRPC_TEST_URL | --url | `` | tarball with the payload, fetched via extract_tar_from_url |
| FASTRPC_TEST_ARGS | --args | `-d {DOMAIN} -t {GROUP} -U {PD}` | binary arguments, tokens {DOMAIN} {PD} {GROUP} |
| FASTRPC_DOMAINS | --domains | `auto` | auto or names/ids (adsp,cdsp,cdsp1,gdsp0) |
| FASTRPC_PDS | --pds | `both` | both, signed or unsigned |
| FASTRPC_GROUPS | --groups | `linux` | test groups |
| SAMPLES | --samples | `3` | measured runs per domain, PD and group |
| WARMUP | --warmup | `1` | discarded warm-up runs |
| TIMEOUT | --timeout | `60` | seconds bound per run |
| BUDGET | --budget | `600` | overall wall-clock cap in seconds, 0 disables; cells not run are reported |
| GOAL_FILE | --goal-file | `` | optional goal rows: domain group metric unit max|min value |

Output parsing: `[PASS]/[FAIL]/[SKIP] name` lines are test verdicts; `metric: value unit` lines (us, ns, ms, s, MB/s, GB/s, KB/s, calls/s, ops/s) are measurements. The binary argument template is configurable because the default payload is the stock `fastrpc_test` (`-d {DOMAIN} -t linux -U {PD}`, success marker "All tests completed successfully", latency KPI `transaction_wall_time` in ms from /proc/uptime). `transaction_wall_time` is an end-to-end transaction time (process launch, DSP protection-domain creation, skeleton load, the calls and teardown) at 10 ms resolution, not per-call dispatch latency; per-call latency needs a richer payload that prints `metric: value unit` lines, selected with `FASTRPC_TEST_BIN`; a richer payload (rpcperf, rpclatency, dl_perf, ...) is selected with `FASTRPC_TEST_BIN`, `FASTRPC_TEST_ARGS` and `FASTRPC_GROUPS`.

## SKIP conditions
- the wall-clock `BUDGET` is used up: the cells not run are named in a SKIP record while the cells already run keep their verdicts;
- not root;
- `FASTRPC_TEST_BIN <path> not found or not executable`;
- `FASTRPC_TEST_SKEL_DIR` set but holding no `*.so` skeleton;
- no FastRPC endpoint for auto selection, or a selected domain whose endpoint is missing or whose remoteproc is not running;
- kernel log unreadable (a clean log cannot be proven);
- every test of a group reports `[SKIP]`, or the client output says the domain is unsupported.

A missing endpoint of a domain that is not selected is not an error. A present domain that misbehaves FAILs.

## Goal file (KPI)
Rows `domain group metric unit max|min value` (`*` wildcards, `#` comments), compared with the median. A unit different from the measured unit FAILs as an invalid goal. No threshold is shipped, goals are supplied per board.
