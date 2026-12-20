# Remoteproc SSR peer isolation validation

`Remoteproc_SSR_Peer_Isolation_Validation` checks that a subsystem restart of
one remote processor does not disturb the clients of the others. It restarts
a target processor (`adsp` by default, else the first restartable one) while
clients of every other running processor keep working, started together
before the restart and stopped after `--tail` seconds of recovery:

- `--lookup-workers` QRTR clients list the name service in a loop and check
  that every server of the other nodes stays registered;
- with `--fastrpc 1`, one `fastrpc_test` client per running peer DSP with a
  FastRPC device node runs transactions in a loop, for example on the CDSP
  while the ADSP restarts.

Each round passes when:

- every client had an operation in progress during the restart window (from
  the stop or crash request until the target's QRTR servers and RPMsg
  channels are back) and none failed: no lookup error, no missing peer server, no failed or timed out
  FastRPC transaction;
- the peers stay `running`, keep the same RPMsg channels and log no crash or
  stop;
- the target reaches `running` again, its QRTR servers and RPMsg channels
  come back, and the kernel log has no sysmon error or attributed fault.

Every client PID is waited for with a bound.

## Parameters

| CLI option | YAML parameter | Default | Meaning |
|---|---|---|---|
| `--target` | `SSR_PEER_TARGET` | `adsp`, else the first restartable, `modem` last; with `--fastrpc 1` the first of these with a running FastRPC peer (shikra: `lpaicp`, rb1: `modem`) | processor to restart |
| `--mode` | `SSR_PEER_MODE` | `stop-start` | `stop-start` or `crash` |
| `--rounds` | `SSR_PEER_ROUNDS` | `3` | restarts of the target |
| `--fastrpc` | `SSR_PEER_FASTRPC` | `0` | `1` adds FastRPC clients on the peers |
| `--lookup-workers` | `SSR_PEER_LOOKUP_WORKERS` | `2` | concurrent QRTR clients, 1 to 8 |
| `--tail` | `SSR_PEER_TAIL` | `5` | seconds the clients keep running after recovery |
| `--timeout` | `SSR_PEER_TIMEOUT` | `60` | deadline of each step |
| `--bin-dir` | none | `/usr/bin` | directory of `fastrpc_test` |
| `--res-suffix` | `SSR_PEER_RES_SUFFIX` | empty | appends `_NAME` to the result name |

## YAML files

- `Remoteproc_SSR_Peer_Isolation_Validation.yaml`: QRTR clients, base image.
- `Remoteproc_SSR_Peer_Isolation_Validation_FastRPC.yaml`: adds FastRPC
  clients, Config 2/overlay image only. It is SKIP when no peer has a FastRPC
  device node, and FAIL when `fastrpc_test` is missing.
- `Remoteproc_SSR_Peer_Isolation_Validation_Crash.yaml`: crash restart of the
  target, needs a fresh-boot job of its own.

## Run

```sh
cd Runner/suites/Kernel/Baseport/Remoteproc_SSR_Peer_Isolation_Validation
./run.sh --target adsp --fastrpc 1 --rounds 5
```

The result is `Remoteproc_SSR_Peer_Isolation_Validation[_<SUFFIX>].res`. The
safety notes of `Remoteproc_SSR_Recovery_KPI` apply.
