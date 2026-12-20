# GPIO_Line_Concurrent_Request_Validation

Validates concurrent GPIO character-device clients on real lines:

1. Distinct lines reconfigured at the same time: up to `--workers` processes,
   started together, each run `--cycles` request, reconfigure and release
   cycles on its own line. A cycle requests the line as an input, repeats the
   bias that holds it, reads it with active-low, enables and disables edge
   detection, drives its resting level as an output (`--drive-output 1`) and
   releases it. Every read must match the resting level, the line must report
   this consumer while held and be free after release, the workers must
   overlap in time and leave no file descriptor open.
2. Contention: `--racers` processes request the same line at once,
   `--race-rounds` times. gpiolib grants a line once (`gpiod_request_commit`
   returns `-EBUSY` for a requested line), so exactly one must win and every
   other one must fail with `EBUSY` while the winner holds the line.
3. Concurrent edge watchers: one process per line holds edge detection for
   `--watch-seconds`. Each must hold its interrupt (listed under the client's
   consumer name in `/proc/interrupts`), see no event on its resting line and
   free the interrupt on release.
4. Mixed load: edge watchers, reconfiguration workers and contenders run at
   the same time on different lines of the same pin controllers. The watchers
   must see no event while the neighbouring lines are reconfigured.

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
request, so no driver owns its interrupt. Lines that the board DT names in a
pin configuration state of the chip or references from an enabled node
(`*-gpios`, `interrupts`) are left out, because they are connected even when
no driver requests them, for example a PCIe `WAKE#` input. No request moves such a line away
from that level, and an output only drives that same level. The selection and
the reason each chip was excluded are in `selection.log`. Selected lines are
spread over the chips.

Edge events need a stimulus. A line cannot watch its own output: gpiolib only
accepts edge detection on inputs. `--bias-stimulus 1` makes each watcher flip
its own pull and expect every edge in order, which changes the pin level. It
therefore needs `--lines` naming lines that are not connected to anything.

## Prerequisites

- `python3` for the bundled `Runner/utils/gpio_cdev.py` client of the GPIO
  v2 ioctls, also used when the libgpiod tools are installed.
- Readable gpiolib debugfs (`/sys/kernel/debug/gpio`) for the automatic
  selection and the pin-state check.
- At least one safe line, two for the distinct-line and watcher scenarios and
  three for the mixed load, otherwise those scenarios are reported as SKIP.

## Usage

```sh
./run.sh
./run.sh --workers 8 --cycles 500 --race-rounds 10
./run.sh --lines gpiochip4:10,gpiochip4:11,gpiochip4:12 --bias-stimulus 1
```

| Option | Default | Meaning |
|---|---|---|
| `--workers` | 4 | Concurrent workers per scenario, bounded by the lines found |
| `--cycles` | 100 | Cycles per reconfiguration worker |
| `--racers` | 4 | Processes contending for one line |
| `--race-rounds` | 3 | Contention rounds |
| `--watch-seconds` | 3 | Duration of the concurrent edge watch |
| `--drive-output` | 1 | Include an output request driving the resting level |
| `--lines` | automatic | `chip:offset[,chip:offset...]` |
| `--bias-stimulus` | 0 | Watchers flip their own pull, unconnected `--lines` only |
| `--timeout` | 300 | Bound per scenario in seconds |

Worker logs, exit statuses, pin states before and after, the selection and
kernel messages are under `./results/GPIO_Line_Concurrent_Request_Validation/run-*`,
and the result in `GPIO_Line_Concurrent_Request_Validation.res`.
