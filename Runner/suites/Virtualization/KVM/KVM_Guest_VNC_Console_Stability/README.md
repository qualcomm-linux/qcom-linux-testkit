# KVM_Guest_VNC_Console_Stability

Sustained VNC use of a KVM guest console: repeated connect, handshake, full update and disconnect sessions against one guest (ITERATIONS per cycle, optional DURATION), with the guest started and stopped RESTARTS times; every session must return the same framebuffer size, the guest output must be drawn each cycle, QEMU file descriptors must not grow beyond FD_SLACK, every stop must be clean and no QEMU may be left behind.

Level: stability. Build: base and overlay. PRD: PR78571.

VmRSS of QEMU and MemAvailable are printed per cycle for information. BUDGET
(monotonic, default 900 s) bounds the run below the 1200 s LAVA test-shell
timeout: no new session or cycle starts after it, and fewer sessions or
cycles than requested within it is a FAIL.

## Parameters

| Option | YAML param | Default | Meaning |
|---|---|---|---|
| `--iterations` | `ITERATIONS` | 30 | client sessions per guest cycle |
| `--restarts` | `RESTARTS` | 2 | guest start and stop cycles |
| `--duration` | `DURATION` | 0 | keep iterating until this many seconds have passed (0 = ITERATIONS only); must be below BUDGET |
| `--fd-slack` | `FD_SLACK` | 4 | allowed QEMU file descriptor growth over the sessions of a cycle |
| `--budget` | `BUDGET` | 900 | run time budget in seconds (monotonic), kept under the 1200 s test-shell timeout |
| `--update-timeout` | `UPDATE_TIMEOUT` | 30 | seconds to wait for the framebuffer to show the guest output |
| `--kernel` | `GUEST_KERNEL` | unset | boot this guest kernel instead of the built-in console guest |
| `--rootfs` | `GUEST_ROOTFS` | unset | guest initrd (cpio) or raw disk image for GUEST_KERNEL |
| `--cmdline` | `GUEST_CMDLINE` | console=ttyAMA0 earlycon panic=0 | guest kernel command line for GUEST_KERNEL (the marker is appended) |
| `--boot-timeout` | `GUEST_BOOT_TIMEOUT` | 90 | seconds to wait for the guest console marker on serial |
| `--shutdown-timeout` | `SHUTDOWN_TIMEOUT` | 8 | GUEST_KERNEL guests: seconds after system_powerdown (virt GPIO power key) before QMP quit |

## Standalone usage

Copy the repository (or only `Runner/utils` and this folder) to the target and run as root:

```
cd Runner/suites/Virtualization/KVM/KVM_Guest_VNC_Console_Stability
./run.sh [options]      # same options as the YAML params above
cat KVM_Guest_VNC_Console_Stability.res
```

No LAVA, controller, network or guest image is needed. Every step prints to
stdout; the raw evidence (guest Image, serial log, qemu log, client output) is
kept in `results/KVM_Guest_VNC_Console_Stability/`.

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
