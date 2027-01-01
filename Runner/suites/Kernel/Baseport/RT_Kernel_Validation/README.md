# PREEMPT_RT kernel validation

Covers PR81103 (support for the RT kernel). The suite confirms that the
booted kernel is a working PREEMPT_RT kernel, not just one with an `-rt`
release name, and that the RT tuning requested on the kernel command line
took effect. Latency is measured by the RT-tests suites, such as
`Kernel/RT-tests/Cyclictest`.

## Usage

```sh
cd Runner/suites/Kernel/Baseport/RT_Kernel_Validation
./run.sh [--required 0|1]
cat RT_Kernel_Validation.res
```

`--required 1` reports FAIL instead of SKIP when the kernel is not
PREEMPT_RT. In LAVA, set the `REQUIRED` parameter. meta-qcom builds an RT
kernel with the `linux-qcom-rt` or `linux-qcom-next-rt` provider
(`ci/linux-qcom-rt-6.18.yml`, `ci/linux-qcom-next-rt.yml`); the testkit
workflow selects it with a `*_linux-qcom-rt-6.18` distro.

## Checks

- Identity: `CONFIG_PREEMPT_RT=y` in the running configuration and the
  `PREEMPT_RT` tag in `uname -v` must agree. `/sys/kernel/realtime` must read
  1 when present; it exists only with the out-of-tree RT patch set. A kernel
  with none of these SKIPs.
- Forced interrupt threading: every online CPU has a `ktimers/<cpu>` thread,
  which the kernel creates only with forced threading. `irq/<n>-<name>`
  handler threads also exist without it, so they are only mapped to the
  numbered `/proc/interrupts` rows and logged (`irq-threads.txt`); a kernel
  with none FAILs.
- RT tuning arguments on `/proc/cmdline`, each checked only when present:
  - `isolcpus` (domain isolation): the CPUs appear in
    `/sys/devices/system/cpu/isolated`
  - `nohz_full`: the CPUs appear in `/sys/devices/system/cpu/nohz_full`

    For `isolcpus` and `nohz_full`, boot CPU 0 is not expected even when
    listed: the kernel parses these arguments before the secondary CPUs are
    present, keeps the boot CPU for housekeeping and logs "using boot CPU"
    (and, for `nohz_full`, "Clearing 0 from nohz_full range"). A list that
    holds only CPU 0 is a SKIP, since nothing is left to verify.
  - `rcu_nocbs`: each CPU has an `rcuop/<cpu>` or `rcuos/<cpu>` offload thread
  - `irqaffinity`: `/proc/irq/default_smp_affinity` matches, plus the boot CPU
  - `rcupdate.rcu_expedited`: `/sys/kernel/rcu_expedited` matches
  - `cpuidle.off=1`: cpuidle is off and no CPU idle state is registered

  meta-qcom adds these on machines that set `QCOM_RT_CPU` and the related
  variables (for example iq-9075-evk, iq-8275-evk and qcs9100-ride-sx).
- The kernel log must have no "sleeping function called from invalid
  context", "scheduling while atomic" or preemptible `smp_processor_id()`
  or `__this_cpu_*()` bug. The kernel always reports scheduling while
  atomic. The sleeping report needs `CONFIG_DEBUG_ATOMIC_SLEEP` and the
  per-CPU reports need `CONFIG_DEBUG_PREEMPT`, so the PASS message names
  the reports this kernel could not produce. The check uses `scan_dmesg_errors`: each bug is kept
  with its whole block (`in_atomic()`, `preempt_count` and the call trace)
  in `kernel/dmesg_errors.log` and printed to the console as `[DMESG-ERROR]`
  and `[DMESG-FAULT]` lines (up to `DMESG_SCAN_PRINT_MAX`, default 50, per class). When `dmesg` is unreadable the check reports a warning instead of
  a verdict, and when the ring buffer no longer reaches early boot it warns
  that early-boot bugs were not checked.

RT throttling (`sched_rt_runtime_us`), `CONFIG_RCU_NOCB_CPU` and
`CONFIG_RCU_BOOST` are reported only. Evidence, including the task list and
kernel log snapshot, is written under `results/RT_Kernel_Validation/` in the current
directory.
