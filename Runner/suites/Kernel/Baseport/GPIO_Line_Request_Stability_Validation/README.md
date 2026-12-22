# GPIO_Line_Request_Stability_Validation

Repeats GPIO character-device request, reconfigure and release cycles on safe
lines of every gpiochip until `--iterations` or `--duration` is reached,
whichever comes first. Each iteration runs `--cycles` cycles per line in one
client process. A cycle requests the line as an input, repeats the bias that
holds it, reads it with active-low, enables and disables edge detection,
drives its resting level as an output (`--drive-output 1`), returns it to an
input and releases it. These are the direction, active-low and interrupt
options of the Axiom GPIO case, repeated.

Every iteration checks that:

- every read matches the resting level (inverted with active-low), the line
  reports this consumer and the output direction while held, edge detection
  on the resting line queues no event, and the line is free after release;
- the client closed every file descriptor it opened;
- every line kept its direction, function and pull in pin-controller debugfs.

Every `--health-every` iterations and at the end it checks that the gpiochip
drivers are still bound and that allocated file handles
(`/proc/sys/fs/file-nr`), which grow with every leaked line request file, stay
within `--max-file-growth`. At the end unreclaimable slab and the task count
must stay within their limits, and the kernel log of the run must have no
gpiolib, pin-controller, interrupt or fault message. The first failing
iteration is reported and its client log kept. `iterations.tsv` holds one row
per iteration.

Lines are selected as described in
[GPIO_Line_Concurrent_Request_Validation](../GPIO_Line_Concurrent_Request_Validation/README.md#line-selection),
up to `--lines-per-chip` per chip, or given with `--lines`.

## Prerequisites

- `python3` for the bundled `Runner/utils/gpio_cdev.py` client.
- Readable gpiolib debugfs (`/sys/kernel/debug/gpio`).

## Usage

```sh
./run.sh
./run.sh --duration 0 --iterations 1000
./run.sh --duration 3600 --lines-per-chip 8
```

| Option | Default | Meaning |
|---|---|---|
| `--iterations` | 0 | Iterations, 0 for no limit |
| `--duration` | 180 | Seconds, 0 for no limit |
| `--cycles` | 5 | Cycles per line per iteration |
| `--lines-per-chip` | 4 | Safe lines per gpiochip |
| `--drive-output` | 1 | Include an output request driving the resting level |
| `--lines` | automatic | `chip:offset[,chip:offset...]` |
| `--health-every` | 10 | Resource and driver check interval in iterations |
| `--max-file-growth` | 256 | Allowed growth of allocated file handles |
| `--max-slab-growth-kb` | 16384 | Allowed growth of unreclaimable slab |
| `--max-task-growth` | 32 | Allowed growth of the task count |

Evidence is under `./results/GPIO_Line_Request_Stability_Validation/run-*`,
and the result in `GPIO_Line_Request_Stability_Validation.res`.
