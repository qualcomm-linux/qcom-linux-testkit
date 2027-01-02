# SysMonApp_Stress_Concurrency

Overlapping sysMonApp clients, a signed-PD FastRPC client beside them and CPU load on top.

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
| BIN_DIR | --bin-dir | `/usr/bin` | directory of the image's fastrpc_test, run in the signed PD beside sysMonApp (`fastrpc_test -d <domain> -t linux -U 0`); FAIL when it does not report success, SKIP of that step only when it is not there |
| TESTS | --tests | `8 9 14 16` | test numbers handed to the workers in turn |
| WORKERS | --workers | `auto` | overlapping sysMonApp clients; auto: the FastRPC sessions of the domain (devicetree compute-cb nodes) left after its daemon and the signed-PD client, at least 2, or 2 when the devicetree gives no count |
| LOAD_CPUS | --load-cpus | `auto` | busy CPU loops in the load phase; auto: one per online CPU |

## Standalone usage

Copy the testkit tree (or this directory with Runner/utils and init_env) to the board and run as root, no LAVA or network needed:

```sh
cd Runner/suites/Multimedia/SysMonApp_Stress_Concurrency
./run.sh --bin /path/to/sysMonApp --tests "8 9 14 16"
```

The verdict is written to `SysMonApp_Stress_Concurrency.res`; evidence (per-step logs, kernel log windows, thermal before/after) is under `results/SysMonApp_Stress_Concurrency`.

## Notes

The sysMonApp command line is not public: `--cmd-fmt`/`--vtcm-fmt` and the pass/fail/KPI regular expressions default to a template that must be confirmed against the delivered payload. Test numbers 1-29 follow the payload (cache read/write/prefetch, DCFetch, L2Fetch, HVX load, memset, HVX/scalar max power, HVX matrix, HMX); the default HVX and HMX sets are overridable.
