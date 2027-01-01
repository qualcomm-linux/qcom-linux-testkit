# Hypervisor_Mode_Stability

Base build. After a mode-switching boot, repeats `ITERATIONS` times: the
hypervisor mode (`/dev/kvm` xor `/dev/gunyah`) is unchanged, the node opens
and closes, and the shell fd count does not grow. FAIL when both nodes exist,
the mode flips or differs from `EXPECTED_MODE`. With no node the boot
exception level decides (`CPU: All CPU(s) started at EL2|EL1`): an EL2 boot
without `/dev/kvm` FAILs (KVM did not register), an EL1 boot SKIPs naming the
line (the resident hypervisor owns EL2 and the kernel has no `/dev/gunyah`).

## Standalone usage

```sh
./run.sh --iterations 50 [--expected-mode kvm|gunyah]
```

## Kernel fault gate

The run FAILs only on a kernel fault block (BUG, Oops, WARNING, call trace)
attributed to `kvm` or `gunyah` in the log window opened at start
(`kernel_fault_report`). Faults of other components are printed and not counted.
If the kernel log is unreadable the gate is skipped with a warning.

## Hypervisor detection

The mode is decided by the char device node (`/dev/kvm` or `/dev/gunyah`). A
Gunyah boot whose image lacks the gunyah driver exposes no node; with
`EXPECTED_MODE=gunyah` that FAILs, without it the EL1 boot SKIPs. The Validation
suite additionally cross-checks the DT `/hypervisor` compatible.
