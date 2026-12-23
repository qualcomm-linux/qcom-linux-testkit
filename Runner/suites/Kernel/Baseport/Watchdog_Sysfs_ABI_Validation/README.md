# Watchdog_Sysfs_ABI_Validation

Validates the watchdog class sysfs ABI of every `/sys/class/watchdog/watchdogN`.
The device node is never opened, so nothing is armed and no reset can occur.

Per watchdog it reads and prints every attribute and asserts:

- `identity` is non-empty, `nowayout` is 0 or 1, `fw_version` is a number and
  `state` is active or inactive;
- `options` is hexadecimal with `WDIOF_KEEPALIVEPING` (0x8000) and
  `WDIOF_MAGICCLOSE` (0x0100), and every `bootstatus` bit is in `options`;
- `timeout`, `min_timeout` and `max_timeout` are numbers, `timeout` is positive
  and within `min_timeout` and a non-zero `max_timeout`, and `min_timeout` is not
  above a non-zero `max_timeout` (`max_timeout` is 0 for sbsa_gwdt);
- `pretimeout` exists exactly when `options` has `WDIOF_PRETIMEOUT` or the kernel
  has `CONFIG_WATCHDOG_HRTIMER_PRETIMEOUT`, and is 0 or below `timeout`;
- `timeleft`, when present, is a number not above `timeout`, and `status` is
  hexadecimal;
- `/dev/watchdogN` exists;
- writing the invalid value 2 to `nowayout` fails with `Invalid argument` and
  leaves it unchanged. The suite never writes 1, which cannot be undone.

New watchdog kernel errors or faults logged during the run FAIL. When the
kernel log cannot be read, that check records SKIP with the access status and
the attribute verdict stands.

Usage: `./run.sh [--help]`. Unknown options publish FAIL.

Prerequisites: `CONFIG_WATCHDOG_SYSFS` (a watchdog directory without attributes
FAILs naming it) and root for the `nowayout` write, which records SKIP otherwise.
Base build is sufficient.

When no watchdog is registered:

- SKIP without a runtime device tree (`/sys/firmware/devicetree/base` or
  `/proc/device-tree`): watchdog presence cannot be derived;
- SKIP when the device tree enables no `qcom,kpss-wdt`, `qcom,kpss-timer`,
  `qcom,scss-timer`, `qcom,apss-wdt-ipq*` or `arm,sbsa-gwdt` node. Nodes with
  status `reserved` belong to the hypervisor (Gunyah then provides `gunyah-wdt`)
  and are ignored;
- otherwise FAIL with each node, its compatibles and the driver binding, and the
  reason for its driver, `qcom_wdt` (`CONFIG_QCOM_WDT`) or `sbsa_gwdt`
  (`CONFIG_ARM_SBSA_WATCHDOG`): the configuration disables it, the image has no
  module for it, modprobe failed, it was not autoloaded (loading it now
  registered a watchdog, and it stays loaded), or its probe failed, with the
  kernel log message.

Watchdog_Keepalive_MagicClose covers arming, keepalive and the magic close, and
Watchdog_Userspace_Keepalive a watchdog that userspace holds open.
