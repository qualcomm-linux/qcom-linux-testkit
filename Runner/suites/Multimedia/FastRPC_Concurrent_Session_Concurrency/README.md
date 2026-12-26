# FastRPC_Concurrent_Session_Concurrency

Level: Concurrency. Build: Config 2/overlay (FastRPC/DSP image), PRs PR54670 and PR54672.
Not destructive: the DSP is never restarted by this suite.

## What it validates

Starts SESSIONS fastrpc_test processes at once (each is its own remote session) and checks every one. Steps (`--mode`): `same-domain` (signed PD, then unsigned PD where the domain supports it), `cross-domain` (one session per runnable domain at once), `oversubscribe` (enabled compute-cb count + 2 sessions: the extra ones may be refused, the in-limit ones must pass and nothing may hang). Each of ITERATIONS rounds also requires no fastrpc_test process holding /dev/fastrpc-*, no kernel fault block in the FastRPC/remoteproc paths, no DSP crash or recovery message, no FastRPC driver error (not in the oversubscribe step) and the remoteproc still running.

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
cd Runner/suites/Multimedia/FastRPC_Concurrent_Session_Concurrency
./run.sh --mode all --sessions 4 --iterations 10 --timeout 60
cat FastRPC_Concurrent_Session_Concurrency.res
```

Evidence (session logs, kernel log windows) is kept under `results/FastRPC_Concurrent_Session_Concurrency/`.

`DEADLINE` (default 600 s, `--deadline`, 0 for none) is the time budget of the whole run so the definition ends inside the CI limit: no new round starts after it and the verdict covers the rounds that ran (the KPI suite FAILs with fewer than 3 verified samples per level).
