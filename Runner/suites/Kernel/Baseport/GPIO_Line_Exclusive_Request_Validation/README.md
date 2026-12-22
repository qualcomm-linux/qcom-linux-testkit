# GPIO_Line_Exclusive_Request_Validation

Validates GPIO line ownership through the character device:

- a held line names its consumer and refuses a second requester, and the first
  holder survives the refused request;
- a second process holds another line of the same chip at the same time, and
  an edge on that line reaches only its own requester (gpio-sim);
- a released line is reported free and can be requested again;
- a line hogged by an in-kernel consumer refuses user space and keeps its level
  (gpio-sim); on a real chip, a valid line already held by a named consumer
  refuses the request as busy and keeps its consumer.

Lines are held as inputs with edge detection, so nothing is driven.

By default the suite creates its own gpio-sim chip with one hogged line and
removes it afterwards. To use two unused real lines instead, pass
`--chip gpiochipN --lines A,B`. Without gpio-sim and without `--chip`, the
suite selects two unused lines of an interrupt-controller gpiochip, such as
the SoC TLMM, that the pin-controller debugfs shows as inputs muxed to the
GPIO function (`func0`) and resting at the level of their pull, and checks
that their direction and pull are unchanged afterwards. On real lines the
bundled client holds plain input requests; libgpiod holds them with gpiomon
edge requests. gpiolib
refuses a request for a held line with EBUSY before it calls the driver, so
the held-line check does not touch the line or its owner.

## Prerequisites

- libgpiod tools (`gpiodetect gpioinfo gpioget gpioset gpiomon`), v1 or v2,
  or `python3` for the bundled `Runner/utils/gpio_cdev.py` client used when a
  tool is missing.
- For the default mode, `CONFIG_GPIO_SIM` and configfs. Without them and no
  `--chip`, the automatically selected real lines need readable pin-controller
  debugfs, otherwise the suite SKIPs.

## Usage

```sh
./run.sh
./run.sh --chip gpiochip0 --lines 120,121
```

Evidence is written to `./results/GPIO_Line_Exclusive_Request_Validation/run-*`,
and the result to `GPIO_Line_Exclusive_Request_Validation.res`.
