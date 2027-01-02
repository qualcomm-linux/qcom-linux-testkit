# Diag_Mdlog_File_Rotation_Validation

Checks the `-s` (size in MB) and `-n` (file count) limits of `diag_mdlog`, as well as its handling of invalid values and of output directories that cannot be written.

What the `diag_mdlog` and `libdiag` binaries do (from their code):

- `diag_mdlog` opens a new `diag_log_*.qmdl` file (`.qmdl2` with `-u`)
  before a write would reach the `-s` limit (`-s` MB << 20 bytes).
- Once the file count reaches `-n`, it deletes the oldest file.
- `-n` values that strtol reads as 1 or less print `Invalid file number,
  must be greater than 1`, and the tool exits.
- An `-s` value above 2^44-1 MB prints `Entered max file size is too large`,
  and the tool exits.
- An `-s` value that strtol reads as 0 or less is replaced silently by the
  100 MB default.
- When `-o` cannot be created, the tool prints `Error creating: <dir>` and
  falls back to `/sdcard/diag_logs/<time>`. When that fails too, it exits
  with `Unable to create directory`.

The rotation run (`-s --size-mb -n --count`) sends `test_diag -s 2` log
packets (about 135 KB per iteration) and must see `count+2` files within
`--fill-timeout` seconds. Every closed file must be no larger than the limit
and end on the 0x7e record flag: every DIAG packet ends in 0x7e, so a file
that ends elsewhere has a truncated record. No directory may hold more than
`--count` files at once. At the end, the files left must be the newest
ones, at most `--count` of them, each with a unique name, and the last file
must end on 0x7e after the SIGINT stop.

Negative cases:

- `-n 1`, `-n 0`, `-n -3` and `-n abc` must be rejected with the message
  above, and no log file may be written.
- `-s 17592186044416` must be rejected.
- `-s 0`, `-s -5` and `-s abc` must keep running, stop on SIGINT and hold
  stress-test log packets (0x115F) of two `test_diag -s 2` iterations after
  the stop.
- An `-o` path below a regular file must print `Error creating`. The tool
  then either continues in its default directory or exits with `Unable to
  create directory`.
- An `-o` directory with mode 0555 must not receive any log file, and the
  tool must report the failed open (`File open error`, `failed to create xml
  file` or `Error creating`).

The default directories that the fallback creates under
`/sdcard/diag_logs` are removed at the end.

## Image applicability

Config 2/overlay image only.

| Image | diag tools | Expected result |
|---|---|---|
| Base (`qcom-multimedia-image`) | not installed | SKIP: `diag_mdlog is not installed` |
| Overlay (`qcom-multimedia-proprietary-image`) | installed | PASS or FAIL |

`meta-qcom-distro` `recipes-products/images/qcom-multimedia-proprietary-image.bb`
adds `libdiag-bin` to `CORE_IMAGE_BASE_INSTALL`. `meta-qcom`
`recipes-test/libdiag/libdiag_1.0.5.bb` installs `diag_mdlog`, `test_diag`,
`diag_klog`, `diag_dci_sample` and the other tools in `libdiag-bin`, and its
`RDEPENDS` pulls in `diag-router`. When the overlay image has `diag_mdlog`
but no `diag-router`, the suite FAILs.

## Common behaviour

- Root is required. `diag_mdlog` drops to uid/gid 53 when it is started as
  root, so the output directories are made writable for it.
- A `diag_mdlog` that this run did not start makes the suite SKIP, because
  only one MD session can own the peripherals.
- When diag-router is not running, the suite starts it and stops it at the end.
- Traffic comes from `test_diag` on the APPS processor. The mask,
  concurrent-client and SSR-under-load suites use `test_diag -s 7 -i N`
  (events, log packets and F3 messages, 256 of each type per iteration,
  about 4 s per iteration). The KPI, start/stop, rotation and load suites
  use `test_diag -s 2` (log packets only, one 256-packet request per second). A traffic loop
  is stopped after its current run, so suites that run one take at most
  100 iterations per run. The all-masks file holds three HDLC-framed DIAG
  requests: "set all message masks" (0x7D op 5), "event report on" (0x60),
  and "set log mask" (0x73 op 3) for equipment 1 with only
  `LOG_DIAG_STRESS_TEST_C` (0x115F) enabled, the 524-byte log record that
  `test_diag` sends.
- `test_diag` runs each request as a stress test that holds a test handle
  until its packets are sent, about 2 s for 256 log packets on the lab
  boards. A request that finds no free handle is refused (`Unable to get
  test handle, i: 1. Try after sometime`) and sends nothing, and
  `test_diag` still exits 0. With `-s 2` the requests come 1 s apart, so
  on the lab boards every second one was refused: `-i 4` sent 512 packets,
  not 1024. The
  suites count the log requests and refusals in the output of each run
  (`diag_traffic_count_requests`), judge the logged packets against the
  packets sent, and print a `[DIAG-TRAFFIC]` line when requests were
  refused. A run in which every log request was refused is repeated after
  3 s, at most twice; when still nothing was sent, the check FAILs naming
  `test_diag`, not the mask file or `diag_mdlog`. The start/stop and KPI
  suites also wait until the output has not grown for a quiet period
  (`diag_wait_output_quiet`) before the SIGINT stop. The load suite's
  traffic loop sleeps 2 s per iteration after each run.
- libdiag writes the log in 140 KB blocks, and its SIGINT handler writes
  the block it still holds. Output on disk therefore grows in 140 KB steps
  while `diag_mdlog` runs, and checks that only need "this session logged"
  read the output after the SIGINT stop. The log packets fill a block in
  about 2 s with `-s 2` and 4 s with `-s 7`; F3 messages and events alone
  take minutes.
- diag-router must stay alive: the suite checks it after each session
  and before it blames a client for an exit or a stall. When it has died,
  the suite FAILs naming the router pid and its wait status (139 is
  SIGSEGV). For a router the suite started it prints the last 40 lines of
  the router output, the `coredumpctl info` report for that pid on this
  boot (when coredumpctl is installed) and the kernel log since the run
  started, where the suite reads one (`router_*` files in the evidence
  directory).
- Durations come from the monotonic clock. `ensure_reasonable_clock` and
  `wait_for_time_sync` run before the first measurement.
- Every step, measured value and FAIL evidence is printed to the console. The
  `results/<suite>/run-*` directory also keeps the tables.
- A bad option publishes FAIL.

## Standalone usage

```sh
cd Runner/suites/System/Logging/Diag_Mdlog_File_Rotation_Validation
./run.sh --size-mb 1 --count 3
./run.sh --help
```

The LAVA definition is `Diag_Mdlog_File_Rotation_Validation.yaml`. Its parameters map one to one to the
options above, and an empty value keeps the runner default.
