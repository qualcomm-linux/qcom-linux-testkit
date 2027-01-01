# Hypervisor_Mode_Validation

Verifies the hypervisor mode the board booted after a job-level flash of
`xbl_config_kvm` or `xbl_config_gunyah` (with RPMB erased) against
`EXPECTED_MODE`. Base build. Without `EXPECTED_MODE` (auto) the expected mode
comes from the boot exception level the kernel reports in
`CPU: All CPU(s) started at EL2|EL1` (`hyp_mode_check()`,
arch/arm64/kernel/smp.c): EL2 expects kvm, EL1 expects gunyah. The flash itself belongs to the LAVA job deploy
step; a multi-switch job repeats flash, boot and this suite per cycle.

| Expected | Decisive evidence | Cross-check |
|---|---|---|
| kvm | `/dev/kvm` char node, no `/dev/gunyah` | `/dev/kvm` itself (registered after Hyp init); kernel log EL2 line corroborates (FAIL only when the log is complete and lacks it) |
| gunyah | `/dev/gunyah` char node, no `/dev/kvm` | DT `hypervisor` compatible containing gunyah, or a gunyah driver registered/detected log line |

Verdicts: FAIL when the booted mode differs or the cross-check is absent or
EXPECTED_MODE is invalid. In auto mode an EL1 boot with `/dev/kvm` FAILs, and
an EL1 boot without `/dev/gunyah` SKIPs naming the boot line, because the
kernel then exposes no Gunyah node to verify. A log without the boot line
SKIPs and asks for `--expected-mode`.

## Standalone usage

```sh
./run.sh
./run.sh --expected-mode kvm
EXPECTED_MODE=gunyah ./run.sh
```

Options: `--expected-mode`, `--dev-root`, `--dt-root`, `--dmesg-file`
(the last three are for fixtures). Result: `Hypervisor_Mode_Validation.res`.

## Gunyah detection note

`/dev/gunyah` is the deciding node for a Gunyah boot, as for the mode-switch
job definition. An image without the gunyah driver exposes no node, so
`EXPECTED_MODE=gunyah` FAILs there with the booted mode `none` and both node
states printed. The DT `hypervisor` compatible and the log lines are
cross-checks only, never a substitute for the node.
