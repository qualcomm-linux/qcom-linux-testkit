# SysMonApp_Stress_Stability

Loops the test set for DURATION, checking every iteration, CDSP state, the signed-PD FastRPC client and KPI drift.

Build: Config 2/overlay (FastRPC/DSP). No image ships sysMonApp, a standalone ARM64 tool. The suite takes it from `--bin` (YAML `SYSMON_BIN`: the binary or its directory, pushed to the target), else `--app-dir` (YAML `APP_FALLBACK_DIR`: the directory the CI controller staged the hosted `sysMonApp` in), else PATH; nothing is downloaded on the target. Without any, it SKIPs naming both options; a given `--bin` that does not exist or is not executable FAILs. A pushed or staged binary's directory is also put first on `LD_LIBRARY_PATH`, `DSP_LIBRARY_PATH` and `ADSP_LIBRARY_PATH`.

PASS: every selected step reports a pass status line, the step kernel log window holds no FastRPC/remoteproc fault block and no crash or recovery line of the selected domain, and its remoteproc stays running. FAIL: a test failure, hang (TIMEOUT), DSP crash, kernel fault, or a kernel log window that cannot be read (faults cannot be ruled out). SKIP: no sysMonApp payload, no runnable CDSP remoteproc, not root.

## Parameters

| YAML param | run.sh option | default | meaning |
|---|---|---|---|
| SYSMON_BIN | --bin | null | sysMonApp pushed to the target: the binary or its directory |
| APP_FALLBACK_DIR | --app-dir | null | directory the CI controller staged the hosted sysMonApp in |
| TIMEOUT | --timeout | `300` | bound of each sysMonApp invocation (s) |
| CMD_FMT | --cmd-fmt | `{bin} stress {test}` | command template, {bin} and {test}; adapt to the payload CLI |
| PASS_RE | --pass-re | `` | ERE of a pass status line (empty: built-in) |
| FAIL_RE | --fail-re | `` | ERE of a fail status line (empty: built-in) |
| KPI_RE | --kpi-re | `` | ERE of a bandwidth or rate (empty: built-in) |
| DOMAIN | --domain | `cdsp` | DSP domain |
| BIN_DIR | --bin-dir | `/usr/bin` | directory of the image's fastrpc_test, run in the signed PD every ITER_CHECK minutes; SKIP of that check only when it is not there |
| TESTS | --tests | `8 9 14 16` | test numbers per iteration |
| DURATION | --duration | `300` | loop time (s), 10800 for the 3 h run |
| ITERATIONS | --iterations | `0` | stop after N iterations instead of DURATION, 0 = by DURATION |
| ITER_CHECK | --iter-check | `1` | minutes between signed-PD fastrpc_test checks |
| DRIFT_PCT | --drift-pct | `25` | percent KPI may fall below the first iteration |
| MEM_DROP_PCT | --mem-drop-pct | `20` | percent MemAvailable may fall below the start of the run (FAIL beyond) |
| FD_GROWTH | --fd-growth | `4` | descriptors the FastRPC daemons may gain over their usage after the first iteration (FAIL beyond); a change in the daemon count (restart or exit) FAILs, and no sysMonApp process may be left after an iteration |

## Standalone usage

Copy the testkit tree (or this directory with Runner/utils and init_env) to the board and run as root, no LAVA or network needed:

```sh
cd Runner/suites/Multimedia/SysMonApp_Stress_Stability
./run.sh --bin /path/to/sysMonApp --tests "8 9 14 16"
```

The verdict is written to `SysMonApp_Stress_Stability.res`; evidence (per-step logs, kernel log windows, thermal before/after) is under `results/SysMonApp_Stress_Stability`.

## Notes

The sysMonApp command line is not public: `--cmd-fmt`/`--vtcm-fmt` and the pass/fail/KPI regular expressions default to a template that must be confirmed against the delivered payload. Test numbers 1-29 follow the payload (cache read/write/prefetch, DCFetch, L2Fetch, HVX load, memset, HVX/scalar max power, HVX matrix, HMX); the default HVX and HMX sets are overridable.
