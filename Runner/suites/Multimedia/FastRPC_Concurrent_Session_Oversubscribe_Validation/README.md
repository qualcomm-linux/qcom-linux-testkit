# FastRPC_Concurrent_Session_Oversubscribe_Validation

Level: Functional (context-bank limit). Build: Config 2/overlay image only (FastRPC/DSP image), PRs PR54670 and PR54672.
Not destructive by design: the DSP is never restarted by this suite. A DSP crash or a SoC reset
during the round is the defect this suite reports.

## What it validates

Each FastRPC session takes one compute context bank (`compute-cb` DT node) of the domain. The suite
starts the enabled compute-cb count plus `EXTRA` (default 2) fastrpc_test sessions at once on one
domain (signed PD), `ITERATIONS` (default 3) times. Sessions beyond the free capacity may be refused,
for example with "No session available". In each round:

- at least one session must pass (daemons may already hold contexts, so the free capacity is not known);
- no session may hang past `TIMEOUT`;
- no fastrpc_test process may still hold `/dev/fastrpc-*` after the round;
- no kernel fault block may appear in the FastRPC/remoteproc paths, and no DSP crash or recovery message;
- the domain's remoteproc must still be running.

The number of sessions that passed in each round is printed as the observed capacity. Before each round
starts, the console names it, so a reset during the round is attributed.

Shared logic is in `Runner/utils/lib_fastrpc_session.sh`. Domain discovery and the runtime layout are in
`Runner/utils/lib_fastrpc.sh`.

## Parameters

See the YAML params. Each one maps to the run.sh option of the same name:
- `--extra`: sessions beyond the context-bank count;
- `--timeout`: bounds each session;
- `--bin-dir`: directory of fastrpc_test;
- `--domain-name`: selects adsp or cdsp (default: the first runnable domain);
- `--deadline`: time budget of the run.

## SKIP conditions

- not root, `fastrpc_test` or its DSP skeleton/test library set missing, or the kernel log unreadable
- no runnable domain, or the requested domain is not runnable
- the enabled compute-cb count of the domain cannot be read from the runtime DT

## Standalone usage

Copy the repository to the target and run as root. No LAVA or network is needed:

```
cd Runner/suites/Multimedia/FastRPC_Concurrent_Session_Oversubscribe_Validation
./run.sh --extra 2 --iterations 3 --timeout 60
cat FastRPC_Concurrent_Session_Oversubscribe_Validation.res
```

Evidence (session logs, kernel log windows) is kept under `results/FastRPC_Concurrent_Session_Oversubscribe_Validation/`.
