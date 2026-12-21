# IPCC_Interrupt_Rate_KPI

KPI: ipcc child interrupt rate (irq/s) from /proc/interrupts deltas divided by
/proc/uptime time, after WARMUP discarded windows, over SAMPLES windows of
WINDOW seconds, while QRTR lookups (image `qrtr-lookup`, or the bundled
`Runner/utils/qrtr_lookup.py` with python3) run back to back until the
measurement ends, in bounded runs of up to BURST lookups (default 1000; a new
run starts when one ends). Each lookup client close sends QRTR DEL_CLIENT to
the remote processors over GLINK, and the remote returns the GLINK RX intents
through the `glink-smem` IPCC interrupt. One idle window with the generator
stopped is measured first. `results/kpi.tsv` and the log report the total and
`glink-smem` rates (median, min, max), the idle `glink-smem` rate, the rate
attributed to the generator (loaded median minus idle) and the lookup rate,
with the provider, and the log gives the longest interval between completed
lookups. Lookups are counted one by one as they complete.
The value depends on the lookup provider speed (native `qrtr-lookup` is faster
than one python3 start per lookup), so it is a generator-bound figure, not an
IPCC capacity.

FAIL: a sample window with no `glink-smem` interrupt (the remote did not return
the GLINK RX_DONE or intents, or, when no lookup completed either, the generator
was blocked); a sample window without a completed lookup, or a longest interval
between completed lookups over LOOKUP_TIMEOUT, when "intent request timed out"
was logged during the test (a QRTR socket close waited for a GLINK intent the
remote never granted, even when other GLINK traffic kept `glink-smem`
counting; without such a message it is logged as a slow lookup provider); an
IPCRTR edge interrupt that did not count in a sample window in which lookups
completed; no lookup completed over all sample windows; a failed or timed-out
generator run (also one that ends after the last window); new IPCC, GLINK or
QRTR kernel errors; an IPCRTR channel that is not bound to `qcom_smd_qrtr`;
invalid data (counters decreasing, no ipcc interrupt, no sample); or the median
below MIN_RATE (optional goal in irq/s, decimals allowed, no default). A FAIL
gives the per-edge `glink-smem` deltas of every window, the remoteproc states,
the "intent request timed out" messages logged during the test with their
GLINK edge, read after the 10 s GLINK intent wait has passed, and for a failed
run the `[TIMEOUT]` or first line of its lookup log.
SKIP (FAIL with `--required 1`): no IPCC DT node, no `glink-smem` ipcc
interrupt, no rpmsg IPCRTR channel (no running remote QRTR node), or no lookup
provider. The kernel log subcheck SKIPs when the kernel log cannot be read.
Base build.

Usage: `./run.sh [--samples N] [--window S] [--warmup N] [--min-rate R] [--burst N] [--lookup-timeout S] [--required 0|1]`.
