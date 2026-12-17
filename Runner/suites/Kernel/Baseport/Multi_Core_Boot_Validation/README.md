# Multi-core boot validation

Covers PR46077 (multi-core boot). Checks that the current boot brought every
CPU the device tree describes online, from the sysfs CPU masks, the runtime
device tree and the arm64 boot messages of `arch/arm64/kernel/smp.c`.

```sh
cd Runner/suites/Kernel/Baseport/Multi_Core_Boot_Validation
./run.sh
cat Multi_Core_Boot_Validation.res
```

- All possible CPUs are present, and their number equals the enabled
  `device_type = "cpu"` nodes (or `nr_cpus=N` when that is lower). A
  `Number of cores ... exceeds configured maximum` message is quoted, it means
  `CONFIG_NR_CPUS` is too small for the board.
- `SMP: Total of N processors activated` reports every present CPU.
- The boot CPU (`Booting Linux on physical CPU`) and every secondary CPU
  (`CPUn: Booted secondary processor`) have a boot record. Each logged MPIDR
  equals the `reg` of the CPU's DT node, and the logged MIDR equals sysfs
  `midr_el1` for online CPUs.
- No bring-up failure is logged before SMP completes, such as `failed to come
  online`, `failed in unknown state`, `will not boot`, a capability conflict or
  CPUs starting in different exception levels. `SANITY CHECK` ID-register
  variations are logged as warnings with the evidence.
- CPUs that are offline when the suite runs are a warning, because hotplug,
  thermal or power management may have taken them down after boot.

The suite SKIPs on non-arm64 targets, with `nosmp`, `maxcpus=0` or a
`maxcpus=N` below the present CPU count (use `CPU_Boot_Online_Validation` for
such a boot), and when the kernel log no longer reaches early boot. It prefers
`journalctl -k -b`, which keeps the boot messages after the dmesg ring buffer
wraps. Evidence is saved under `results/Multi_Core_Boot_Validation/`.
