# IPCC_Interrupt_Stability

Runs ITERATIONS iterations. Each one starts CLIENTS concurrent bursts of BURST
QRTR lookups (image `qrtr-lookup`, or the bundled `Runner/utils/qrtr_lookup.py`
with python3), waits INTERVAL seconds and asserts that the `glink-smem` ipcc
interrupts advanced, the `glink-smem` interrupt of every IPCRTR edge that
counted under load in an earlier iteration still advances, every IPCC
controller bound at the start stays bound to qcom-ipcc, no ipcc interrupt is
removed and counters never decrease. Each lookup client close sends QRTR
DEL_CLIENT to the remote processors over GLINK, and the remote returns the
GLINK RX intents through the `glink-smem` IPCC interrupt.

The interrupts of the IPCRTR edges are found from the glink-edge DT node of
each bound IPCRTR channel (its IPCC client and signal, hwirq
`client<<16|signal`), and the map is refreshed when a remoteproc that booted
later binds its channel. A `glink-smem` interrupt of an edge without an
IPCRTR channel is not judged. When the DT map cannot be read, an interrupt is
judged once it counted in 2 consecutive iterations. Kernels before 6.12 keep a
freed interrupt in /proc/interrupts without an action name, which counts as
removed.

All enabled IPCC nodes are checked (lemans and monaco have five). The log
names the controller(s) whose summary interrupt rose during the run, the ones
that delivered the counted interrupts. An unbound controller is logged and not
judged, because this test does not drive it (IPCC_Controller_Validation FAILs
it), unless no `glink-smem` interrupt exists, which then FAILs.

Before the reference is taken, the test waits up to 60 s for the ipcc
interrupt set to stay unchanged over 3 s with no remoteproc crashed, and logs
the polls that changed. If it does not settle, interrupts still being removed
FAIL, otherwise the latest snapshot is the reference. An interrupt registered
later, such as the `glink-smem` of a remoteproc that finishes booting, is
logged once with its IPCC client, the other interrupts of that client (for
example `smp2p-cdsp1`) and the remoteproc state changes, and adopted into the
reference (`results/adopted.tsv`).

After the loop, with the generator stopped and its files removed, unreclaimable
slab (`SUnreclaim`, `MAX_SLAB_GROWTH_KB`) and sockets in use (the median of 3
readings of "sockets: used" in /proc/net/sockstat, 1 s apart,
`MAX_SOCKET_GROWTH`, default 32) are compared with a baseline taken after a
warm-up of ITERATIONS/5 iterations (1 to 5). A QRTR socket kept after close
stays in "sockets: used". Allocated file handles, Slab and MemAvailable are
logged only, because file handles are system wide and every lookup process
frees its files at exit. This subcheck SKIPs when no iteration follows the
warm-up (`--iterations 1`). New kernel errors from qcom-ipcc, the IPCC devices,
the GLINK edges, GLINK or QRTR FAIL.

FAIL: an iteration without a `glink-smem` interrupt, or in which the one of an
IPCRTR edge that counted earlier did not advance (the remote did not return
the GLINK RX_DONE or intents, and the message names the per-interrupt deltas,
IPCRTR edges, remoteproc states and "intent request timed out" count), an
ipcc interrupt removed after the reference, a controller that lost its
binding, `glink-smem` interrupts that rose while no controller's summary
interrupt did, a failed or timed-out lookup burst (with the `[TIMEOUT]` or
first line of its lookup log and the "intent request timed out" count read
after the 10 s GLINK intent wait), or an IPCRTR channel that is not bound to
`qcom_smd_qrtr`.
SKIP (FAIL with `--required 1`): no IPCC node, no `glink-smem` ipcc interrupt,
no rpmsg IPCRTR channel, or no lookup provider. The kernel log subcheck SKIPs
when the log is unreadable. Base build.

Usage: `./run.sh [--iterations N] [--interval S] [--burst N] [--clients N] [--lookup-timeout S] [--max-slab-growth-kb K] [--max-socket-growth N] [--required 0|1]`.
