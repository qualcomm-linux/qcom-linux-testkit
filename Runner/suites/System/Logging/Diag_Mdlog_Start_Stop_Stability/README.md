# Diag_Mdlog_Start_Stop_Stability

Repeats a `diag_mdlog` start/stop cycle `--cycles` times (default 20).

In every cycle:

- `diag_mdlog` starts with the all-masks file and, after `--settle-seconds`
  (default 2), `test_diag -s 2 -i N` (`--traffic-iterations`, 2 to 100, default 2)
  sends 256 stress-test log packets (0x115F) per iteration;
- the run waits until the output has not grown for 5 s, so the queued
  packets are written (growth later than 2 s per iteration plus 30 s after
  the burst FAILs the cycle), and `diag_mdlog` must still run then.
  The SIGINT therefore comes after the burst is written; the rotation
  suite covers a stop while traffic still streams. A start while packets
  already stream is not covered;
- after its SIGINT stop (which writes the last block), its output must hold
  at least one of the stress-test log packets and must not have shrunk;
- SIGINT must stop `diag_mdlog` within `--stop-timeout` seconds. A cycle that
  needs SIGTERM or SIGKILL FAILs. On SIGINT, SIGTERM or SIGUSR1,
  `diag_mdlog` flushes its buffers to the log file and exits;
- no `diag_mdlog` process may be left;
- its output may not report a segmentation fault, an abort or a failed
  `Diag_LSM_Init`;
- diag-router must stay alive. Its open descriptors and sockets are
  sampled after each cycle (`cycles.tsv`).

After the warm-up cycle, the run FAILs as a leak when diag-router gains
max(3, half the cycles) descriptors or sockets. New segfault, `unhandled` or
core-dump reports of a DIAG process in the kernel log or journal also FAIL
the run, and so does a kernel fault block that names diag, qrtr, rpmsg or
glink.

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
cd Runner/suites/System/Logging/Diag_Mdlog_Start_Stop_Stability
./run.sh --cycles 20
./run.sh --help
```

The LAVA definition is `Diag_Mdlog_Start_Stop_Stability.yaml`. Its parameters map one to one to the
options above, and an empty value keeps the runner default.
