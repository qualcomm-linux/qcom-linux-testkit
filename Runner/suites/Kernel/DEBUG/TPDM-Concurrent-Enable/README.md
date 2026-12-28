# TPDM-Concurrent-Enable

Debug build validation of concurrent TPDM enable/disable.

Scenarios: (1) one worker per TPDM toggles enable_source in parallel; each
checks its own readback and that unowned TPDMs stay 0; (2) the same under one
busy loop per CPU; (3) all workers contend on one TPDM; it must be disabled
after the last contender's disable write (the kernel keeps no enable count
for a TPDM, so needing an extra disable is a FAIL), still toggle, and the
kernel log gains no tpdm/coresight errors.

Usage: `./run.sh [--workers N] [--iterations N] [--load 0|1]`
Defaults: workers=min(nproc,8), iterations=30, load=1.

SKIP: no CoreSight bus, no TPDM, not run as root, or no TPDM feeding a
registered TPDA; distinct scenarios skip with fewer than 2 TPDMs (contention
still runs). FAIL also when enabled TPDA DT nodes have no `tpda*` device or no
readable sink is downstream of the TPDA.

TPDM selection: a TPDM enables only when its output connection reaches the
activated sink, so the suite first loads `coresight-tpda` when the device tree
has an enabled TPDA but no `tpda*` device is registered (debug images build it
as a module that is not autoloaded) and unloads it afterwards. It then uses the
TPDMs whose output feeds a TPDA input, on the readable sink most of them
reach (`coresight_tpdm_enable_prepare` in `coresight_common.sh`), chosen from
the topology without trial enables. TPDMs routed through a TraceNoC (directly
or below their TPDA) are not enabled: enabling them one after another has reset glymur and sm8750. The
console lists the selected and excluded TPDMs with the reason.
