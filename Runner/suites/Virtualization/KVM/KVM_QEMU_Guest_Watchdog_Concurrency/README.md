# KVM_QEMU_Guest_Watchdog_Concurrency

Base build. Shares helpers with KVM_QEMU_Guest_Watchdog_Validation
(`Runner/utils/lib_kvm_guest_watchdog.sh`, `kvm_qmp_watchdog_client.py`).

Boots `GUESTS` (default 2, capped by `nproc`) KVM guests at the same time,
each with its own i6300esb and its own watchdog action (cycled over `ACTIONS`).
With the default `GUESTS=2`, only the first two actions (`pause` and `reset`)
run at the same time; pass `--guests 4` to run all four.
Every guest has its own QMP socket and console; each must see exactly its own
action (a paused guest must not affect the others) and the host kernel must
log no KVM fault in the window.

## Standalone usage

```sh
./run.sh [--guests 2] [--actions "pause reset poweroff shutdown"] \
         [--wdt-timeout 5] [--margin 30] [--boot-timeout 180] \
         [--kernel /boot/Image] [--initrd FILE] [--memory 256] [--qemu BIN]
cat KVM_QEMU_Guest_Watchdog_Concurrency.res
```

YAML params: `GUESTS`, `ACTIONS`, `WDT_TIMEOUT`, `MARGIN`, `BOOT_TIMEOUT`,
`GUEST_KERNEL`, `GUEST_INITRD`, `GUEST_MEM`, `QEMU_BIN` (empty or `auto`: found on `PATH`; a named binary that is missing or not executable FAILs).

## SKIP conditions

Same as KVM_QEMU_Guest_Watchdog_Validation: no KVM, QEMU, i6300esb device,
guest kernel or busybox without `--initrd`, or a guest kernel with no i6300esb
driver at all (see the Validation README for when a missing `/dev/watchdog`
FAILs instead). All guests share one kernel and initrd, so a skip of only some
guests FAILs.

## Guest kernel discovery

When no raw Image is found the suite also looks for a unified kernel image in `/boot/EFI/Linux/*.efi` (systemd-boot images) and unpacks its `.linux` section with `Runner/utils/kvm_uki_extract.py` before passing it to `qemu -kernel`. The console shows the search and the extraction line.
