# Weston client coexistence

Runs a selected set of Weston demo clients concurrently against an existing
Weston socket. It does not start, restart or reconfigure the compositor.

| Scenario | Concurrent clients | Extra evidence |
|---|---|---|
| `three-resources` (default) | 3 × multi-resource | Configured window buffers |
| `three-subsurfaces` | 3 × subsurfaces | Child surface buffer commits |
| `nine-mixed` | 3 × each resizor, presentation-shm, scaler | Valid presentation timestamps |
| `egl-damage` | simple-egl + simple-damage | Damage and completed frame callback |
| `egl-shm` | simple-egl + simple-shm | Configured window buffers |
| `egl-presentation` | simple-egl + presentation-shm | Valid presentation timestamps |
| `egl-calibrator-clickdot` | EGL `-f`, EGL normal, calibrator, clickdot | Fullscreen request |
| `egl-modes` | EGL `-f`, EGL normal, EGL `-o` | Fullscreen request and opaque region |

Every client must remain alive for the entire observation interval, acknowledge
an xdg configure and commit a non-null buffer to its own toplevel surface.
The selected compositor must retain its PID/start identity and socket inode.
New display/GPU errors in readable kernel captures fail the test. Historical
errors are logged but do not fail this invocation. Unavailable kernel logs are
reported as a diagnostic limitation, not a clean kernel-health result.

## Run

```sh
./run.sh --scenario nine-mixed --duration 30
./run.sh --scenario egl-modes --socket /run/wayland-0 --client-dir /opt/weston/bin
```

`--duration` is 5..300 seconds, default 30. `--socket` overrides the Wayland
environment, otherwise the existing environment or discovered socket is used.
The caller needs access to the socket and the listener's `/proc` identity.
`--client-dir` overrides every selected executable without changing PATH.
Only readable regular files are accepted, owner execution is enabled only for
files owned by the calling user. Invalid explicit paths fail, incompatible
executables fail when launched, and are never replaced by a different binary.

Installed commands are reused. Yocto remains image-managed. Debian/Ubuntu use
the shared `weston-runtime` package set and CentOS uses its `weston-demo`
mapping when commands are missing, subject to provider recovery, root and
image-only restrictions. If the complete workload is still unavailable, the
scenario skips without launching a reduced set.

Each YAML selects one scenario and forwards `DURATION`, optional `SOCKET`
and `CLIENT_DIR` parameters. The result file is
`Weston_Client_Coexistence.res`, with a distinct result ID per scenario.
Artifacts are under `./weston-client-coexistence/run-*`. Decisive protocol
evidence, client log tails and classified kernel findings are also printed.
The `runtime` subdirectory retains process snapshots around cleanup and,
when available, the selected system service's exit state and recent journal.
These diagnostics are printed to stdout too. Client wait statuses are logged
alongside test-issued cleanup signals, not treated alone as crash evidence.

## Scope

Use an isolated test session, these windows temporarily obscure other windows.
No input injection is performed. The calibrator variant does not validate
touch calibration, multi-resource does not validate timed keyboard/pointer
resource creation, and the EGL variants do not impose an FPS threshold.
Use the existing dedicated single-client suites for their stronger individual
checks. Occlusion or an unsuitable compositor configuration can prevent
presentation feedback, inspect the retained log rather than treating survival
alone as PASS.

The framebuffer contents, granted fullscreen state, hardware acceleration and
physical DP/HDMI scanout are not certified. WAYLAND_DEBUG hides xdg state-array
contents. A pre-existing headless compositor can satisfy this userspace
contract, but the suite never silently creates a headless/Pixman fallback.
A missing presentation extension skips that whole scenario, an advertised
extension without valid feedback fails.

Design follows Weston 16.0.2 `clients/multi-resource.c`, `subsurfaces.c`,
`simple-egl.c`, `simple-damage.c`, `presentation-shm.c` and `calibrator.c`.
The meta-qcom Weston append retains the upstream clients. Runtime protocol
evidence is required regardless of the image's package revision.

Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
SPDX-License-Identifier: BSD-3-Clause
