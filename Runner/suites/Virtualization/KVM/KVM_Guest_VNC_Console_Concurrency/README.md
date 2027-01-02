# KVM_Guest_VNC_Console_Concurrency

Several VNC clients on one KVM guest console under the three QEMU share policies: force-shared with overlapping shared clients, connect churn and host CPU load, where an exclusive request is refused and the shared clients keep their sessions; allow-exclusive, where an exclusive client disconnects the shared one; ignore, where the exclusive client is served and the shared one keeps its session.

Level: concurrency. Build: base and overlay. PRD: PR78571.

The expected outcomes are those of QEMU `ui/vnc.c` `protocol_client_init()`:
under `share=force-shared` a client that asks for exclusive access is
disconnected before ServerInit; under `allow-exclusive` (the QEMU default) an
exclusive client disconnects every other client; under `ignore` the shared
flag is ignored. CLIENTS defaults to twice the online CPUs (3 to 8): one asks
for exclusive access, the others hold shared sessions for HOLD_SEC while a
churn worker connects and drops clients and LOAD_WORKERS busy loops run.
That phase starts the VNC server with `connections=CLIENTS+4`, because QEMU
accepts only 32 connections by default and would drop the extra clients. The
shared clients connect one after another (QEMU listens with a backlog of 1,
so a connect burst overflows the kernel accept queue) and start their holds
together once every one has its first update.

## Parameters

| Option | YAML param | Default | Meaning |
|---|---|---|---|
| `--clients` | `CLIENTS` | min(8, max(3, 2 x online CPUs)) | clients in the force-shared phase (one exclusive request, the rest shared) |
| `--hold-sec` | `HOLD_SEC` | 12 | seconds each shared client keeps its session |
| `--load-workers` | `LOAD_WORKERS` | half the online CPUs, at least 1 | host busy-loop workers during the overlap (0 = none) |
| `--kernel` | `GUEST_KERNEL` | unset | boot this guest kernel instead of the built-in console guest |
| `--rootfs` | `GUEST_ROOTFS` | unset | guest initrd (cpio) or raw disk image for GUEST_KERNEL |
| `--cmdline` | `GUEST_CMDLINE` | console=ttyAMA0 earlycon panic=0 | guest kernel command line for GUEST_KERNEL (the marker is appended) |
| `--boot-timeout` | `GUEST_BOOT_TIMEOUT` | 90 | seconds to wait for the guest console marker on serial |
| `--shutdown-timeout` | `SHUTDOWN_TIMEOUT` | 8 | GUEST_KERNEL guests: seconds after system_powerdown (virt GPIO power key) before QMP quit |

## Standalone usage

Copy the repository (or only `Runner/utils` and this folder) to the target and run as root:

```
cd Runner/suites/Virtualization/KVM/KVM_Guest_VNC_Console_Concurrency
./run.sh [options]      # same options as the YAML params above
cat KVM_Guest_VNC_Console_Concurrency.res
```

No LAVA, controller, network or guest image is needed. Every step prints to
stdout; the raw evidence (guest Image, serial log, qemu log, client output) is
kept in `results/KVM_Guest_VNC_Console_Concurrency/`.

## Prerequisites and SKIP conditions

SKIP names the missing item: not root, `python3` (or one of its standard
library modules), `/dev/kvm`, `qemu-system-aarch64` (or `qemu-kvm`), a QEMU
built without VNC support. FAIL when a present provider is unusable: `/dev/kvm`
not a usable device, QEMU without the kvm accelerator, QEMU exiting at start,
the VNC server not accepting clients, the guest never printing its marker,
a guest kernel panic, or QEMU exiting before the test stops it.

## Image applicability

From packaging (meta-qcom-distro): `conf/distro/include/qcom-base.inc` enables
DISTRO_FEATURES `virtualization` and sets
`PACKAGECONFIG:append:pn-qemu = " pixman virtfs vnc-jpeg vnc-sasl"` (QEMU is
built with its VNC server); `qcom-console-image.bb`, which the base
(`qcom-multimedia-image.bb`) and overlay (`qcom-multimedia-proprietary-image.bb`)
images build on, installs `packagegroup-qcom-virtualization` (`qemu` on
aarch64). No recipe ships a guest kernel or initramfs, so the suite brings its
own guest (below). python3 comes from `packagegroup-qcom-test-pkgs`
(`python3-dbus`), which `qcom-multimedia-image.bb` installs.

| Image | Expectation |
|---|---|
| base (Config 1) | qemu with VNC, python3 and /dev/kvm on a KVM-capable boot: run, PASS or FAIL |
| overlay (Config 2) | same as base (same qemu packaging) |
| boards without /dev/kvm (Gunyah or no EL2 boot) | SKIP naming /dev/kvm |
| Debian, Ubuntu, CentOS | portable runner (qemu-system-aarch64 or qemu-kvm, python3 standard library only, python3 through the package provider); not validated on hardware yet |

## Guest

By default the suite writes a 4 KiB arm64 Image into its evidence directory:
the Linux arm64 boot header and a few instructions that enable the PL011 UART
of the QEMU `virt` machine (0x09000000), print one marker line and idle in
`wfi`. QEMU starts paused (`-S`); the serial port is a QEMU text console
(`-chardev vc,logfile=...`) that the VNC server shows, and the same output is
copied to `<tag>.serial` in the evidence directory. `--kernel` (with
`--rootfs`, `--cmdline`) boots your own kernel with the same console wiring
and the marker on its command line instead.
