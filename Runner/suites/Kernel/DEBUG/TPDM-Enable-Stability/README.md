# TPDM-Enable-Stability

Debug build validation of sustained TPDM enable/disable.

Each iteration enables then disables every TPDM and checks readback. The run
records MemAvailable, open fds and process count per iteration
(`results/TPDM-Enable-Stability/iterations.tsv`) and FAILs on fd growth,
resource growth over the limits below, a TPDM left enabled, or new
tpdm/coresight kernel error lines. The first failing iteration is reported.

Usage: `./run.sh [--iterations N] [--duration SECONDS] [--max-seconds SECONDS]`
(defaults 200, 0, 600). `--max-seconds` stops starting iterations at the
deadline and the verdict covers the iterations that ran; 0 disables it.

SKIP: no CoreSight bus, no TPDM with `enable_source`, not run as root, or no
TPDM feeding a registered TPDA. FAIL also when enabled TPDA DT nodes have no
`tpda*` device or no readable sink is downstream of the TPDA.

`MEM_GROWTH_KB` (default 65536, `--mem-growth-kb`) is the allowed growth of kernel-held memory (`kernel_kb` of `system_resource_snapshot`) between start and end; file handles (+256), tasks (+32) and slab (+16384 kB) are judged too, the limits DCC-Software-Trigger-Stability uses. MemAvailable and the process count are logged only.

TPDM selection: a TPDM enables only when its output connection reaches the
activated sink, so the suite first loads `coresight-tpda` when the device tree
has an enabled TPDA but no `tpda*` device is registered (debug images build it
as a module that is not autoloaded) and unloads it afterwards. It then uses the
TPDMs whose output feeds a TPDA input, on the readable sink most of them
reach (`coresight_tpdm_enable_prepare` in `coresight_common.sh`), chosen from
the topology without trial enables. TPDMs routed through a TraceNoC (directly
or below their TPDA) are not enabled: enabling them one after another has reset glymur and sm8750. The
console lists the selected and excluded TPDMs with the reason.
