# weston-calibrator

## Coverage scope

**Wayland client rendering validation.** This test verifies that `weston-calibrator`
launches successfully, connects to the Wayland compositor, submits buffer
content, and survives the full observation window.

**No touch input is supplied**, so the touchscreen calibration workflow
(touch_calibrator_convert / calibration matrix output) is not exercised.
Validating calibration values requires injecting controlled touch events
through a tool such as `wtype` or `ydotool` and asserting on the resulting
calibration matrix — see upstream
[calibrator.c#L104](https://github.com/wayland-mirror/weston/blob/530ae6c769d2fd55ea5157542654810be81a3193/clients/calibrator.c#L104).

## What this test validates

- A connected DRM display exists (otherwise SKIP)
- A usable Wayland socket is available (otherwise SKIP)
- `weston-calibrator` starts and runs for roughly `DURATION`
- The client attaches a real `wl_buffer` to a `wl_surface` and the compositor
  acknowledges it (buffer-release or frame-callback evidence via
  `display_wayland_proto_validate`)
- The client is not killed externally before the managed observation window
  expires (`MANAGED_TIMEOUT_EXPIRED` flag from `run_with_managed_timeout`)
- Optional: screenshot-delta validation captures while the client is alive

## What this test does NOT validate

- Touchscreen calibration output or calibration matrix correctness
- Touch input event injection or processing
- Any user-interaction-dependent code paths in weston-calibrator

## Parameters (LAVA yaml `params:`)

- `DURATION` (default `30s`)
- `VALIDATE_WAYLAND_PROTO` (default `1`)
- `VALIDATE_SCREENSHOT` (default `0`)

## Logs and results

- `weston-calibrator.res` contains `weston-calibrator PASS/FAIL/SKIP`
- `weston-calibrator_run.log` contains WAYLAND_DEBUG output when protocol validation is enabled
- `weston-calibrator_stdout_*.log` contains extra logs
- Client log is replayed to LAVA stdout via `log_file_with_label`
