# FastRPC_Concurrent_Session_Functional_Validation

Level: Functional. Build: Config 2/overlay (FastRPC/DSP image), PRs PR54670 and PR54672.
Not destructive: the DSP is never restarted by this suite.

## What it validates

Cases: (1) one session per runnable domain and supported PD with success marker and summary counts (no failed case) checked; (2) LIFECYCLE sequential open/close rounds with no leaked descriptor; (3) a session aimed at a domain without an endpoint and (4) an unsigned PD on a domain without one: the tool may fail but must not hang, hold the endpoint, fault the kernel or stop the tested DSP.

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
- cross-domain with fewer than two runnable domains, oversubscribe when the compute-cb count is not readable from the runtime DT

A present, runnable domain whose session fails, hangs, leaks a descriptor, faults the kernel or crashes the DSP is a FAIL.

## Standalone usage

Copy the repository to the target and run as root, no LAVA or network is needed:

```
cd Runner/suites/Multimedia/FastRPC_Concurrent_Session_Functional_Validation
./run.sh --lifecycle 5 --timeout 60
cat FastRPC_Concurrent_Session_Functional_Validation.res
```

Evidence (session logs, kernel log windows) is kept under `results/FastRPC_Concurrent_Session_Functional_Validation/`.

`DEADLINE` (default 600 s, `--deadline`, 0 for none) is the time budget of the whole run so the definition ends inside the CI limit: no new round starts after it and the verdict covers the rounds that ran (the KPI suite FAILs with fewer than 3 verified samples per level).
