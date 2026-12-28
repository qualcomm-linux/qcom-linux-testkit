# Libinput_Device_Enumeration_Stability

## Purpose

Repeat libinput path-context create, add of every tagged node and unref (ITERATIONS, or until DURATION seconds): every iteration must add the same nodes, the file descriptor count must not grow and no new input kernel errors may appear. Base build.

Level: stability. Part of the libinput device enumeration series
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
| `ITERATIONS` | `--iterations` | `50` | context create/destroy iterations |
| `DURATION` | `--duration` | `0` | seconds to run instead of ITERATIONS, 0 uses ITERATIONS |
| `LIBINPUT_TIMEOUT` | `--timeout` | `60` | bound in seconds of each client round |

## SKIP conditions

- `libinput.so.10` not found via `ldconfig -p` or the standard and multiarch lib directories.
- No `/dev/input/event*` node, or none tagged `ID_INPUT=1` with a class libinput handles (accelerometers, joysticks and non-seat0 devices are listed on the console and not required).
- Neither the libinput tool nor python3 is available (suite specific needs are printed).

## Standalone usage

Copy the `Runner` directory to the target and run as root:

```sh
cd Runner/suites/System/Libinput_Device_Enumeration_Stability
./run.sh --help
./run.sh
```

The result is `Libinput_Device_Enumeration_Stability.res`; evidence is printed to stdout and kept under
`results/`. Root is needed to open the event nodes.
