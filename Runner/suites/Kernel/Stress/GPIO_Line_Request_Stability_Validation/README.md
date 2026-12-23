# GPIO_Line_Request_Stability_Validation

Repeats GPIO character-device request, reconfigure and release cycles on safe
lines of every gpiochip until `--iterations` or `--duration` is reached,
whichever comes first. Each iteration runs `--cycles` cycles per line in one
client process. A cycle requests the line as an input, repeats the bias that
holds it, reads it with active-low, enables and disables edge detection,
drives its resting level as an output (only with `--drive-output 1`,
otherwise reported as SKIP), returns it to an input and releases it. These
are the direction, active-low and interrupt options of the Axiom GPIO case,
repeated. Each client call has a deadline of `--client-timeout` seconds: a
call blocked in the kernel, for example in a line release, FAILs the
iteration, the lines are left as they are and the result is published.

Every iteration checks that:

- every read matches the resting level (inverted with active-low), the line
  reports this consumer and the output direction while held, edge detection
  on the resting line queues no event, and the line is free after release;
- the client closed every file descriptor it opened (a self-check of the
  client; kernel-side leaks are judged by the leak gate below);
- every line kept its direction, function and pull in pin-controller debugfs.

Every `--health-every` iterations it checks that the gpiochip drivers are
still bound and that allocated file handles (`/proc/sys/fs/file-nr`), which
grow with every leaked line request file, stay within `--max-file-growth` of
the start, and records a system-wide resource snapshot. The kernel log of the
run must have no gpiolib, pin-controller, interrupt, fault or hang message.
The first failing iteration is reported and its client log kept.
`iterations.tsv` holds one row per iteration.

The leak gate judges the second half of the run, so that one-time
allocations of the first iterations, such as slab caches growing on first
use, do not count:

- the least-squares slope of unreclaimable slab (`SUnreclaim`) across the
  health snapshots of the second half, in bytes per line cycle
  (`system_resource_slope`), must not exceed
  `--max-unreclaim-bytes-per-cycle`. Other kernel users move slab by several
  hundred kB within a run, so steady growth over many snapshots is judged
  rather than the difference of two. With fewer than `--min-slope-cycles`
  line cycles or 5 snapshots in the second half the slope is reported as
  SKIP;
- unreclaimable slab and `kernel_kb`, the memory the kernel holds for
  itself, must not grow by more than `--max-slab-growth-kb` and
  `--max-kernel-growth-kb` from a snapshot taken once half of the run is done
  to one taken 2 s after the load stopped (`system_resource_growth`);
- total slab, file handles and tasks over that window are logged only.

When the slope is judged, the default limit catches a leak of roughly 40
bytes per request and release cycle or more. A default 180 s run reaches
`--min-slope-cycles` in its second half on faster boards only: slower ones,
such as iq-8275, qcs8300, rb1, shikra and sm8750, reach 4000 to 13200 line
cycles. There the slope is a SKIP and a default run only applies the
2048 kB unreclaimable slab and 16 MB kernel memory limits, which a slow
per-request leak passes. Raise `--duration`, `--cycles` or
`--lines-per-chip` to judge the slope on such boards. Longer runs also
average more snapshots and detect smaller leaks. `resources.tsv` holds the
start, half-run and end values, `resources-series.txt` the health snapshots
with the line cycles done at each.

Lines are selected as described in
[GPIO_Line_Concurrent_Request_Validation](../../Concurrency/GPIO_Line_Concurrent_Request_Validation/README.md#line-selection),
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
| `--drive-output` | 0 | Include an output request driving the resting level, opt-in for lines verified safe to drive |
| `--lines` | automatic | `chip:offset[,chip:offset...]` |
| `--health-every` | 10 | Resource and driver check interval in iterations |
| `--client-timeout` | 60 | Deadline of one client iteration in seconds |
| `--allow-board-lines` | 0 | 1 uses `--lines` entries that the board uses, unsafe, see below |
| `--max-file-growth` | 256 | Allowed growth of allocated file handles since the start |
| `--max-unreclaim-bytes-per-cycle` | 32 | Allowed `SUnreclaim` slope of the second half, bytes per line cycle |
| `--min-slope-cycles` | 20000 | Line cycles the second half needs for the slope to be judged |
| `--max-slab-growth-kb` | 2048 | Allowed `SUnreclaim` growth from half of the run to the end, kB |
| `--max-kernel-growth-kb` | 16384 | Allowed `kernel_kb` growth over the same window, kB |
| `--max-task-growth` | none | Deprecated, accepted and ignored with a warning, the task count is logged only |

A line given with `--lines` that the board DT or a device uses (a pin state,
consumer property, gpio-hog, line name or pinmux claim) is refused with a
SKIP that names the user. `--allow-board-lines 1` overrides that refusal. It
is unsafe: the requests reconfigure the pin of a connected device, so only
use it when you know that the device tolerates them.

Evidence is under `./results/GPIO_Line_Request_Stability_Validation/run-*`,
and the result in `GPIO_Line_Request_Stability_Validation.res`.
