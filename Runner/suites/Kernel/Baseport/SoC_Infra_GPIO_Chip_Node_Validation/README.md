Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
SPDX-License-Identifier: BSD-3-Clause

# SoC_Infra_GPIO_Chip_Node_Validation

Registration smoke test for the GPIO chip. It checks that the expected GPIO chip,
`gpiochip0` by default, is listed in the debugfs gpio file
(`/sys/kernel/debug/gpio`), the same file that `cat /sys/kernel/debug/gpio` shows.

## Coverage

This is registration smoke coverage. It catches:

- the expected chip missing from the debugfs gpio file;
- a debugfs gpio file that exists but cannot be read or is empty, which means no
  GPIO chip is registered.

It does not verify that the chip is the SoC pin controller, that its line count is
right, that a line can be requested or driven, or that the character device
works. The `/sys/bus/gpio/devices/<chip>` and `/dev/<chip>` entries are logged for
diagnosis only and do not change the verdict, because the character device needs
`CONFIG_GPIO_CDEV`. Use `GPIO_Chip_Inventory_Validation` to check every
device-tree GPIO controller against its registered chip.

Chips are numbered in the order the kernel registers them. `gpiochip0` is the first
one, and it is not always the SoC pin controller: on some boards it is a PMIC GPIO
chip and the SoC pin controller has a higher number. Set `EXPECTED_GPIOCHIP` for a
different chip.

## Prerequisites

- Root access, because debugfs is readable by root only.
- debugfs mounted at `/sys/kernel/debug` (or `/debug`), which needs
  `CONFIG_DEBUG_FS`. The test does not mount it. debugfs is optional on production
  images, so the test skips when it is not available.
- Base utilities: `cat`, `grep`. The shared package recovery runs when the image
  allows it, and the test skips when a utility is still missing.

The test only reads files. It changes no module, service, mount or setting, so
there is nothing to clean up on the device.

## Usage

```sh
cd Runner
./run-test.sh SoC_Infra_GPIO_Chip_Node_Validation
```

It can also be run directly:

```sh
cd Runner/suites/Kernel/Baseport/SoC_Infra_GPIO_Chip_Node_Validation
./run.sh
```

| Variable | Default | Meaning |
|---|---|---|
| `EXPECTED_GPIOCHIP` | `gpiochip0` | The chip that must be listed. Only the form `gpiochip<number>` is accepted, any other value fails the test. |

```sh
EXPECTED_GPIOCHIP=gpiochip4 ./run.sh
```

## Format of the debugfs file

Each chip starts with a header line at the beginning of a line, followed by one
line per GPIO. The test matches the chip name followed by a colon, for example
`gpiochip0:`, and ignores the rest of the header, because it differs between
kernel versions:

```
gpiochip0: GPIOs 0-175, parent: platform/<device>, <label>:     (older kernels)
gpiochip0: 12 GPIOs, parent: platform/<device>, <label>:        (newer kernels)
```

## Results

| Condition | Result |
|---|---|
| `EXPECTED_GPIOCHIP` is not of the form `gpiochip<number>` | FAIL |
| debugfs is not mounted or not readable, the gpio file does not exist, or it is not readable | SKIP |
| The gpio file cannot be read, or it is empty | FAIL |
| The expected chip is not listed | FAIL |
| The expected chip is listed | PASS |
| `cat` or `grep` is missing | SKIP |

An unavailable interface is a SKIP and never a PASS. A missing chip while the
interface works is a FAIL.

## Results and logs

All files are written to the directory the test is started from. That is the suite
directory when the test runs through `run-test.sh`, the LAVA definition, or
`./run.sh` inside the suite directory:

| File | Content |
|---|---|
| `SoC_Infra_GPIO_Chip_Node_Validation.res` | Final verdict: `PASS`, `FAIL` or `SKIP` |
| `gpio_debugfs.log` | Copy of the debugfs gpio file as read by the test |
| `gpio_chips.log` | The chip header lines of that copy, one per chip |
| `gpio_debugfs_read_error.log` | Error output of reading the gpio file, empty when the read worked |
| `SoC_Infra_GPIO_Chip_Node_Validation_stdout_<time>.log` | Captured console output of the run |
