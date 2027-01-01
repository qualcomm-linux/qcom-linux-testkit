# KVM_QEMU_Guest_Watchdog_Stability

Base build. Shares the guest and initramfs helpers with
KVM_QEMU_Guest_Watchdog_Validation (`Runner/utils/lib_kvm_guest_watchdog.sh`).
It does not read QMP: a cycle is counted from the guest console, as a new
`WDT_GUEST_BOOT` and `WDT_ARMED` pair after the watchdog was left unfed. The
action itself is checked per QMP event by the Validation suite.

One guest with the `reset` action is left to be reset by its watchdog `CYCLES`
times in a row (default 3). Each cycle must show a new guest boot and a new
watchdog arm within `WDT_TIMEOUT + MARGIN + BOOT_TIMEOUT` seconds, QEMU must
stay alive, and the QEMU process's open descriptors must not grow beyond 2 over the first cycle, its RSS must stay within a quarter of the guest memory over the first cycle, and exactly one QEMU process may serve the guest.

## Standalone usage

```sh
./run.sh [--cycles 3] [--wdt-timeout 5] [--margin 30] [--boot-timeout 180] \
         [--kernel /boot/Image] [--initrd FILE] [--memory 256] [--qemu BIN]
cat KVM_QEMU_Guest_Watchdog_Stability.res
```

YAML params: `CYCLES`, `WDT_TIMEOUT`, `MARGIN`, `BOOT_TIMEOUT`, `GUEST_KERNEL`,
`GUEST_INITRD`, `GUEST_MEM`, `QEMU_BIN` (empty or `auto`: found on `PATH`; a named binary that is missing or not executable FAILs).

## SKIP conditions

Same as KVM_QEMU_Guest_Watchdog_Validation.

## Guest kernel discovery

When no raw Image is found the suite also looks for a unified kernel image in `/boot/EFI/Linux/*.efi` (systemd-boot images) and unpacks its `.linux` section with `Runner/utils/kvm_uki_extract.py` before passing it to `qemu -kernel`. The console shows the search and the extraction line.
