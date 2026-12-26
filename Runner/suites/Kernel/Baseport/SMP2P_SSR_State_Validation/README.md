# SMP2P state across SSR validation

`SMP2P_SSR_State_Validation` checks the SMP2P state handshakes between Linux
and each remote processor while the processor is stopped and started under
load. Every q6v5 remote processor signals `ready`, `handover`, `stop-ack`,
`wdog` and `fatal` through inbound bits of its own SMP2P device
(`qcom_q6v5.c`), and Linux asks it to stop through an outbound bit
(`qcom_q6v5_request_stop()`), unless sysmon already acknowledged the
shutdown over SSCTL. The SMP2P device of a processor is found through the
`supplier:` device link that its `interrupts-extended` creates; `/proc/interrupts`
names that device in the chip column.

During the whole run every online CPU (or `--load-cpus` of them) runs a busy
loop and a QRTR client lists the name service in a loop. Every cycle of every
processor must:

- stop and start within `--timeout`, with `remote processor <name> is now up`,
  no sysmon error and no attributed kernel fault;
- raise the processor's own `q6v5 ready` interrupt and no `q6v5 wdog` or
  `q6v5 fatal` interrupt;
- with the `qcom_smp2p` trace events (tracefs, traced in a private instance
  so the global trace is untouched): show an inbound SMP2P notification that
  set a bit; when the stop went through SMP2P (`q6v5 stop` interrupt), show
  the outbound stop bit set and cleared; and show the SMP2P restart
  acknowledgement (`smp2p_ssr_ack`) either on every cycle or on none, since
  it depends on a feature negotiated once;
- keep the load running: every busy loop alive and the QRTR client answered;
- register every QRTR server listed before the cycle again (SSCTL included)
  before the next cycle stops a processor.

Without tracefs the suite checks the interrupt counts only and says so in
the PASS line.

## Parameters

| CLI option | YAML parameter | Default | Meaning |
|---|---|---|---|
| `--processors` | `SMP2P_SSR_PROCESSORS` | every running processor except `modem` | comma-separated remoteproc names |
| `--rounds` | `SMP2P_SSR_ROUNDS` | `3` | stop/start cycles per processor |
| `--load-cpus` | `SMP2P_SSR_LOAD_CPUS` | `0` (every online CPU) | busy CPUs |
| `--timeout` | `SMP2P_SSR_TIMEOUT` | `60` | deadline of each stop and start |
| `--res-suffix` | `SMP2P_SSR_RES_SUFFIX` | empty | appends `_NAME` to the result name |

## Run

```sh
cd Runner/suites/Kernel/Baseport/SMP2P_SSR_State_Validation
./run.sh --processors cdsp --rounds 5
```

The result is `SMP2P_SSR_State_Validation[_<SUFFIX>].res`. It is SKIP without
root, without a bound `qcom_smp2p` device or without a running processor with
an attributable SMP2P device. `SMP2P_Validation` covers the static SMP2P DT,
driver and interrupt registration.

## Sources

qualcomm-linux kernel: `drivers/soc/qcom/smp2p.c`, `trace-smp2p.h`,
`drivers/remoteproc/qcom_q6v5.c`, `qcom_q6v5_pas.c`, `qcom_sysmon.c`.
