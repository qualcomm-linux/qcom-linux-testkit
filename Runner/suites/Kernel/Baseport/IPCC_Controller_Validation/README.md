# IPCC_Controller_Validation

Functional validation of the Qualcomm IPCC mailbox/irqchip
(`drivers/mailbox/qcom-ipcc.c`). Checks: enabled `qcom,*-ipcc` DT node, every
IPCC device bound to `qcom-ipcc`, child interrupts with chip `ipcc`, unique
hwirq (`client<<16|signal`), `/proc/interrupts` vs `/sys/kernel/irq`
cross-check, summary interrupt count, delivery while remoteprocs run, counters
monotonic and no interrupt removed over a 2 s window, no kernel errors from
qcom-ipcc or the IPCC devices. Evidence: `results/`.

Every enabled IPCC node must be bound, also a controller whose clients are
idle (lemans and monaco have five, and only one carries the remoteproc
interrupts): an unbound one FAILs here, while IPCC_Interrupt_Stability only
logs it. An interrupt registered during the 2 s window, such as the
`glink-smem` of a remoteproc that finishes booting, is logged with its IPCC
client and the remoteproc state changes, and does not FAIL. On kernels before
6.12 a freed interrupt stays listed without an action name: it is logged, and
an interrupt whose name is cleared during the window counts as removed.

Usage: `./run.sh [--required 0|1]`. Build: base.
SKIP: no IPCC DT node (FAIL with `--required 1`); no running remoteproc for
the delivery subcheck; kernel log unavailable.
Not covered: concurrency (clients are kernel-only), KPI (no latency interface).
