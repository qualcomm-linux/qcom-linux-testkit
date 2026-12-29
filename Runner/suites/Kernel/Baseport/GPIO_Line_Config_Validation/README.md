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
suite selects one line with the safe-line selection of the GPIO concurrency
suites: an unused input of an interrupt-controller gpiochip (SoC TLMM or a
PMIC GPIO block) that the pin-controller debugfs shows muxed to the GPIO
function and resting at the level of its pull, whose interrupt accepts an
edge request, and that the board does not use. Lines named in a pin
configuration state, hogged, named in `gpio-line-names`, referenced by a
`gpio`, `gpios`, `*-gpio`, `*-gpios` or interrupt property of an enabled node,
or whose pin mux a device claimed (`pinctrl/*/pinmux-pins`) are left out, so
for example a pulled-up PCIe WAKE# input is never used. Every chip and
left-out line is logged as a `[selection]` line. On that line:

- the plain input read must equal the level the pin controller reports in
  debugfs (`in high` -> 1), and the active-low read its inverse;
- one `gpio_cdev cycle` reconfigures it at its resting level and reads it back
  after every step: the bias that holds it (not for a PMIC pull-up current,
  reported as SKIP), active-low, both-edge detection with no queued event,
  then release;
- the edge request must request the line's interrupt, labelled with the
  request consumer in `/proc/interrupts`, deliver no event for 1 s and free
  the interrupt on release;
- direction, function and pull must be unchanged at the end;
- output drive and opposite-bias requests change the pin and are reported as
  SKIP. `--set-bias 1` and `--drive-output 1` are not used on this line.

Pin controllers without interrupts, such as LPASS LPI, are not used, because
their input requests rewrite the pull. On a line given with `--chip` and
`--line`:

- the line must be unused; the plain input read is compared with the
  pin-controller debugfs level when it is readable, otherwise that check is a
  SKIP;
- the initial direction, level and pull are read from the pin-controller
  debugfs (`/sys/kernel/debug/gpio`) and restored when the test exits. If they
  cannot be read, only a line that is already an input is used, otherwise the
  suite SKIPs. A state that is not restored FAILs the test;
- bias requests run only with `--set-bias 1`, on a line that is not connected,
  because the checks expect it to follow the internal pull. A line with a
  keeper is skipped, because a line request cannot restore it;
- output drive runs only with `--drive-output 1`, and the level is confirmed
  through the pin-controller debugfs state (`out high`/`out low`);
- `--set-bias 1` and `--drive-output 1` are refused with a SKIP that names
  the use on a line that the board uses as described above, or when that
  cannot be checked or the debugfs state needed to restore the line is
  unreadable. `--allow-board-lines 1` overrides the board-use refusal. It is
  unsafe: the requests change the pin of a connected device, so only use it
  when you know that the device tolerates them. Without `--set-bias 1` and
  `--drive-output 1` the bias and output checks are reported as SKIP;
- the edge request is checked through `/proc/interrupts` as above; event
  delivery needs an external stimulus and is reported as SKIP.

## Prerequisites

- libgpiod tools (`gpiodetect gpioinfo gpioget gpioset gpiomon`): v1 and v2
  command lines are detected from the tool's help. When a tool is missing, the
  bundled `Runner/utils/gpio_cdev.py` client makes the same GPIO v2 ioctl
  requests and needs `python3`. Without either, the suite SKIPs.
- For the default mode, `CONFIG_GPIO_SIM` (built in or as a module) and
  configfs. Without gpio-sim and no `--chip`, the automatic real-line
  selection needs readable pin-controller debugfs and `python3` for the
  bundled client, which reads the runtime device tree, probes edge requests
  and runs the resting-level cycle, otherwise the suite SKIPs.

## Usage

```sh
./run.sh
# rb3gen2: TLMM is gpiochip4, and its DT does not use line 77
./run.sh --chip gpiochip4 --line 77
./run.sh --chip gpiochip4 --line 77 --set-bias 1 --drive-output 1
```

Evidence is written to `./results/GPIO_Line_Config_Validation/run-*`, and the
result to `GPIO_Line_Config_Validation.res`.
