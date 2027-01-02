# Hypervisor_Mode_Stability

Base build. Repeats `ITERATIONS` times: the
hypervisor mode (`/dev/kvm` xor `/dev/gunyah`) is unchanged, the node opens
and closes, and the shell fd count does not grow. FAIL when both nodes exist,
the mode flips or differs from `EXPECTED_MODE`. With no node the boot
exception level decides (`CPU: All CPU(s) started at EL2|EL1`): an EL2 boot
without `/dev/kvm` FAILs (KVM did not register), an EL1 boot SKIPs quoting the
EL1 and `kvm [N]:` lines (the boot firmware's hypervisor keeps EL2, and no
kernel that meta-qcom builds provides `/dev/gunyah`).

## Standalone usage

```sh
./run.sh --iterations 50 [--expected-mode kvm|gunyah]
```

## Kernel fault gate

The run FAILs only on a kernel fault block (BUG, Oops, WARNING, call trace)
attributed to `kvm` or `gunyah` in the log window opened at start
(`kernel_fault_report`). Faults of other components are printed and not counted.
The `[HV-SCAN]` lines print the window, the rules and the collected, not
counted and counted fault headers. If the kernel log is unreadable the gate is
skipped with a warning.

## Hypervisor detection

The mode is decided by the char device node (`/dev/kvm` or `/dev/gunyah`). A
Gunyah boot exposes no node on these kernels; with `EXPECTED_MODE=gunyah` that
FAILs, without it the EL1 boot SKIPs. Hypervisor_Mode_Validation judges a
Gunyah boot from the EL1 line plus the Gunyah watchdog marker.
