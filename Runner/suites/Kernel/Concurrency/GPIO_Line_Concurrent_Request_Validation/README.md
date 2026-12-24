# GPIO_Line_Concurrent_Request_Validation

Validates concurrent GPIO character-device clients on real lines:

1. Distinct lines reconfigured at the same time: up to `--workers` processes,
   started together, each run `--cycles` request, reconfigure and release
   cycles on its own line. A cycle requests the line as an input, repeats the
   bias that holds it, reads it with active-low, enables and disables edge
   detection, drives its resting level as an output (only with
   `--drive-output 1`, otherwise reported as SKIP) and releases it. Every read
   must match the resting level, the line must report this consumer while
   held and be free after release, and the workers must leave no file
   descriptor open. The scenario runs twice: first with all workers on lines
   of the pin controller with the most safe lines, so they contend on the
   same `gpio_device` and register path, then with lines spread over the
   controllers. All workers must run at the same time for at least half of
   the quickest worker's run, otherwise they did not contend and the scenario
   FAILs.
2. Contention: `--racers` processes request the same line at once,
   `--race-rounds` times. gpiolib grants a line once (`gpiod_request_commit`
   returns `-EBUSY` for a requested line), so exactly one must win and every
   other one must fail with `EBUSY` while the winner holds the line.
3. Concurrent edge watchers: one process per line holds edge detection for
   `--watch-seconds`. Each must hold its interrupt (listed under the client's
   consumer name in `/proc/interrupts`), see no event on its resting line and
   free the interrupt on release.
4. Mixed load: edge watchers, reconfiguration workers and contenders run at
   the same time on different lines of the pin controller with the most safe
   lines when it has three, otherwise spread over the controllers. The
   watchers must see no event while the neighbouring lines are reconfigured,
   and must overlap the workers for at least half of the quickest worker's
   run.

Afterwards every line must be free, keep its direction, function and pull in
the pin-controller debugfs, the gpiochip drivers must still be bound and the
kernel log of the test window must have no gpiolib, pin-controller, interrupt
or fault message.

## Line selection

Without `--lines`, lines are selected on every gpiochip whose DT node is an
`interrupt-controller` (SoC TLMM, PMIC GPIO) and whose pin-controller debugfs
format is known (`pinctrl-msm`, `pinctrl-spmi-gpio`). A line qualifies when it
is unused, an input muxed to the GPIO function, rests at the level of its own
pull-up or pull-down, so nothing external drives it, and accepts an edge
request, so no driver owns its interrupt. Lines that the board uses are left
out, because they are connected even when no driver requests them, for
example a PCIe `WAKE#` input:

- pins named in a pin configuration state of the chip;
- `gpio-hog` lines and lines named in the chip's `gpio-line-names`;
- lines referenced from an enabled node through `gpio`, `gpios`, `*-gpio`,
  `*-gpios` (the consumer suffixes gpiolib accepts), `interrupts` or
  `interrupts-extended`;
- pins whose mux a device claimed, from
  `/sys/kernel/debug/pinctrl/<device>/pinmux-pins`, by pin number. On DT
  boards such pins are also named in a pin state of the controller, so this
  mainly covers claims made at run time.

A chip whose DT references cannot be read is excluded. No request moves a
selected line away from its resting level, and an output, only with
`--drive-output 1`, only drives that same level. `--lines` selections pass the
same checks. A listed line that the board uses is refused with a SKIP that
names the use. `--allow-board-lines 1` overrides that refusal; it is unsafe,
because the requests reconfigure the pin of a connected device, so only use
it when you know that the device tolerates them. The selection, the reason each chip was excluded and the idle
inputs left out because the board uses them are in `selection.log` and on the
console. Selected lines are spread over the chips.

Edge events need a stimulus. A line cannot watch its own output: gpiolib only
accepts edge detection on inputs. `--bias-stimulus 1` makes each watcher flip
its own pull and expect every edge in order, which changes the pin level. It
therefore needs `--lines` naming lines that are not connected to anything.

## Prerequisites

- `python3` for the bundled `Runner/utils/gpio_cdev.py` client of the GPIO
  v2 ioctls, also used when the libgpiod tools are installed.
- Readable gpiolib debugfs (`/sys/kernel/debug/gpio`) for the automatic
  selection and the pin-state check.
- At least one safe line, two for the watcher scenario, two on one gpiochip
  for the same-controller and on two gpiochips for the cross-controller
  reconfiguration, and three for the mixed load, otherwise those scenarios
  are reported as SKIP.

## Usage

```sh
./run.sh
./run.sh --workers 8 --cycles 500 --race-rounds 10
# rb3gen2: TLMM is gpiochip4, and its DT does not use lines 77, 78 and 81
./run.sh --lines gpiochip4:77,gpiochip4:78,gpiochip4:81 --bias-stimulus 1
```

| Option | Default | Meaning |
|---|---|---|
| `--workers` | 4 | Concurrent workers per scenario, bounded by the lines found |
| `--cycles` | 100 | Cycles per reconfiguration worker |
| `--racers` | 4 | Processes contending for one line |
| `--race-rounds` | 3 | Contention rounds |
| `--watch-seconds` | 3 | Duration of the concurrent edge watch |
| `--drive-output` | 0 | Include an output request driving the resting level, opt-in for lines verified safe to drive |
| `--lines` | automatic | `chip:offset[,chip:offset...]` |
| `--allow-board-lines` | 0 | 1 uses `--lines` entries that the board uses, unsafe |
| `--bias-stimulus` | 0 | Watchers flip their own pull, unconnected `--lines` only |
| `--timeout` | 300 | Bound per scenario in seconds |

Worker logs, exit statuses, pin states before and after, the selection and
kernel messages are under `./results/GPIO_Line_Concurrent_Request_Validation/run-*`,
and the result in `GPIO_Line_Concurrent_Request_Validation.res`.
