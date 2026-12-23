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
match the line's resting level, otherwise the line FAILs. `output_request`
and `set` drive the line and are measured only with `--drive-output 1`,
otherwise they are reported as SKIP. Each client call has a deadline of
`--client-timeout` seconds (default 120), after which the line FAILs and the
result is published.

Each line's medians are judged against ceilings and a floor. The default
ceilings depend on the line's pin controller and are about ten times the
slowest median measured on Qualcomm boards for that type. They are sanity
bounds against order-of-magnitude regressions, not a board's latency goal:

| Ceiling | TLMM, `pinctrl-msm` (us) | PMIC GPIO, `pinctrl-spmi-gpio` (us) | Slowest measured median TLMM / PMIC (us) |
|---|---|---|---|
| `--max-request-us` | 200 | 1500 | 19 / 132 |
| `--max-get-us` | 50 | 200 | 5 / 17 |
| `--max-set-us` | 60 | 1500 | 6 / 128 |
| `--max-reconfigure-us` | 80 | 1500 | 8 / 129 |
| `--max-release-us` | 40 | 40 | 3 / 3 |
| `--max-edge-us` | 20000 | 20000 | not measured in CI |

A value given through an option applies to every line; set a board's
latency goals that way, or 0 to leave one operation unjudged. The floor needs no
option: the median of `request`, `reconfigure` and `output_request` must
not be below the same line's `ioctl_floor` median. Those ioctls allocate or
reconfigure the request in the pin controller, at least 2 us above the
`GPIO_GET_CHIPINFO_IOCTL` round trip on every board measured, so a lower
value means the sample did not time the operation. `get` and `set` come
within 1 us of the floor on fast TLMM controllers and are only judged
against their ceilings.

Lines are selected as described in
[GPIO_Line_Concurrent_Request_Validation](../../Concurrency/GPIO_Line_Concurrent_Request_Validation/README.md#line-selection),
or given with `--lines`. A listed line that the board uses is refused with a
SKIP unless `--allow-board-lines 1` is given, which is unsafe for the same
reason as there. The edge event latency flips the line's pull and
times the event from the change, which moves the pin level, so it needs
`--lines` naming unconnected lines.

## Prerequisites

- `python3` for the bundled `Runner/utils/gpio_cdev.py` client.
- Readable gpiolib debugfs (`/sys/kernel/debug/gpio`).

## Usage

```sh
./run.sh
./run.sh --samples 1000 --max-get-us 50
./run.sh --max-request-us 0
# rb3gen2: TLMM is gpiochip4, and its DT does not use line 77
./run.sh --lines gpiochip4:77 --bias-stimulus 1
```

The medians are published only in the console log and `kpi.tsv`; the LAVA
result is the PASS or FAIL of the ceilings and the floor.
`Runner/utils/send-to-lava.sh` has no measurement path yet, so publishing the
medians as LAVA measurements is left to a follow-up change of the result
contract.

Evidence is under `./results/GPIO_Line_Operation_KPI/run-*`, and the result in
`GPIO_Line_Operation_KPI.res`.
