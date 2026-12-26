# FastRPC_FARF_Runtime_Logging_KPI

Measured fastrpc_test transaction time with and without a `.farf` file (ms) and the logging overhead, with median/min/max in results/<name>.csv. Config 2/overlay build required.

Drives `FastRPC_FARF_Runtime_Logging/run.sh` ITERATIONS times (default 6,
the first is a warm-up). Only the fastrpc_test transactions are timed (the
functional runner records them in `*.ms`), not log snapshots or settle delays.

## Parameters
`--iterations`, `--domain-name`, `--pd-mode`, `--bin-dir`, `--max-txn-ms`
(optional goal on the median with-file time), the functional options
`--timeout`, `--settle`, `--farf-name`, `--farf-content`, `--farf-pattern`,
`--result-name` (environment variables of the same name in capitals).

## SKIP reasons
The first iteration SKIPs (see the functional suite README). A later SKIP is a FAIL.

## Standalone usage
```
cd Runner/suites/Multimedia/FastRPC_FARF_Runtime_Logging_KPI
./run.sh --iterations 5
cat FastRPC_FARF_Runtime_Logging_KPI.res
```
