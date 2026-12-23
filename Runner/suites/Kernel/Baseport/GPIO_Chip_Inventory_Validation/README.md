# GPIO_Chip_Inventory_Validation

Checks that every enabled device-tree node with `gpio-controller` (TLMM, PMIC
GPIO, LPASS LPI and GPIO expanders) registered a gpiochip. The chip is matched
through `/sys/bus/gpio/devices/gpiochipN/of_node`. For each chip the suite
requires:

- the `/dev/gpiochipN` character device, unless `CONFIG_GPIO_CDEV=n`;
- at least the highest line declared by the node's `gpio-ranges`;
- every `gpio-reserved-ranges` line reported as used, so user space cannot
  request it;
- `gpioinfo` listing every line of the chip.

A controller without a gpiochip is classified from the device created for
its node on any bus:

- bound to a driver, or unbound although a driver matches its modalias, its
  probe is deferred or the kernel log has a probe error for the device: FAIL,
  naming the device, driver, deferred reason or probe message;
- unbound, no kernel driver matches its modalias and the kernel log has no
  probe error for it (the DT describes hardware this kernel does not
  support): SKIP for that controller. An empty modalias lookup alone is not
  enough, because BusyBox `modprobe` without `-R` or a kernel without modules
  also gives one;
- no device at all, because its parent bus did not enumerate it (for example
  an absent PCIe or I2C device): SKIP for that controller.

A skipped controller does not fail the test when the other controllers pass.

No line is requested or reconfigured.

## Prerequisites

- Runtime device tree. Targets without one SKIP.
- Line counts come from libgpiod `gpiodetect`, or else from gpiolib debugfs
  (`/sys/kernel/debug/gpio`). The line info and reserved-line checks use the
  libgpiod tools (`libgpiod-tools` on Yocto, `gpiod` on Debian/Ubuntu) or,
  when they are not installed, the bundled `Runner/utils/gpio_cdev.py` client
  of the same character-device ioctls, which needs `python3`. Without either,
  those checks are logged as skipped. No packages are installed.

## Usage

```sh
./run.sh
./run.sh --ignore-compatible 'qcom,.*-lpass-lpi-pinctrl'
```

`--ignore-compatible` reports matching controllers without requiring a
gpiochip, for controllers intentionally left without a driver.

Evidence is written to `./results/GPIO_Chip_Inventory_Validation/run-*`, and
the result to `GPIO_Chip_Inventory_Validation.res`.
