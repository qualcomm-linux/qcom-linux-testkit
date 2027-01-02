# Remoteproc SSR simultaneous restart validation

`Remoteproc_SSR_Simultaneous_Restart_Validation` restarts two or more remote
processors at the same moment, as when a fault or a policy restarts several
subsystems together. One background worker per processor waits for a common
start signal and then stops and starts its processor (or reports a crash in
crash mode). Each round passes when:

- every restart succeeded and their down windows overlapped: the latest
  request came before the first processor was running again (`overlap_ms`);
- every QRTR server listed before the round is registered again within
  `--timeout`, and every RPMsg channel of each processor is back;
- each processor logs `remote processor <name> is now up`, no sysmon error,
  no stop handshake error (`timed out on wait`, `failed to shutdown`), no
  kernel fault block in the restart window, in any driver, raises its own `q6v5 ready` interrupt and, in
  graceful mode, no `q6v5 wdog` or `q6v5 fatal` interrupt.

The workers are waited for with a bound, and cleanup starts any processor
left stopped.

## Parameters

| CLI option | YAML parameter | Default | Meaning |
|---|---|---|---|
| `--processors` | `SSR_SIM_PROCESSORS` | the first two running processors; `modem` only when one other processor runs (rb1: `adsp,modem`) | two or more comma-separated remoteproc names |
| `--mode` | `SSR_SIM_MODE` | `stop-start` | `stop-start` or `crash` |
| `--rounds` | `SSR_SIM_ROUNDS` | `3` | simultaneous restarts |
| `--timeout` | `SSR_SIM_TIMEOUT` | `60` | deadline of each step |
| `--res-suffix` | `SSR_SIM_RES_SUFFIX` | empty | appends `_NAME` to the result name |

`Remoteproc_SSR_Simultaneous_Restart_Validation_Crash.yaml` crashes the
processors and needs a fresh-boot job of its own.

## Run

```sh
cd Runner/suites/Kernel/Concurrency/Remoteproc_SSR_Simultaneous_Restart_Validation
./run.sh --processors adsp,cdsp --rounds 5
```

The result is `Remoteproc_SSR_Simultaneous_Restart_Validation[_<SUFFIX>].res`.
It is SKIP when fewer than two processors can be restarted.
A processor that Linux powered up in this boot and that is not running (no
shutdown logged since) makes it FAIL instead, naming that kernel line.
The safety notes of `Remoteproc_SSR_Recovery_KPI` apply.
