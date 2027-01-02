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
  come back, and the kernel log of the restart window has no sysmon error,
  no stop handshake error (`timed out on wait`, `failed to shutdown`) and no
  kernel fault block, in any driver.

Every client PID is waited for with a bound.

## Parameters

| CLI option | YAML parameter | Default | Meaning |
|---|---|---|---|
| `--target` | `SSR_PEER_TARGET` | `adsp`, else the first restartable, `modem` last; with `--fastrpc 1` the first of these with a running FastRPC peer (shikra: `lpaicp`, rb1: `modem`) | processor to restart |
| `--mode` | `SSR_PEER_MODE` | `stop-start` | `stop-start` or `crash` |
| `--rounds` | `SSR_PEER_ROUNDS` | `3` | restarts of the target |
| `--fastrpc` | `SSR_PEER_FASTRPC` | `0` | `1` adds FastRPC clients on the peers |
| `--lookup-workers` | `SSR_PEER_LOOKUP_WORKERS` | `auto`: one per 4 online CPUs, at least 2, at most 8 | concurrent QRTR clients, 1 to 8 |
| `--tail` | `SSR_PEER_TAIL` | `5` | seconds the clients keep running after recovery |
| `--timeout` | `SSR_PEER_TIMEOUT` | `60` | deadline of each step |
| `--bin-dir` | none | `/usr/bin` | directory of `fastrpc_test` |
| `--res-suffix` | `SSR_PEER_RES_SUFFIX` | empty | appends `_NAME` to the result name |

## Images

The remoteproc, sysmon, QRTR and RPMsg paths are kernel drivers that both
multimedia images ship. `fastrpc_test` and its DSP test libraries come from
the `fastrpc-tests` package of meta-qcom `fastrpc_1.0.10.bb`
(`FILES:${PN}-tests`), which meta-qcom-distro
`packagegroup-qcom-test-pkgs` adds on aarch64
(`RDEPENDS:${PN}:append:aarch64 = " fastrpc-tests "`), and
`qcom-multimedia-image.bb` installs that packagegroup:

| Image | remoteproc, QRTR, RPMsg | `fastrpc_test` |
|---|---|---|
| `qcom-multimedia-image` (base) | shipped | shipped (`packagegroup-qcom-test-pkgs`) |
| `qcom-multimedia-proprietary-image` (overlay) | shipped | shipped (built on the base image) |

An image without `fastrpc_test` makes the `_FastRPC` definition FAIL, since
both images are expected to ship it.

## YAML files

- `Remoteproc_SSR_Peer_Isolation_Validation.yaml`: QRTR clients, base image.
- `Remoteproc_SSR_Peer_Isolation_Validation_FastRPC.yaml`: adds FastRPC
  clients, both multimedia images (see Images). It is SKIP when no peer has a FastRPC
  device node, and FAIL when `fastrpc_test` is missing.
- `Remoteproc_SSR_Peer_Isolation_Validation_Crash.yaml`: crash restart of the
  target, needs a fresh-boot job of its own.

## Run

```sh
cd Runner/suites/Kernel/Concurrency/Remoteproc_SSR_Peer_Isolation_Validation
./run.sh --target adsp --fastrpc 1 --rounds 5
```

The result is `Remoteproc_SSR_Peer_Isolation_Validation[_<SUFFIX>].res`. It is
SKIP without a running restartable processor.
A processor that Linux powered up in this boot and that is not running (no
shutdown logged since) makes it FAIL instead, naming that kernel line.
The safety notes of `Remoteproc_SSR_Recovery_KPI` apply.
