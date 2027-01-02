# weston-image

Runs `weston-image` under a working Wayland session (existing Weston or private Weston started by helpers) and validates that the client actually exercised Wayland.

`weston-image` requires an image file (PNG/JPEG) as input. If no image file is provided via the `IMAGE_FILE` environment variable or `--image-file` option, the test will SKIP.

On CentOS, the shared dependency path provides `weston`, `weston-demo`, `seatd`, and `egl-utils`. With `--allow-relaunch`, the test starts `seatd.service` when needed, launches Weston on the selected DRM device, and adopts the generated Wayland socket.

## What this test validates

- A connected DRM display exists (otherwise SKIP)
- A usable Wayland socket is available (otherwise SKIP)
- A readable image file is provided (otherwise SKIP)
- GPU acceleration is active when `display_is_cpu_renderer` helper exists (otherwise SKIP)
- `weston-image` runs for roughly `DURATION`
- Optional:
  - Wayland protocol activity validation using `WAYLAND_DEBUG=1` capture
  - Screenshot delta validation if screenshot tools exist and permissions allow

## Parameters (LAVA yaml `params:`)

- `IMAGE_FILE` (required) — path to a PNG or JPEG image file to display
- `DURATION` (default `30s`)
- `VALIDATE_WAYLAND_PROTO` (default `1`)
  - When enabled, the script captures `WAYLAND_DEBUG=1` output and checks for `create_surface` and `commit`.
- `VALIDATE_SCREENSHOT` (default `0`)
  - When enabled, tries to capture before and after screenshots and checks for delta.
  - If screenshots are unauthorized or tool is missing, screenshot validation is skipped.

## Running the test

Via `run-test.sh` with the `--image-file` CLI option:

```sh
Runner/run-test.sh weston-image --image-file /path/to/image.png
```

Or via the `IMAGE_FILE` environment variable:

```sh
IMAGE_FILE=/path/to/image.png Runner/run-test.sh weston-image
```

If no image file is provided, the test will SKIP.

## Logs and results

- `weston-image.res` contains `weston-image PASS/FAIL/SKIP`
- `weston-image_run.log` contains WAYLAND_DEBUG output when protocol validation is enabled
- `weston-image_stdout_*.log` contains extra logs (including screenshot helper output)
