# Diag_Mdlog_Log_Loss_KPI

Measures how many DIAG log packets `diag_mdlog` loses, over `--samples` sessions.

Each session:

1. starts `diag_mdlog -f all_masks.cfg` and waits `--settle-seconds`
   (default 2), which must cover the start-up and the mask requests: a
   packet sent before the masks took effect counts as lost;
2. runs `test_diag -s 2 -i N` (`--traffic-iterations`, 2 to 100), which
   requests 256 `LOG_DIAG_STRESS_TEST_C` (0x115F) log packets per
   iteration. `test_diag` refuses a request while the previous one still
   runs and sends nothing for it, so the packets sent are the accepted
   requests x 256, counted from its output (on the lab boards 512 of the
   1024 requested with `-i 4`). The loss is judged against the packets
   sent, not the packets requested;
3. waits until the output has not grown for `--drain-quiet-seconds`
   (default 5; growth later than `--drain-timeout`, by default 2 s per
   iteration plus 30 s, FAILs the session), so a packet still on its way
   is not counted as lost. The time from the end of the traffic to the
   last growth is the drain time;
4. stops `diag_mdlog` with SIGINT, which writes the block libdiag still
   holds;
5. counts the 0x115F packets in the output (`diag_count_log_packets`: the
   HDLC escapes are undone and every `10 00 0c 02 0c 02 5f 11` log header
   counts once).

The per-session values are the packets requested, sent and logged, the loss in
percent, the bytes written, the traffic and drain times, the write rate
(the 0x115F record bytes, 524 per packet, in the whole 140 KB blocks on
disk at the last growth, per second from the traffic start to that
growth; the block flushed at the
SIGINT has no write time and is left out, and without growth after the
traffic the time is the whole traffic time, so the rate is then a lower
bound), and the SIGINT-to-exit time
(the final flush). They go to `Diag_Mdlog_Log_Loss_KPI.csv`. The
count/min/median/max of the loss, drain time, bytes/s and stop time go to
`Diag_Mdlog_Log_Loss_KPI_summary.csv`. Both files are also printed to the
console.

A session FAILs when `test_diag` does not finish cleanly (the sent count
is then unknown), when it refused every log request, even after two
repeats (no packet was sent, so there is no loss to measure), when `diag_mdlog` exits early (also between the traffic
and the stop) or does not stop on SIGINT, when the output still grows
`--drain-timeout` seconds after the traffic, when no 0x115F packet was logged
(the first 64 bytes of the output are printed), or when more packets are
counted than were sent. A failed session keeps its output directory.
Goals are optional:

- `--max-loss-pct`, compared with the median loss;
- `--min-bytes-per-s`, compared with the median bytes/s;
- `--max-stop-ms`, compared with the median SIGINT-to-exit time.

When a median misses its goal, the run FAILs. Without goals, the values are
reported and the run PASSes once every session was measured.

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
cd Runner/suites/System/KPI/Diag_Mdlog_Log_Loss_KPI
./run.sh --samples 5 --max-loss-pct 0
./run.sh --help
```

The LAVA definition is `Diag_Mdlog_Log_Loss_KPI.yaml`. Its parameters map one to one to the
options above, and an empty value keeps the runner default.
