# Weston fullscreen request

Runs `weston-fullscreen -f` against an existing Weston. The upstream client
defaults to windowed mode without `-f`.

PASS requires a fullscreen request on the tested xdg toplevel, a matching
configure acknowledgement, a non-null buffer commit on that window and survival
of both client and selected compositor throughout the observation interval.
This checks request and submission, not granted fullscreen state, pixel
correctness or physical scanout. WAYLAND_DEBUG does not decode the returned
xdg state array. No compositor or display mode is changed by the runner.

```sh
./run.sh --duration 30
./run.sh --socket /run/wayland-0 --binary /opt/weston/bin/weston-fullscreen
```

`--duration` accepts 5..300 seconds, default 30. The optional socket overrides
the existing Wayland environment and automatic discovery. The caller needs
socket access and permission to read the listener's `/proc` identity.
An explicit binary overrides PATH and dependency recovery. It must be a
readable regular file, owner execution is enabled only for caller-owned files.
An invalid override or a launched client failure is FAIL.

Installed clients are reused. Missing clients use the shared Weston package
provider on Debian, Ubuntu and CentOS, with existing root/recovery/image-only
restrictions preserved. Yocto uses image-provided clients only. Missing clients
after recovery, or an unidentifiable existing Weston, produce SKIP. The test
does not create a headless fallback or restart a system compositor.

The YAML forwards `DURATION`, optional `SOCKET` and `BINARY`.
Result: `Weston_Fullscreen_Request.res`.
Artifacts: `./weston-fullscreen-request/run-*`.
Protocol evidence, client log tail and kernel findings are printed to stdout.
The `runtime` subdirectory also retains process snapshots around cleanup and
available service exit state/journal evidence, replayed to stdout. Client wait
statuses are accompanied by the cleanup signals issued by the test.
New display/GPU kernel errors fail the test, historical errors are diagnostic.
Unavailable kernel captures are reported as a limitation, not a kernel PASS.
Only the client launched by this invocation is stopped, cleanup failure fails
the test. Run in an isolated session because the window can obscure the desktop.

Design follows Weston 16.0.2 `clients/fullscreen.c` and the xdg-shell path in
`clients/window.c`, reached through meta-qcom's Weston recipe append.

Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
SPDX-License-Identifier: BSD-3-Clause
