# Boot_Args_Oneshot_Validation

Validates that kernel arguments set from Linux apply to the next boot, and
that the boot configuration is restored afterwards. Suites that need an argument
the image does not set (`maxcpus=N`, `memtest=N`, ...) use the same sequence
from `Runner/utils/lib_bootargs.sh`. This suite proves that sequence on each
board and image with a harmless marker argument.

## What it checks

1. **Arm** (`PHASE=arm`): records the boot ID and `/proc/cmdline`, prints the
   loader state, and arms the marker `testkit.oneshot=<boot id prefix>` for the
   next boot. The kernel ignores a module-style parameter that no module claims.
   The result is published as `Boot_Args_Oneshot_Validation_Arm`.
2. **Argument boot** (first `PHASE=verify`): requires a new boot ID and the
   marker on `/proc/cmdline`, prints the booted entry, then restores the boot
   configuration. The result is published as
   `Boot_Args_Oneshot_Validation_Args_Boot`.
3. **Restored boot** (second `PHASE=verify`): requires a new boot ID, a command
   line equal to the baseline, and a boot that did not come from the testkit
   entry. It publishes the verdict as `Boot_Args_Oneshot_Validation`.

Each phase prints every command it runs and the loader state before and after
each change (`[BOOTARGS-CMD]`, `[BOOTARGS-STATE]` lines):

- `/proc/cmdline`;
- the systemd-boot variables (`LoaderInfo`, `LoaderEntrySelected`,
  `LoaderEntryDefault`, `LoaderEntryPreferred`, `LoaderEntrySysFail`,
  `LoaderEntryOneShot`, `LoaderDevicePartUUID`) and the
  Secure Boot state;
- `bootctl status`, the ESP entries and `loader.conf`;
- on OSTree, `ostree admin status` and the loader entries.

## How the arguments are set

The boot path is detected at run time, never from the distribution name.

| Boot path | Detected by | Arm | Restore |
| --- | --- | --- | --- |
| OSTree | `/run/ostree-booted` and `ostree admin instutil set-kargs` | `ostree admin instutil set-kargs --merge --append=ARG` on the default deployment. Its loader entry (the one whose `ostree=` names the booted deployment) must then carry ARG. | `set-kargs` with the entry's arguments minus ARG. The entry's options must then equal the ones before the arm. |
| systemd-boot | `LoaderInfo` names systemd-boot, `LoaderEntrySelected` found on the ESP (or XBOOTLDR) and the partition writable, and Secure Boot off or unsupported when the booted entry is a UKI or an `efi` entry | Writes `loader/entries/testkit-bootargs.conf` beside the booted entry. For a UKI it has `efi /EFI/Linux/<booted UKI>`; for a Type #1 entry it keeps the linux, initrd and devicetree lines. Its `options` are the current command line without `BOOT_IMAGE=` (and without `initrd=`, which the initrd lines add again), plus ARG. Then `bootctl set-oneshot` or an efivarfs `LoaderEntryOneShot` write, checked by readback. When EFI variables cannot be written, `default testkit-bootargs.conf` goes into `loader.conf` (and a `preferred` line is dropped). This is refused when `LoaderEntrySysFail`, `LoaderEntryPreferred` or `LoaderEntryDefault` is set, because systemd-boot picks those before `loader.conf`. | Removes the entry, restores `loader.conf` from the saved copy, and clears a `LoaderEntryOneShot` that is still set |
| GRUB | `grub.cfg` that consumes `next_entry`, `grub-reboot` (or `grub2-reboot`), and `BOOT_IMAGE=` naming the booted kernel | When `grub.cfg` reads BLS entries (`blscfg`, CentOS Stream), it writes `/boot/loader/entries/testkit-bootargs.conf` from the BLS entry that loads the booted kernel. Otherwise (Ubuntu) it appends a copy of the booted menuentry, with its search, linux, initrd and devicetree lines, to `custom.cfg`, which `grub.cfg` sources. The options are the baseline command line without `BOOT_IMAGE=`, plus ARG. Then `grub-reboot testkit-bootargs`, checked in `grub-editenv - list`. | Removes the BLS entry or restores `custom.cfg`, and unsets a `next_entry` that is still set |

`ostree admin kargs edit-in-place` is not used. It only offers
`--append-if-missing`, applies it to every deployment, and cannot delete an
argument
([ot-admin-kargs-builtin-edit-in-place.c](https://github.com/ostreedev/ostree/blob/main/src/ostree/ot-admin-kargs-builtin-edit-in-place.c)).
`set-kargs`
([ot-admin-instutil-builtin-set-kargs.c](https://github.com/ostreedev/ostree/blob/main/src/ostree/ot-admin-instutil-builtin-set-kargs.c))
changes only the first deployment, the one that boots next. A staged or
pending deployment would boot instead, so it is a SKIP.

systemd-stub uses the loader's options for a UKI with an embedded command line
only when Secure Boot is off (`src/boot/stub.c`), so Secure Boot on is a SKIP
when the booted entry is a UKI or an `efi` entry. A Type #1 `linux` entry boots
the kernel EFI stub, which takes the entry options with Secure Boot on too.

With GRUB and BLS entries, `blscfg` sorts the testkit entry by its file name, so
it can come first. When `saved_entry` is empty or numeric (the default is an
index), the arm pins `saved_entry` to the booted entry, and the restore puts it
back.
A booted command line that already sets the same parameter to another value is
a SKIP as well: the image owns that setting.

## Expected results per image

| Image | Boot chain (packaging) | Expected |
| --- | --- | --- |
| Yocto base and overlay (meta-qcom) | systemd-boot ([qcom-common.inc](https://github.com/qualcomm-linux/meta-qcom/blob/master/conf/machine/include/qcom-common.inc) `EFI_PROVIDER ?= "systemd-boot"`) starts the UKI that [esp-qcom-image.bb](https://github.com/qualcomm-linux/meta-qcom/blob/master/recipes-kernel/images/esp-qcom-image.bb) builds | systemd-boot path |
| Yocto catchall (qcom-distro-catchall, OSTree) | OSTree deployments, with loader entries generated by ostree | OSTree path |
| Debian (qcom-deb-images) | systemd-boot Type #1 entry | systemd-boot path |
| Ubuntu (custom.cfg menuentry), CentOS Stream (BLS with blscfg) | GRUB | GRUB path |

## Parameters

| Param | Default | Meaning |
| --- | --- | --- |
| `PHASE` | `check` | `check` validates `--expect` on the current boot and changes nothing. `arm` and `verify` are DESTRUCTIVE. `restore` undoes an armed configuration. `trigger` is the last YAML step. |
| `STATE_DIR` | `/var/lib/testkit/Boot_Args_Oneshot_Validation` | Must survive the reboots. The arm phase FAILs when it is on tmpfs or ramfs (on Yocto, `/var/tmp` is tmpfs). The PR controller passes its own. |
| `BOOT_ARGS` | `auto` | Arguments to arm. `auto` is the marker. |
| `REBOOT_DELAY` | `20` | Seconds between the trigger step returning and the reboot. |
| `REBOOT_CYCLES` | `2` | Fixed: the argument boot, then the restored boot. |

## Running it

The YAML declares `testkit: {reboot: {mode: warm, minutes: 10, cycles: REBOOT_CYCLES}}`.
The PR controller therefore runs it as an isolated job: arm, a login boot,
verify, a login boot, verify. In other workflows, the job needs the same layout:
the arm action (timeout `skip: true`), a login boot without reset, the first
verify action (timeout `skip: true`), a login boot, then the final verify. The
final verify action's `Boot_Args_Oneshot_Validation` result decides the verdict.

Standalone, as root:

```sh
./run.sh --phase arm && ./run.sh --phase trigger
# after the reboot
./run.sh --phase verify && ./run.sh --phase trigger
# after the next reboot
./run.sh --phase verify
```

`./run.sh --phase restore` undoes an armed configuration without rebooting.

Only the `LoaderEntryOneShot` and GRUB `next_entry` selections are consumed
by the boot loader, so they last one boot. The OSTree kargs and the
`loader.conf` `default` fallback persist until the first verify phase
restores them. A target that does not come back to Linux after the arm (or a
job cancelled before the first verify) keeps the arguments on every boot
until `./run.sh --phase restore` runs on its next Linux boot, or the image is
reflashed.
