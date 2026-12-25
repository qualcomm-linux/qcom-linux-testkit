# TPDM-Attribute-Negative

Debug build validation of the TPDM sysfs ABI error and boundary paths
(drivers/hwtracing/coresight/coresight-tpdm.c).

Per TPDM with `enable_source` (turing-llm excluded), the enabled-state checks
on the TPDMs feeding a TPDA input (see TPDM selection):
- `integration_test` write is refused while the TPDM is disabled; while enabled
  only 1 and 2 are accepted (0, 3, text, -1, empty rejected).
- `reset_dataset` accepts only 1.
- `cmb_mode` accepts 0/1; `dsb_mode` rejects values outside its 9-bit mask.
  Rejected writes must not change the value; originals are restored.
- No new tpdm/coresight kernel error lines during the run.

Usage: `./run.sh` (no options).

SKIP: no CoreSight bus, no TPDM with `enable_source`, or not run as root. When no
TPDM feeds a registered TPDA the enabled-state checks do not run: the console
prints a SKIP line naming them, and the result is PASS on the disabled-state
checks only.
FAIL: any accepted invalid write, rejected valid write, bad readback or new
kernel error; enabled TPDA DT nodes without a `tpda*` device; TPDMs feeding a
TPDA with no readable sink downstream.
Results are under `results/TPDM-Attribute-Negative`.

dsb_mode also accepts in-mask values 5, 0x1ff and 511 with hex readback; dsb_mode and cmb_mode are restored after the reset_dataset step, which clears the datasets.

TPDM selection: a TPDM enables only when its output connection reaches the
activated sink, so the suite first loads `coresight-tpda` when the device tree
has an enabled TPDA but no `tpda*` device is registered (debug images build it
as a module that is not autoloaded) and unloads it afterwards. It then uses the
TPDMs whose output feeds a TPDA input, on the readable sink most of them
reach (`coresight_tpdm_enable_prepare` in `coresight_common.sh`), chosen from
the topology without trial enables. TPDMs routed through a TraceNoC (directly
or below their TPDA) are not enabled: enabling them one after another has reset glymur and sm8750. The
console lists the selected and excluded TPDMs with the reason.
