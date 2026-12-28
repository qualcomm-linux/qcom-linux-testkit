# GPIO_Line_Exclusive_Request_Validation

Validates GPIO line ownership through the character device:

- a held line names its consumer and refuses a second requester with EBUSY,
  and the first holder survives the refused request. Any other error, such as
  EINVAL or EPERM, FAILs;
- a second process holds another line of the same chip at the same time, and
  an edge on that line reaches only its own requester (gpio-sim);
- a released line is reported free and can be requested again;
- a line hogged by an in-kernel consumer refuses user space with EBUSY and
  keeps its level (gpio-sim); on a real chip, a valid line already held by a
  named consumer refuses the request as busy and keeps its consumer.

Lines are held as inputs with edge detection, so nothing is driven.

By default the suite creates its own gpio-sim chip with one hogged line and
removes it afterwards. To use two unused real lines instead, pass
`--chip gpiochipN --lines A,B`. Without gpio-sim and without `--chip`, the
suite selects two lines of one interrupt-controller gpiochip, such as the SoC
TLMM or a PMIC GPIO block, with the same safe-line selection as the GPIO
concurrency suites: unused inputs muxed to the GPIO function and resting at
the level of their pull, whose interrupt is free, and that the board does not
use. Lines named in a pin configuration state, hogged, named in
`gpio-line-names`, referenced by a `gpio`, `gpios`, `*-gpio`, `*-gpios` or
interrupt property of an enabled node, or whose pin mux a device claimed
(`pinctrl/*/pinmux-pins`) are left out, so for example a pulled-up PCIe WAKE#
input is never used. The selection and every left-out line are logged as
`[selection]` lines. The suite checks that the direction, function and pull of
both lines are unchanged afterwards. On real lines the
bundled client holds plain input requests; libgpiod holds them with gpiomon
edge requests. gpiolib
refuses a request for a held line with EBUSY before it calls the driver, so
the held-line check does not touch the line or its owner.

## Prerequisites

- libgpiod tools (`gpiodetect gpioinfo gpioget gpioset gpiomon`), v1 or v2,
  or `python3` for the bundled `Runner/utils/gpio_cdev.py` client used when a
  tool is missing.
- For the default mode, `CONFIG_GPIO_SIM` and configfs. Without them and no
  `--chip`, the automatic real-line selection needs readable pin-controller
  debugfs and `python3` for the bundled client, which reads the runtime device
  tree and probes edge requests, otherwise the suite SKIPs.

## Usage

```sh
./run.sh
# rb3gen2: TLMM is gpiochip4, and its DT does not use lines 77 and 78
./run.sh --chip gpiochip4 --lines 77,78
```

Evidence is written to `./results/GPIO_Line_Exclusive_Request_Validation/run-*`,
and the result to `GPIO_Line_Exclusive_Request_Validation.res`.
