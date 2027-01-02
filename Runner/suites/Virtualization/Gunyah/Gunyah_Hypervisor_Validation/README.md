# Gunyah_Hypervisor_Validation

Checks that Linux runs correctly as a guest of the Gunyah hypervisor, the
firmware configuration on boards where Linux does not own EL2:

1. Boot exception level and KVM exclusivity: the kernel log line
   `CPU: All CPU(s) started at EL1` (arch/arm64/kernel/smp.c), or
   `kvm [n]: HYP mode not available` when that line has rotated out, and no
   `/dev/kvm`, because Gunyah owns EL2. The boot log is read from the journal,
   or from the ring buffer when the journal does not reach the boot banner.
2. Gunyah watchdog: when qcom_scm detects the Gunyah hypervisor UUID and the
   DT has no available `qcom,kpss-wdt` or `arm,sbsa-gwdt` node, it registers
   the `gunyah-wdt` platform device (drivers/firmware/qcom/qcom_scm.c). The
   device must be bound to the `gunyah-wdt` driver (CONFIG_GUNYAH_WATCHDOG)
   and register a watchdog with identity `Gunyah Watchdog`. The watchdog is
   only inspected through sysfs, never opened, because systemd may own it.
   An unbound device on a kernel whose readable config has
   CONFIG_GUNYAH_WATCHDOG absent or `n` is reported as not judged (driver not
   built).
   Arming, keepalive and timeout behaviour of the registered watchdog,
   gunyah-wdt included, is covered by the Kernel/Baseport/Watchdog_* suites.
3. Kernel log: no Gunyah or resource-manager error lines (annotated scan
   through `scan_dmesg_errors`, printed to the console).

The board is identified as a Gunyah guest from the `gunyah-wdt` device, an
enabled reserved-memory node named `gunyah*` (for example `gunyah-hyp@...` or
`gunyah-md@...`), a DT node with a `gunyah` compatible, or the
`arm-pv: using stolen time PV` boot line (arch/arm64/kernel/paravirt.c,
printed only when a hypervisor provides stolen time) on a Qualcomm SCM
platform. Each item found or rejected is printed. The stolen-time line is not
Gunyah-specific, so when it is the only evidence the watchdog check is
reported as not judged instead of failing.

The Gunyah VM manager (`/dev/gunyah`, CONFIG_GUNYAH) is not part of the
qualcomm-linux kernel branches yet, so creating and running guest VMs is not
covered here; the suite only reports whether the node exists.

## Standalone usage

```sh
cd Runner/suites/Virtualization/Gunyah/Gunyah_Hypervisor_Validation
./run.sh
cat Gunyah_Hypervisor_Validation.res
```

Copy `run.sh` with `Runner/utils` and `Runner/init_env` to the target; no LAVA,
controller or network is needed. The saved boot log and the kernel-log scan
artifacts are written under `./results/` in the current directory.

## Options

None.

## Result

- PASS: every check that applies passed.
- SKIP: the target is not arm64; Linux booted at EL2 (the line is quoted, KVM
  host), or the boot-EL line is gone and `/dev/kvm` exists (KVM host); the
  board shows no hypervisor-guest evidence (all sources named in the reason);
  or the boot-EL line is gone on a Gunyah guest, so the EL1 claim could not be
  checked (the other checks still run and any FAIL is kept).
- FAIL: CPUs booted at inconsistent exception levels, `/dev/kvm` exists after
  an EL1 boot, the Gunyah watchdog path is broken (the reason names the sysfs path
  or value), or a Gunyah kernel-log error line was counted (the first one is
  quoted).

Applies to the Yocto base and overlay images alike (the checks use only the
kernel, device tree and sysfs). The outcome depends on the board firmware:
boards that hand EL2 to Linux SKIP.
