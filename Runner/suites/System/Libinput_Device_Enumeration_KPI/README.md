# Libinput_Device_Enumeration_KPI

## Purpose

Measure libinput path-context creation and add-all-nodes time in milliseconds over SAMPLES after WARMUP passes with median, min and max reported; optional goals MAX_ADD_MS and MAX_CREATE_MS apply to the medians. Base build.

Level: kpi. Part of the libinput device enumeration series
(requirement PR77283); shared code is in `Runner/utils/lib_libinput.sh` and
`Runner/utils/libinput_client.py`.

## Image applicability

| Component | Image | Packaging |
| --- | --- | --- |
| `libinput.so.10` | base and overlay | runtime dependency of weston (meta-qcom-distro `weston-init` bbappend) from oe-core; not proven per image here |
| `libinput` tool (libinput-tools) | not expected | separate package; the ctypes client replaces it |
| `python3` | base and overlay | needed by the ctypes client |

Library absent: SKIP (FAIL with `REQUIRE_LIBINPUT=true`). Library present but
unusable (context cannot be created, tagged node missing): FAIL.

## Parameters

| YAML param | Option | Default | Meaning |
| --- | --- | --- | --- |
| `REQUIRE_LIBINPUT` | `--require-libinput` | `false` | FAIL instead of SKIP when libinput.so.10 is absent |
| `SAMPLES` | `--samples` | `20` | measured passes |
| `WARMUP` | `--warmup` | `3` | discarded warm-up passes |
| `MAX_ADD_MS` | `--max-add-ms` | `` | optional goal for the median add time (ms) |
| `MAX_CREATE_MS` | `--max-create-ms` | `` | optional goal for the median context creation time (ms) |
| `LIBINPUT_TIMEOUT` | `--timeout` | `60` | bound in seconds of the client |

## SKIP conditions

- `libinput.so.10` not found via `ldconfig -p` or the standard and multiarch lib directories.
- No `/dev/input/event*` node, or none tagged `ID_INPUT=1` with a class libinput handles (accelerometers, joysticks and non-seat0 devices are listed on the console and not required).
- Neither the libinput tool nor python3 is available (suite specific needs are printed).

## Standalone usage

Copy the `Runner` directory to the target and run as root:

```sh
cd Runner/suites/System/Libinput_Device_Enumeration_KPI
./run.sh --help
./run.sh
```

The result is `Libinput_Device_Enumeration_KPI.res`; evidence is printed to stdout and kept under
`results/`. Root is needed to open the event nodes.
