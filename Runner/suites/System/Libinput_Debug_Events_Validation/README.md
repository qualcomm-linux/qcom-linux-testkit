# Libinput_Debug_Events_Validation

## Purpose

Check that libinput debug-events starts, announces DEVICE_ADDED for every tagged event node within a bounded run and fails cleanly for a nonexistent --device. Uses the libinput tool when present, else the library API through a python3 ctypes client (libinput_dispatch and DEVICE_ADDED events). Base build.

Level: functional. Part of the libinput device enumeration series
(requirement PR77283); shared code is in `Runner/utils/lib_libinput.sh` and
`Runner/utils/libinput_client.py`.

## Image applicability

| Component | Image | Packaging |
| --- | --- | --- |
| `libinput.so.10` | base and overlay | runtime dependency of weston (meta-qcom-distro `weston-init` bbappend) from oe-core; not proven per image here |
| `libinput` tool (libinput-tools) | not shipped (absent on all 11 CI boards in LAVA run 52176754300) | the suite falls back to the ctypes client |
| `python3` | base and overlay | needed by the ctypes client |

Library absent: SKIP (FAIL with `REQUIRE_LIBINPUT=true`). Library present but
unusable (context cannot be created, tagged node missing): FAIL.

## Parameters

| YAML param | Option | Default | Meaning |
| --- | --- | --- | --- |
| `REQUIRE_LIBINPUT` | `--require-libinput` | `false` | FAIL instead of SKIP when libinput.so.10 is absent |
| `EVENTS_SECONDS` | `--seconds` | `3` | seconds `libinput debug-events` runs (tool path only; the ctypes fallback dispatches once and ignores it) |
| `LIBINPUT_TIMEOUT` | `--timeout` | `20` | bound in seconds of every libinput command |

## SKIP conditions

- `libinput.so.10` not found via `ldconfig -p` or the standard and multiarch lib directories.
- No `/dev/input/event*` node, or none tagged `ID_INPUT=1` with a class libinput handles (accelerometers, joysticks and non-seat0 devices are listed on the console and not required).
- Neither the libinput tool nor python3 is available.

## Standalone usage

Copy the `Runner` directory to the target and run as root:

```sh
cd Runner/suites/System/Libinput_Debug_Events_Validation
./run.sh --help
./run.sh
```

The result is `Libinput_Debug_Events_Validation.res`; evidence is printed to stdout and kept under
`results/`. Root is needed to open the event nodes.
