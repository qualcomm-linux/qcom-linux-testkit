# FastRPC_Concurrent_Session_Concurrency

Level: Concurrency. Build: Config 2/overlay (FastRPC/DSP image), PRs PR54670 and PR54672.
Not destructive: the DSP is never restarted by this suite.

## What it validates

Starts SESSIONS fastrpc_test processes at once (each is its own remote session) and checks every one. Steps (`--mode`): `same-domain` (n sessions, at least n-1 must pass because a daemon may own one context bank; signed PD, then unsigned PD where the domain supports it), `cross-domain` (one session per runnable domain at once); `all` runs both. Starting more sessions than there are compute context banks is FastRPC_Concurrent_Session_Oversubscribe_Validation. Each of ITERATIONS rounds also requires no fastrpc_test process holding /dev/fastrpc-*, no kernel fault block in the FastRPC/remoteproc paths, no DSP crash or recovery message, no FastRPC driver error and the remoteproc still running.

With the default `--sessions auto` the round size is the number of enabled compute-cb nodes below the domain's fastrpc node in the running device tree, so the banks are used up to the capacity the DT describes (at most 64, a generic bound; 2 when the DT describes none). A number is capped by the same count. The count and how it was chosen are printed.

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
- cross-domain with fewer than two runnable domains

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
