# FastRPC_FARF_Runtime_Logging_Stability

Bounded repetition of the FARF mask file on/off cycle with resource health checks. Config 2/overlay build required.

Drives `FastRPC_FARF_Runtime_Logging/run.sh` ITERATIONS times (default 10)
and judges each iteration from its published result. `--deadline` (default
900 s) bounds the whole run: an iteration starts only when the rest of the
budget holds the longest iteration so far plus a quarter, so on a board with
many DSP domains fewer iterations may run (logged with the count). At least
two iterations (the warm-up and one repetition) must fit, else the run FAILs
and names the budget.

## Parameters
`--iterations`, `--deadline`, `--domain-name`, `--pd-mode`, `--bin-dir`, `--max-fds-growth`,
`--max-threads-growth`, and the functional options `--timeout`, `--settle`,
`--farf-name`, `--farf-content`, `--farf-pattern`, `--result-name` (environment variables of the same name in capitals).

## SKIP reasons
The first iteration SKIPs (see the functional suite README). A later SKIP is a FAIL.

## Standalone usage
```
cd Runner/suites/Multimedia/FastRPC_FARF_Runtime_Logging_Stability
./run.sh --iterations 5
cat FastRPC_FARF_Runtime_Logging_Stability.res
```

## Resource health
After the warm-up iteration the FastRPC daemons (adsprpcd, cdsprpcd,
gdsprpcd, sdsprpcd) are sampled each iteration: pids, open fds and threads.
FAIL when the daemon set changes (restart or crash), fds or threads grow by
more than the limits, or a kernel fault block attributed to
fastrpc/remoteproc/rpmsg appears in the run window. When no daemon runs the
daemon checks are logged as not applicable. MemAvailable is logged only.
