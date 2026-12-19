# weston-simple-dmabuf-egl

Runs `weston-simple-dmabuf-egl` under a working Wayland session (existing Weston or private Weston started by helpers) and validates that the client actually exercised Wayland, EGL/GLES rendering, and the `linux-dmabuf` buffer-sharing protocol.

`weston-simple-dmabuf-egl` is an EGL/GLES client that allocates its render buffers through GBM and shares them with the compositor over the Wayland `linux-dmabuf` protocol (zero-copy DMA-BUF import), instead of through EGL's `wl_egl_window`/`EGLSurface` path (`weston-simple-egl`) or CPU shared-memory buffers (`weston-simple-damage`/`weston-flower`). It validates that the compositor's DMA-BUF import and `linux-dmabuf` protocol paths function correctly end to end with real GPU-backed buffers. Because this client requires a working GBM backend and GPU renderer, both are explicitly gated (SKIP) when unavailable so the test only reports PASS when the hardware DMA-BUF path was actually exercised.

On CentOS, the shared dependency path provides `weston`, `weston-demo`, `seatd`, and `egl-utils`. With `--allow-relaunch`, the test starts `seatd.service` when needed, launches Weston on the selected DRM device, and adopts the generated Wayland socket.

## What this test validates

- A connected DRM display exists (otherwise SKIP)
- A usable Wayland socket is available (otherwise SKIP)
- A usable GBM backend exists on the active graphics stack (otherwise SKIP, overlay only)
- The active EGL renderer is a real GPU/hardware pipeline, not CPU/software (otherwise SKIP)
- `weston-simple-dmabuf-egl` runs for roughly `DURATION`
- Optional:
  - Wayland protocol activity validation using `WAYLAND_DEBUG=1` capture
  - `linux-dmabuf` (`zwp_linux_dmabuf_v1`/`zwp_linux_buffer_params_v1`) protocol marker detection
  - Screenshot delta validation if screenshot tools exist and permissions allow

## Parameters (LAVA yaml `params:`)

- `DURATION` (default `30s`)
- `WAIT_SECS` (default `10`)
  - Weston runtime readiness timeout in seconds.
- `ALLOW_RELAUNCH` (default `0`)
  - When set to `1`, allows recovery of an existing managed Weston runtime.
- `VALIDATE_WAYLAND_PROTO` (default `1`)
  - When enabled, the script captures `WAYLAND_DEBUG=1` output and validates the full DMA-BUF pipeline: buffer creation (`zwp_linux_buffer_params_v1.create`), buffer attachment (`wl_surface.attach` with a `wl_buffer`), and frame progress (`wl_surface.frame` callback completed). A client that only commits an empty surface without completing the DMA-BUF path will FAIL.
- `VALIDATE_SCREENSHOT` (default `0`)
  - When enabled, tries to capture before and after screenshots and checks for delta.
  - If screenshots are unauthorized or tool is missing, screenshot validation is skipped.

## Command line options

```text
--auto                    Reuse and validate the active graphics stack (default)
--base                    Require the active MSM/freedreno base stack
--overlay                 Require the active KGSL/Adreno overlay stack
--wait-secs N             Weston readiness timeout (default: 10)
--allow-relaunch          Allow recovery of an existing managed Weston runtime
--no-allow-relaunch       Do not allow managed Weston recovery (default)
--validate-wayland-proto  Require Wayland protocol evidence (default)
--no-validate-wayland-proto
--validate-screenshot     Enable screenshot-delta validation
--no-validate-screenshot  Disable screenshot-delta validation (default)
-h, --help                Show usage
```

## How to run

```sh
cd Runner/suites/Multimedia/Display/weston-simple-dmabuf-egl
chmod +x run.sh
./run.sh
```

Run with Weston relaunch allowed:

```sh
./run.sh --allow-relaunch
```

Run requiring the base graphics stack:

```sh
./run.sh --base
```

## Expected result

### PASS

- A connected display is detected
- A usable Weston runtime is available
- A usable GBM backend and a real GPU EGL renderer are available
- `weston-simple-dmabuf-egl` is present in `PATH`
- The client runs for the configured `DURATION` without an unexpected exit
- Wayland protocol validation passes (when enabled)

### FAIL

- `weston-simple-dmabuf-egl` exits unexpectedly before `DURATION` elapses
- `weston-simple-dmabuf-egl` exits too quickly (within 1 second of launch)
- Wayland protocol validation finds no surface creation or commit
- DMA-BUF buffer creation was not detected in WAYLAND_DEBUG output (the linux-dmabuf path was not exercised)
- DMA-BUF buffer was created but never attached to a surface (client stalled after allocation)
- DMA-BUF buffer was attached but no frame progress was detected (compositor did not process the buffer)
- Screenshot delta validation finds no visible change (when enabled)

### SKIP

- No connected display is detected
- No usable Weston runtime is available
- No Qualcomm MSM GBM backend is found for the active overlay stack
- A CPU/software EGL renderer is detected (no real GPU pipeline)
- `weston-simple-dmabuf-egl` binary is not present in `PATH`

## Logs and results

- `weston-simple-dmabuf-egl.res` contains `weston-simple-dmabuf-egl PASS/FAIL/SKIP`
- `weston-simple-dmabuf-egl_run.log` contains `WAYLAND_DEBUG` output when protocol validation is enabled
- `weston-simple-dmabuf-egl_stdout_*.log` contains extra logs (including screenshot helper output)
