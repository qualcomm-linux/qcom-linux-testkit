# SELinux_Mode_Stability

## Purpose

Re-checks ITERATIONS times (or for DURATION seconds, one check per second): the running mode stays the same, getenforce exits 0 and reports it every time, the kernel's policy change sequence (the `policyload` field of `/sys/fs/selinux/status`; it grows at every policy load or boolean commit and stays 0 until the first change after the status page was created) does not move, and this shell's open file descriptors stay stable. AVC line counts before and after are logged. Durations use the monotonic clock.

Level: stability. Requirements: PR77283, PR79824, PR79894.

## Image matrix (from packaging)

| Image | SELinux | Expected result |
| --- | --- | --- |
| Yocto `qcom-distro-catchall` (lab: `distro=qcom-distro-catchall`) | enforcing: [`qcom-distro-catchall.conf`](https://github.com/qualcomm-linux/meta-qcom-distro/blob/330e65edac8a1bf652fa56435ba6de53128d28e2/conf/distro/qcom-distro-catchall.conf) requires [`qcom-distro-selinux.inc`](https://github.com/qualcomm-linux/meta-qcom-distro/blob/330e65edac8a1bf652fa56435ba6de53128d28e2/conf/distro/include/qcom-distro-selinux.inc) (`DISTRO_FEATURES selinux`, `packagegroup-core-selinux`, `DEFAULT_ENFORCING ?= "enforcing"`); meta-qcom adds `linux-yocto_selinux.inc` to every linux-qcom kernel ([`linux-qcom%.bbappend`](https://github.com/qualcomm-linux/meta-qcom/blob/8221adce7053d7a8decb2d9a38c22222236965ba/dynamic-recipes/meta-selinux/recipes-kernel/linux/linux-qcom%25.bbappend)) | runs: PASS or FAIL |
| Yocto `qcom-distro-selinux` | enforcing, same include ([`qcom-distro-selinux.conf`](https://github.com/qualcomm-linux/meta-qcom-distro/blob/330e65edac8a1bf652fa56435ba6de53128d28e2/conf/distro/qcom-distro-selinux.conf)) | runs: PASS or FAIL |
| Yocto default `qcom-distro` (base, overlay) | not enabled: [`qcom-distro.conf`](https://github.com/qualcomm-linux/meta-qcom-distro/blob/330e65edac8a1bf652fa56435ba6de53128d28e2/conf/distro/qcom-distro.conf) requires only `qcom-base.inc` | SKIP with evidence |
| Debian (qcom-deb-images) | not enabled: "SELinux support compiled in, but disabled by default" (https://wiki.debian.org/SELinux); AppArmor is the default (https://wiki.debian.org/AppArmor/HowToUse) | SKIP with evidence |
| Ubuntu (qcom-distro-images) | not enabled; Ubuntu uses AppArmor (https://documentation.ubuntu.com/server/how-to/security/apparmor/); LAVA job 772333: lsm list `capability`, no selinuxfs, no `/etc/selinux/config` | SKIP with evidence |
| CentOS Stream (rpm-images kiwi) | not enabled: [`kiwi/config.xml`](https://github.com/qualcomm-linux/rpm-images/blob/c08337c6f90ecc0106475c67757126cd9ad12389/kiwi/config.xml) installs no `selinux-policy` package and the kernel built from [`kernel-configs`](https://github.com/qualcomm-linux/rpm-images/blob/c08337c6f90ecc0106475c67757126cd9ad12389/kernel-configs) has `CONFIG_SECURITY_SELINUX` unset (LAVA job 772907) | SKIP with evidence |

The overlay image adds multimedia packages only; SELinux follows the distro.

## Expected mode (no per-mode YAML)

`--expected-mode auto` (the default, YAML `EXPECTED_MODE: "auto"`) reads the
mode from the image:

1. `selinux=0` on the kernel command line of a kernel with
   `CONFIG_SECURITY_SELINUX=y` and `CONFIG_SECURITY_SELINUX_BOOTPARAM=y`
   declares SELinux disabled (security/selinux/hooks.c `selinux_enabled_setup`).
2. `/etc/selinux/config` `SELINUX=` declares `enforcing`, `permissive` or
   `disabled` (libselinux `selinux_init_load_policy` applies it at boot);
   `enforcing=0|1` on the command line takes precedence; an `lsm=` list
   without `selinux` disables it.
3. No declaration, no loaded policy and no policy store under `/etc/selinux`:
   the image does not enable SELinux and the suite SKIPs. It never PASSes there.

The running state comes from `/sys/fs/selinux/enforce` with a loaded policy
(`/sys/fs/selinux/class` populated), then the LSM list and `/proc/filesystems`.
An explicit `--expected-mode enforcing|permissive` FAILs on an image without
SELinux.

## Parameters

| YAML param | Default | Meaning |
| --- | --- | --- |
| `EXPECTED_MODE` | `auto` | auto (from the image), enforcing or permissive |
| `ITERATIONS` | `50` | re-checks when DURATION is 0 |
| `DURATION` | `0` | seconds to run instead of ITERATIONS |

## YAML

- `SELinux_Mode_Stability.yaml` (one YAML; the expected mode comes from the image)

## Verdicts

PASS: all checks stable. FAIL: the mode, the policy change sequence or the descriptor count changed; getenforce is missing, exits non-zero, prints no mode or disagrees; or the running mode is not the declared one.

## SKIP conditions

The image does not enable SELinux, or declares it disabled and runs no policy (nothing to measure). A declared or requested disabled state with a policy in force is a FAIL. The SKIP line carries the evidence and the packaging citation.

## Standalone usage

```sh
cd Runner/suites/System/SELinux_Mode_Stability
./run.sh --help
./run.sh
cat SELinux_Mode_Stability.res
```

The runner needs only the testkit `Runner` tree on the target; there is no
LAVA dependency. Every step, the evidence values and the decisive line are
printed on stdout. Result: `SELinux_Mode_Stability.res`, diagnostics under `results/SELinux_Mode_Stability`.

Host regression cases with fixtures for every image state (absent, enforcing,
permissive, declared disabled and negative cases): `tests/selinux_runners.sh`.

## Limits

Read-only: the suite never changes the SELinux mode (no `setenforce`), labels
or policy. Switching modes is a separate destructive use case, not covered here.
