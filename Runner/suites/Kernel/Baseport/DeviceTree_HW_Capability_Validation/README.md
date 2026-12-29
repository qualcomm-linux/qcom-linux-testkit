# Device Tree Hardware Capability Validation

## Overview

`DeviceTree_HW_Capability_Validation` validates the active runtime device tree,
not a DTB stored on the root filesystem. It is designed for Qualcomm Linux
Developer Kits and Evaluation Kits with differing board revisions, FIT DTB
selection, and overlays.

The suite discovers enabled hardware controllers from the runtime `compatible`
properties. It does not hardcode board names, network-interface names, or
attached peripherals.

## Validation scope

| Area selector | Validation |
| --- | --- |
| `identity` | Runtime DT root, `compatible`, optional `model`, root address and size cells, and a profile identifier derived from the first compatible string; optional `--expected-compatible` / `--expected-model` expectations; socinfo `machine` source logged; root `qcom,msm-id` against socinfo `soc_id` and `revision`; root `qcom,board-id` against socinfo `hardware_platform` and `hardware_platform_subtype`; sha256 of `/sys/firmware/fdt` logged |
| `boot` | Optional `/chosen` `stdout-path` and `bootargs`, including stdout target resolution through `/aliases` |
| `cpu-memory` | Enabled DT CPU nodes cover kernel-exposed CPUs; memory nodes expose `reg` (a DT without a memory node is accepted only on a UEFI boot, where the kernel takes RAM from the UEFI memory map, with `MemTotal` checked); reserved-memory children expose `reg` or `size`; declared NUMA node identifiers are inventoried |
| `interrupts` | Readable `/proc/interrupts`, interrupt-controller providers, and GIC, PDC, and GPIO structural or runtime evidence as appropriate |
| `fabric` | Clock, reset, regulator, power-domain, mailbox, interconnect, RPMh, LLCC, and SMMU provider structure with platform-driver evidence where applicable; optional regulator and generic power-domain debugfs summaries are retained when exposed |
| `storage` | Enabled UFS, SDHCI, and SPI controller bindings; SPI-NOR DT inventory; optional NVMe and MTD runtime evidence |
| `usb` | Enabled USB controller binding plus optional host and gadget-controller runtime evidence, including role-state reporting when host mode is inactive; enabled Qualcomm PMIC GLINK declarations require a bound parent, UCSI auxiliary device, and Type-C port exposure |
| `pcie` | Enabled PCIe controller binding plus optional endpoint enumeration evidence |
| `network` | Enabled Ethernet controller binding, non-virtual network-runtime evidence, and separate Wi-Fi/Bluetooth DT inventory without requiring an external module or link |
| `multimedia` | Display and GPU binding, audio and camera DT inventory, and optional DRM and ALSA runtime evidence |
| `remoteproc` | Enabled Qualcomm remoteproc inventory, memory-region and firmware-name evidence, firmware provisioning status, and runtime instance correlation |
| `security` | OP-TEE, SCM, TPM, and KVM EL2 DT inventory with optional TEE, TPM, and KVM runtime evidence, distinguishing a likely Qualcomm TEE flow from declared OP-TEE |
| `health` | Captured relevant DT and controller probe failures (error patterns matched on `KERN_ERR` and more severe records from `dmesg -r`, fault signatures at every level) plus capability-gated thermal-zone readings and cooling-device exposure. Optional or aggregate zones without a current temperature are reported separately when other readable zones establish runtime health |

Existing focused suites remain responsible for active functional testing. For
example, PCIe endpoint enumeration, Ethernet traffic, audio capture,
interconnect voting, and EDAC counter behavior are not duplicated here.

## Result policy

- **PASS**: Required DT structure is present and a discovered controller is bound.
- **SKIP**: The runtime tree does not expose an optional capability, remoteproc
  firmware is not provisioned, an external fixture or USB role is inactive, a
  framework provider has no direct runtime binding, optional debugfs evidence
  is unavailable, an optional or aggregate thermal zone has no current
  temperature, or a required base utility is absent.
- **FAIL**: Required DT identity, CPU, or memory data is invalid; a hardware
  controller that requires an MMIO register range lacks `reg`; or the captured
  kernel log reports relevant failures. Enabled PMIC GLINK/UCSI or thermal
  capabilities that do not produce their required runtime objects also fail.
  Framework children and firmware nodes without direct platform-device
  representation are reported as **SKIP**.

An attached USB device, PCIe endpoint, Ethernet cable, display, camera, or
wireless module is not required. Those are fixture-level validations.

The profile identifier is runtime-derived from the first compatible string.
This keeps the baseline valid for all supported `meta-qcom` machines and their
overlay variants without tying the suite to a Yocto `MACHINE` name. Platform
profiles can later add stricter requirements after target evidence is collected.

## Usage

Run directly on the target from the suite directory:

```sh
./run.sh
```

By default all areas run. To shorten an investigation, select one area or a
comma-separated set. The accepted area names correspond to the table above:

```sh
./run.sh --area interrupts
./run.sh --area storage,usb,pcie
./run.sh --area remoteproc,security
./run.sh --list-areas
```

Run only the newly extended validation areas:

```sh
./run.sh --area usb
./run.sh --area fabric,health
```

The suite builds compatible, provider-property, and platform-device indexes
once at startup, then reuses them for each selected area. This avoids repeated
full device-tree and platform-bus scans. It deliberately does not run checks in
parallel because they update one result file and one set of result counters.
The final output includes a compact per-area pass, fail, and skip table; full
per-node details remain in the artifacts.

The result file is `DeviceTree_HW_Capability_Validation.res`. DT node lists and
captured kernel-log artifacts, including `dmesg_snapshot.log` and
`dmesg_errors.log`, are retained in:

```text
results/DeviceTree_HW_Capability_Validation/
```

This directory also contains `dt_compatible_index.log`,
`dt_property_index.log`, `platform_device_index.log`, and
`dt_area_summary.tsv`. Capability-dependent runs additionally retain
`pmic_glink_nodes.log`, `typec_ports.log`, `thermal_zones.log`,
`cooling_devices.log`, `regulator_summary.log`, and
`power_domain_summary.log` when the corresponding runtime interfaces exist.

Check the final result, area summary, and capability evidence:

```sh
cat DeviceTree_HW_Capability_Validation.res
cat results/DeviceTree_HW_Capability_Validation/dt_area_summary.tsv
cat results/DeviceTree_HW_Capability_Validation/pmic_glink_nodes.log
cat results/DeviceTree_HW_Capability_Validation/typec_ports.log
cat results/DeviceTree_HW_Capability_Validation/thermal_zones.log
cat results/DeviceTree_HW_Capability_Validation/cooling_devices.log
cat results/DeviceTree_HW_Capability_Validation/dmesg_errors.log
```

The optional regulator and power-domain summaries can be checked when debugfs
exposes them:

```sh
test -r results/DeviceTree_HW_Capability_Validation/regulator_summary.log && \
    cat results/DeviceTree_HW_Capability_Validation/regulator_summary.log
test -r results/DeviceTree_HW_Capability_Validation/power_domain_summary.log && \
    cat results/DeviceTree_HW_Capability_Validation/power_domain_summary.log
```

## LAVA

Use `DeviceTree_HW_Capability_Validation.yaml`. The definition invokes the
suite and uploads its result file through the repository LAVA helper.

## Identity expectations and socinfo cross-checks

| Option / YAML param | Meaning |
| --- | --- |
| `--expected-compatible STR` / `expected_compatible` | The root `compatible` list must contain `STR`. Unset: SKIP (logged). |
| `--expected-model STR` / `expected_model` | The root `model` must equal `STR`. Unset: SKIP (logged). |
| `--require-dt-msm-id 0\|1` / `require_dt_msm_id` | Default `0`: a root `qcom,msm-id` that does not list the running `soc_id` (or lists it only with a higher version) is a warning. `1` makes it a FAIL, as in SoCinfo_ABI_Validation. |

Independent of the parameters, when the Qualcomm socinfo soc device
(`/sys/devices/soc*` with family `Snapdragon`) exists:

- socinfo `machine` is logged with its source and is not compared with the
  root compatible: it is the part name from the kernel socinfo id table
  (derivative parts such as QCS9075 or QCS8275 boot the base SoC device tree,
  `qcom,qcs9100` / `qcom,qcs8300`), or the DT `/model` when the id is not in
  that table, so no public mapping ties it to a compatible;
- root `qcom,msm-id` pairs `(soc_id, version)` listing socinfo `soc_id` with
  version 0 (wildcard) or not above the socinfo revision
  (`major << 16 | minor`) PASS. A board may boot a sibling SoC's DTB, and
  UEFI or FIT boot does not select the DTB by msm-id, so a mismatch is a
  warning with the compared values unless `--require-dt-msm-id 1`;
- root `qcom,board-id` pairs `(platform, subtype)` must hold the debugfs
  `qcom_socinfo/hardware_platform` in bits 7-0 of the first cell (bits 23-8
  are the platform version, logged against `platform_version`; `<0x10008 0>`
  matches platform 8) and `hardware_platform_subtype` in the second (subtype
  0 is a wildcard); SKIP when debugfs is not mounted.

Absent properties and an absent socinfo device are SKIP with the reason on
the console. A board-id mismatch, a malformed property or a non-numeric
socinfo value is FAIL with the compared values printed. The identity records
get their own "Identity expectations" row, and the area summary is printed
again after them.

## Standalone usage

```sh
./run.sh --area identity --expected-compatible qcom,<soc> --expected-model "<model>"
```

Build: base image (socinfo and `/sys/firmware/fdt` are in the default kernel);
the debugfs board-id check needs debugfs mounted and is otherwise a SKIP.
