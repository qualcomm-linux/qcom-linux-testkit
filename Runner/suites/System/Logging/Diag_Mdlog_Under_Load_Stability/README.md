# Diag_Mdlog_Under_Load_Stability

Checks that `diag_mdlog` keeps logging continuous `test_diag` traffic under CPU, memory and storage load.

The run first logs `--baseline-windows` windows without load. Every one of
them must grow, so the setup is proven before the load starts.

The load comes from `mixed_load_start` (functestlib):

- when stress-ng is present: `--cpu`, `--vm 2` and `--iomix 1` on the
  run directory;
- otherwise, the shell fallbacks: busy loops on every CPU, two memory
  workers and a block read load when a readable whole disk exists.

The load runs for `--duration` seconds, in windows of `--window-seconds`
(default 10, `windows.tsv`: bytes, bytes/s and the longest gap without
growth). The traffic is `test_diag -s 2`. After each run the loop
sleeps 2 s per iteration, so the traffic rate stays bounded for any
`--duration` and each run finds the previous stress test finished. `test_diag` runs at `nice -n -10`,
so the load does not starve the traffic, while diag-router and
`diag_mdlog` keep their own priority. The output grows in 140 KB blocks
(about 270 records), so a block takes one or two runs: about every 3 s,
at most about 6.5 s apart. `--traffic-iterations` therefore takes 1 or 2
(default 1). Each run's time is logged (`diag_traffic run=N ms=T rc=R`):
a run much longer than its iterations shows a starved `test_diag`. A
window must span more than two blocks: `--window-seconds` takes 10 to 60.
A window without growth is listed under DUL-GAP and FAILs the run. So does
load that ends early, a failed or timed-out `test_diag` run, a SIGINT stop
that does not work, a new DIAG process crash report, or a kernel fault
block that names diag, qrtr, rpmsg or glink.

`-s 200 -n 20` keeps the measured file from rotating during the run.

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
cd Runner/suites/System/Logging/Diag_Mdlog_Under_Load_Stability
./run.sh --duration 120
./run.sh --help
```

The LAVA definition is `Diag_Mdlog_Under_Load_Stability.yaml`. Its parameters map one to one to the
options above, and an empty value keeps the runner default.
