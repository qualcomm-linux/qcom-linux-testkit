# KVM_QEMU_Guest_Watchdog_Validation

Base build. Boots a KVM guest (`qemu-system-aarch64 -machine virt -cpu host
-enable-kvm`) with an emulated `i6300esb` PCI watchdog. The guest init opens
`/dev/watchdog`, stops feeding it, and QEMU must take the configured watchdog
action within `WDT_TIMEOUT + MARGIN` seconds.

| Action | Pass criterion |
|---|---|
| pause | QMP `WATCHDOG` event with action `pause`; `query-status` reports `watchdog`/`paused`, `running=false` |
| reset | `WATCHDOG` event with action `reset`; guest console marker appears a second time |
| shutdown | `WATCHDOG` event with action `shutdown` and a QMP `POWERDOWN` event (QEMU only requests a guest power-down, as `system_powerdown`) |
| poweroff | `WATCHDOG` event with action `poweroff`; the QEMU process exits with status 0 (`exit(0)` in `watchdog_perform_action`); another status or a signal (its crash stack is printed) FAILs |

The inject-nmi/dump action has no NMI on the arm64 `virt` machine, so it is not
exercised. That is an open gap.

## Standalone usage

```sh
cd Runner/suites/Virtualization/KVM/KVM_QEMU_Guest_Watchdog_Validation
./run.sh [--actions "pause reset shutdown poweroff"] [--wdt-timeout 5] \
         [--margin 30] [--boot-timeout 180] [--kernel /boot/Image] \
         [--initrd guest.cpio] [--memory 256] [--qemu qemu-system-aarch64]
cat KVM_QEMU_Guest_Watchdog_Validation.res
```

The same values are LAVA YAML params (`ACTIONS`, `WDT_TIMEOUT`, `MARGIN`,
`BOOT_TIMEOUT`, `GUEST_KERNEL`, `GUEST_INITRD`, `GUEST_MEM`, `QEMU_BIN`, empty or `auto`
meaning found on `PATH`). Evidence (console, QMP log, QEMU output per action)
is kept in `results/`.

After the guest runs, the host kernel log written since the start is scanned
for fault blocks (`kernel_log_filter_faults`). A block with a `kvm_*` or
`vgic_*` symbol FAILs the suite and its first header is named in the FAIL. Other
fault blocks are printed as not counted.

Without `--initrd`, an uncompressed newc initramfs is built from the target's
`busybox` by `Runner/utils/kvm_initramfs.py`, which also copies the busybox
program interpreter and libraries (no `cpio`, `gzip` or `ldd` needed). Host
directory links such as `/lib -> usr/lib` on a usrmerge image are recreated in
the guest, so its loader finds every library where its search path names it,
and a `/dev/console` node lets loader or init errors reach the guest console.
Its summary line (members, bytes, libraries) is printed. The guest needs the
BusyBox `sh` and `mount` applets. On images that split BusyBox (oe-core
`BUSYBOX_SPLIT_SUID`, `/bin/busybox` -> `busybox.nosuid`) `mount` can be only in
`busybox.suid`, so that binary is copied as `/bin/busybox.mount`; the console
shows `guest busybox: sh from ..., mount from ...`. Without any binary that has
`mount` the suite FAILs, and a mount that fails in the guest
(`WDT_SETUP_FAIL`) is a FAIL, never a SKIP. The guest kernel defaults
to the running kernel's image, a UKI in `/boot/EFI/Linux` included.

## SKIP conditions

No `/dev/kvm` (the kernel was entered at EL1, `kvm [1]: HYP mode not
available`), no QEMU, QEMU without KVM or without the `i6300esb` device, no
guest kernel, or no busybox and no `--initrd`.

The guest init waits up to 15 s for `/dev/watchdog`, with the driver built in
or loaded from the module the built initramfs carries (`WDT_INSMOD rc=N`).
Without it, the guest prints its driver, watchdog class and PCI device state
(`WDT_EVID` lines: the `i6300ESB timer` PCI driver directory, each PCI
vendor:device and its driver, matching `dmesg` lines) and `WDT_DEV_ABSENT`. The suite prints
those lines and the console tail, then:

- FAILs when the guest kernel registers the i6300esb driver (or logs
  `i6300ESB timer ... initialized`), when a staged
  module gives no device, or when the host runs the same kernel with
  the driver (`i6300ESB timer` PCI driver or `/sys/module/i6300esb`; a driver
  the image ships must work in the guest);
- SKIPs only when the guest kernel has no i6300esb driver, no module exists
  under `/lib/modules/$(uname -r)` and the host does not register the driver.
  With a different guest kernel built with `CONFIG_I6300ESB_WDT=m`, pass an
  `--initrd` that carries its modules.

A guest that does not boot or arm the watchdog FAILs and prints its boot lines
(initramfs unpacking, the init it ran) and the console tail. A guest kernel
panic ends the wait at once with the panic line in the FAIL reason.

## Not covered

KPI (action latency table) and the dump action are open gaps. Concurrency and stability are KVM_QEMU_Guest_Watchdog_Concurrency and _Stability.

## Guest kernel discovery

When no raw Image is found the suite also looks for a unified kernel image in `/boot/EFI/Linux/*.efi` (systemd-boot images) and unpacks its `.linux` section with `Runner/utils/kvm_uki_extract.py` before passing it to `qemu -kernel`. The console shows the search and the extraction line.
