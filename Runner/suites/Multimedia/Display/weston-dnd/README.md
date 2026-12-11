# weston-dnd

## Coverage scope

**Wayland client rendering validation.** This test verifies that `weston-dnd` launches
successfully, connects to the Wayland compositor, submits buffer content, and
survives the full observation window.

**No pointer drag input is supplied**, so the drag-and-drop data transfer
workflow (wl_data_device.start_drag / wl_data_offer / data transfer completion)
is not exercised. Validating DnD requires injecting controlled pointer events
through a tool such as `wtype` or `ydotool` to initiate and complete a drag
gesture — see upstream
[dnd.c#L492](https://github.com/wayland-mirror/weston/blob/530ae6c769d2fd55ea5157542654810be81a3193/clients/dnd.c#L492).

## What this test validates

- A connected DRM display exists (otherwise SKIP)
- A usable Wayland socket is available (otherwise SKIP)
- `weston-dnd` starts and runs for roughly `DURATION`
- The client attaches a real `wl_buffer` to a `wl_surface` and the compositor
  acknowledges it (buffer-release or frame-callback evidence via
  `display_wayland_proto_validate`)
- The client is not killed externally before the managed observation window
  expires (`MANAGED_TIMEOUT_EXPIRED` flag from `run_with_managed_timeout`)
- Optional: screenshot-delta validation captures while the client is alive

## What this test does NOT validate

- Drag-and-drop data transfer initiation or completion
- Pointer input event injection or gesture processing
- `wl_data_device` / `wl_data_offer` protocol exchange
- Any user-interaction-dependent code paths in weston-dnd

## Parameters (LAVA yaml `params:`)

- `DURATION` (default `30s`)
- `VALIDATE_WAYLAND_PROTO` (default `1`)
- `VALIDATE_SCREENSHOT` (default `0`)

## Logs and results

- `weston-dnd.res` contains `weston-dnd PASS/FAIL/SKIP`
- `weston-dnd_run.log` contains WAYLAND_DEBUG output when protocol validation is enabled
- `weston-dnd_stdout_*.log` contains extra logs
- Client log is replayed to LAVA stdout via `log_file_with_label`
