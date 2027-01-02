# Gunyah_Hypervisor_Stability

Gunyah guest suite (stability level): repeats the watchdog-path check, fd count and Gunyah log scan.
Parameters: ITERATIONS (`--iterations`, default 20). SKIP on KVM hosts (Linux booted at EL2), on non-arm64
targets and when no hypervisor-guest evidence is visible; the reason quotes the
deciding line. FAIL when the baseline watchdog-path check fails, when a later
iteration fails it, on an fd leak or on Gunyah/RM kernel-log errors.

## Standalone usage

```sh
cd Runner/suites/Virtualization/Gunyah/Gunyah_Hypervisor_Stability
./run.sh
cat Gunyah_Hypervisor_Stability.res
```

Copy run.sh with Runner/utils and Runner/init_env to the target; no LAVA or network is needed.
