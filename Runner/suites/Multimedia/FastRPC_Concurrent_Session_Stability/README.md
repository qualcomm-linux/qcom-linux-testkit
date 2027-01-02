# FastRPC_Concurrent_Session_Stability

Level: Stability. Build: Config 2/overlay (FastRPC/DSP image), PRs PR54670 and PR54672.
Not destructive: the DSP is never restarted by this suite.

## What it validates

Runs rounds of SESSIONS overlapping sessions on one domain, alternating signed and unsigned PD, until ITERATIONS or DURATION is reached. Every round is judged like the concurrency suite, no fastrpc_test process may remain, and after WARMUP rounds the kernel_kb and sunreclaim_kb series must show no steady growth above LEAK_LIMIT_KB (median and trimmed mean of the increments, `system_resource_trend_growth`). The limit is provisional and has no cross-board data yet.

With the default `--sessions auto` the round size is the number of enabled compute-cb nodes below the domain's fastrpc node in the running device tree less one, the bank the domain's daemon holds, since every session of a stability round must pass (at most 64, a generic bound; 2 when the DT describes none). A number is capped by the compute-cb count. The count and how it was chosen are printed.

Shared logic is in `Runner/utils/lib_fastrpc_session.sh`, domain discovery and the
runtime layout in `Runner/utils/lib_fastrpc.sh`. The DT compute-cb count comes from
the `compute-cb` nodes below the fastrpc node whose `label` is the domain.

## Parameters

See the YAML params; each maps to the run.sh option of the same name
(`--timeout` bounds each session, `--bin-dir` is the directory of fastrpc_test,
`--domain-name` selects adsp or cdsp, default the first runnable domain).

## SKIP conditions

- not root, `fastrpc_test` or its DSP skeleton/test library set missing, kernel log unreadable
- no runnable domain (endpoint under /dev/fastrpc-* plus a running remoteproc), or the requested domain is not runnable
- fewer than two enabled compute-cb nodes for an overlapping same-domain round

A present, runnable domain whose session fails, hangs, leaks a descriptor, faults the kernel or crashes the DSP is a FAIL.

## Standalone usage

Copy the repository to the target and run as root, no LAVA or network is needed:

```
cd Runner/suites/Multimedia/FastRPC_Concurrent_Session_Stability
./run.sh --iterations 30 --sessions 4 --warmup 3
cat FastRPC_Concurrent_Session_Stability.res
```

Evidence (session logs, kernel log windows) is kept under `results/FastRPC_Concurrent_Session_Stability/`.

`DEADLINE` (default 600 s, `--deadline`, 0 for none) is the time budget of the whole run so the definition ends inside the CI limit: no new round starts after it and the verdict covers the rounds that ran (the KPI suite FAILs with fewer than 3 verified samples per level).
