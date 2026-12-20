# GPIO_Line_Operation_KPI

Measures GPIO character-device operation latency on one safe line of every
gpiochip, for example the SoC TLMM (`pinctrl-msm`, MMIO registers) and each
PMIC GPIO block (`pinctrl-spmi-gpio`, SPMI register access):

| Operation | ioctl |
|---|---|
| `ioctl_floor` | `GPIO_GET_CHIPINFO_IOCTL`, the client's own call overhead |
| `request` | `GPIO_V2_GET_LINE_IOCTL` of an input |
| `get` | `GPIO_V2_LINE_GET_VALUES_IOCTL` |
| `reconfigure` | `GPIO_V2_LINE_SET_CONFIG_IOCTL` to active-low |
| `release` | `close()` of the line request |
| `output_request` | `GPIO_V2_GET_LINE_IOCTL` of an output at the resting level |
| `set` | `GPIO_V2_LINE_SET_VALUES_IOCTL` of the resting level |
| `edge_event` | pull change to edge event timestamp, `--bias-stimulus 1` only |

Each operation is measured `--samples` times after `--warmup` unmeasured
samples, in microseconds of wall-clock time around the system call from the
bundled Python client. The log and `kpi.tsv` hold the median, minimum and
maximum per line, `samples-*.txt` the raw samples, and `provenance.tsv` the
kernel, machine, image, Python version and CPU governor. Every read must
match the line's resting level, otherwise the line FAILs.

Goals are optional: `--max-request-us`, `--max-get-us`, `--max-set-us` and
`--max-edge-us` FAIL a line whose median exceeds them.

Lines are selected as described in
[GPIO_Line_Concurrent_Request_Validation](../GPIO_Line_Concurrent_Request_Validation/README.md#line-selection),
or given with `--lines`. The edge event latency flips the line's pull and
times the event from the change, which moves the pin level, so it needs
`--lines` naming unconnected lines.

## Prerequisites

- `python3` for the bundled `Runner/utils/gpio_cdev.py` client.
- Readable gpiolib debugfs (`/sys/kernel/debug/gpio`).

## Usage

```sh
./run.sh
./run.sh --samples 1000 --max-get-us 50
./run.sh --lines gpiochip4:10 --bias-stimulus 1
```

Evidence is under `./results/GPIO_Line_Operation_KPI/run-*`, and the result in
`GPIO_Line_Operation_KPI.res`.
