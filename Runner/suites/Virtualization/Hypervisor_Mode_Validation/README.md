# Hypervisor_Mode_Validation

Detects the hypervisor mode the board booted and checks that the independent
sources agree. Base build. Which mode a board boots is chosen by its boot
firmware (the xbl config its machine ships); this suite does not switch it.

| Source | Kernel origin |
|---|---|
| `CPU: All CPU(s) started at EL2` or `EL1` | `hyp_mode_check()`, arch/arm64/kernel/smp.c |
| `kvm [N]: ... mode initialized successfully` or `HYP mode not available` | `kvm_arm_init()`, arch/arm64/kvm/arm.c |
| `/dev/kvm` char node | registered by KVM only after Hyp mode came up |
| `/dev/gunyah` char node | no kernel that meta-qcom builds provides it |
| `/sys/bus/platform/devices/gunyah-wdt`, watchdog identity `Gunyah Watchdog` | registered by qcom_scm only under the Gunyah SMCCC UUID, on boards without a DT watchdog |

Verdicts:

- FAIL when the sources disagree: EL2 without `/dev/kvm` or without the kvm
  init line, EL1 with `/dev/kvm`, both nodes, CPUs in inconsistent modes.
- kvm: PASS when EL2, the init line and `/dev/kvm` agree and `/dev/kvm` opens.
- gunyah: PASS with `/dev/gunyah`, or with an EL1 boot plus a Gunyah marker.
- `EXPECTED_MODE` (kvm or gunyah) is optional; when set, the detected mode must
  match it. Unset means auto: the detected mode is verified, and an EL1 boot
  whose EL2 owner Linux cannot identify (Gunyah without the watchdog device,
  or QHEE) SKIPs quoting the EL1 and kvm lines.

The kernel log is read with dmesg, falling back to `journalctl -k -b` when
dmesg no longer holds the boot line; the source is printed.

## Standalone usage

```sh
./run.sh
./run.sh --expected-mode kvm
EXPECTED_MODE=gunyah ./run.sh
```

Options: `--expected-mode`, `--dev-root`, `--dt-root`, `--dmesg-file`
(the last three are for fixtures). Result: `Hypervisor_Mode_Validation.res`.
