# GPIO_Line_Config_Validation

Validates GPIO line configuration through the character device:

- an input read follows the external level, and active-low inverts it;
- a requested pull-up bias reads 1 and a pull-down bias reads 0;
- output value and active-low give the expected physical level;
- a released line is reported free;
- edge detection delivers a rising then a falling event.

By default the suite creates its own gpio-sim chip through configfs. The
simulated `pull` and `value` attributes provide the external stimulus and
observe driven levels. The chip is removed afterwards, along with the module
and configfs mount if the test added them. gpio-sim exercises gpiolib and the
character device, not a pin-controller driver.

A real line, for example a TLMM pin, is used when selected with
`--chip gpiochipN --line OFFSET`. Without gpio-sim and without `--chip`, the
suite selects an unused line of an interrupt-controller gpiochip, such as the
SoC TLMM, that the pin-controller debugfs shows as an input muxed to the GPIO
function (`func0`) and resting at the level of its pull-up or pull-down, so
nothing external drives it, and whose interrupt accepts an edge-detection
request, so no driver already uses it as an interrupt line. Candidates refused
for that reason are listed in `edge-rejected.log` with the owning driver. The
requests leave such a pin as it is, so on that
line `--set-bias 1` and `--drive-output 1` are reported as SKIP. Pin
controllers without interrupts, such as LPASS LPI, are not used, because
their input requests rewrite the pull. On a real line:

- the line must be unused; input reads and the edge request confirm that the
  requests are accepted, not the external level;
- the initial direction, level and pull are read from the pin-controller
  debugfs (`/sys/kernel/debug/gpio`) and restored when the test exits. If they
  cannot be read, only a line that is already an input is used, otherwise the
  suite SKIPs. A state that is not restored FAILs the test;
- bias requests run only with `--set-bias 1`, on a line that is not connected,
  because the checks expect it to follow the internal pull. A line with a
  keeper is skipped, because a line request cannot restore it;
- output drive runs only with `--drive-output 1`, and the level is confirmed
  through the pin-controller debugfs state (`out high`/`out low`);
- `--set-bias 1` and `--drive-output 1` need the debugfs state to restore the
  line, otherwise the suite SKIPs;
- event delivery needs an external stimulus, so on a real line only the edge
  request is validated.

## Prerequisites

- libgpiod tools (`gpiodetect gpioinfo gpioget gpioset gpiomon`): v1 and v2
  command lines are detected from the tool's help. When a tool is missing, the
  bundled `Runner/utils/gpio_cdev.py` client makes the same GPIO v2 ioctl
  requests and needs `python3`. Without either, the suite SKIPs.
- For the default mode, `CONFIG_GPIO_SIM` (built in or as a module) and
  configfs. Without gpio-sim and no `--chip`, the automatically selected real
  line needs readable pin-controller debugfs, otherwise the suite SKIPs.

## Usage

```sh
./run.sh
./run.sh --chip gpiochip0 --line 120
./run.sh --chip gpiochip0 --line 120 --set-bias 1 --drive-output 1
```

Evidence is written to `./results/GPIO_Line_Config_Validation/run-*`, and the
result to `GPIO_Line_Config_Validation.res`.
