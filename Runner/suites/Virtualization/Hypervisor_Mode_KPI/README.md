# Hypervisor_Mode_KPI

Base build. Measures open+close latency of the mode node in microseconds:
2 warm-up samples, then `SAMPLES` samples of `OPENS` opens each; prints each
sample and median/min/max, and writes `results/Hypervisor_Mode_KPI/open_latency.txt`.
`MAX_OPEN_US` is an optional goal (no default): without it the PASS line says
"measured, no goal", so it is a measurement, not a validated KPI. FAIL when
both nodes exist.
With no node the boot exception level decides: an EL2 boot without `/dev/kvm`
FAILs (KVM did not register), an EL1 boot SKIPs quoting the
`CPU: All CPU(s) started at EL1` and `kvm [N]:` lines (the boot firmware's
hypervisor keeps EL2, and the kernel has no `/dev/gunyah`).

## Standalone usage

```sh
./run.sh --samples 10 --opens 1000 [--max-open-us N]
```
