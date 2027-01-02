# Gunyah_Hypervisor_Concurrency

Gunyah guest suite (concurrency level): runs the watchdog-path check from concurrent readers.
Parameters: THREADS (`--threads`, default auto = nproc), ROUNDS (`--rounds`, default 10). SKIP on KVM hosts (Linux booted at EL2), on non-arm64
targets and when no hypervisor-guest evidence is visible; the reason quotes the
deciding line. FAIL when the single-reader baseline watchdog-path check fails, when
a concurrent reader fails it (the first failing round is printed) or on Gunyah/RM
kernel-log errors.

## Standalone usage

```sh
cd Runner/suites/Virtualization/Gunyah/Gunyah_Hypervisor_Concurrency
./run.sh
cat Gunyah_Hypervisor_Concurrency.res
```

Copy run.sh with Runner/utils and Runner/init_env to the target; no LAVA or network is needed.
