# Libinput_Device_Enumeration_Validation

## Purpose

Check that libinput.so.10 resolves and that every /dev/input/event* node udev tags ID_INPUT=1 is enumerated by libinput list-devices (when the tool is installed) and by a ctypes path-context client (sysname must match), a bounded debug-events run starts, and a nonexistent path is rejected. SKIP when the library or an input device is absent (REQUIRE_LIBINPUT=true makes a missing library FAIL). Base build.

Level: functional. Part of the libinput device enumeration series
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
| `LIBINPUT_TIMEOUT` | `--timeout` | `20` | bound in seconds of every libinput command |

## SKIP conditions

- `libinput.so.10` not found via `ldconfig -p` or the standard and multiarch lib directories.
- No `/dev/input/event*` node, or none tagged `ID_INPUT=1` with a class libinput handles (accelerometers, joysticks and non-seat0 devices are listed on the console and not required).
- Neither the libinput tool nor python3 is available (suite specific needs are printed).

## Standalone usage

Copy the `Runner` directory to the target and run as root:

```sh
cd Runner/suites/System/Libinput_Device_Enumeration_Validation
./run.sh --help
./run.sh
```

The result is `Libinput_Device_Enumeration_Validation.res`; evidence is printed to stdout and kept under
`results/`. Root is needed to open the event nodes.

Switch-only nodes (headset-jack inputs tagged `ID_INPUT_SWITCH=1`) are logged
as "no class libinput handles" and are not required: libinput's evdev backend
only accepts lid and tablet-mode switches, so it ignores them.
Package presence per image (`libinput` is pulled in by weston in the
meta-qcom-distro images) decides SKIP versus run; a headless image without
libinput SKIPs with the missing library named on the console.
