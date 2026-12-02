# weston-content_protection

Runs `weston-content_protection` under a working Wayland session (existing Weston or private Weston started by helpers) and validates that the client exercises the `weston_content_protection` Wayland protocol extension (HDCP content-protection negotiation).

`weston-content_protection` is a Weston demo client that renders a simple SHM-backed surface and requests a content-protection level from the compositor through the `weston_content_protection` protocol extension, rather than exercising the EGL/GLES path (`weston-simple-egl`) or the `linux-dmabuf` buffer-sharing path (`weston-simple-dmabuf-egl`). The content-protection protocol extension is compositor-config and backend dependent, so this test treats a compositor that does not advertise the protocol as SKIP rather than FAIL.

On CentOS, the shared dependency path provides `weston`, `weston-demo`, `seatd`, and `egl-utils`. With `--allow-relaunch`, the test starts `seatd.service` when needed, launches Weston on the selected DRM device, and adopts the generated Wayland socket.

## What this test validates

- A connected DRM display exists (otherwise SKIP)
- A usable Wayland socket is available (otherwise SKIP)
- The compositor advertises the `weston_content_protection` protocol global (otherwise SKIP, detected from an early client exit plus matching log markers)
- `weston-content_protection` runs for roughly `DURATION`
- Optional:
  - Wayland protocol activity validation using `WAYLAND_DEBUG=1` capture
  - `weston_content_protection` protocol marker detection (logged, not gated)
  - Screenshot delta validation if screenshot tools exist and permissions allow

## Parameters (LAVA yaml `params:`)

- `DURATION` (default `30s`)
- `WAIT_SECS` (default `10`)
  - Weston runtime readiness timeout in seconds.
- `ALLOW_RELAUNCH` (default `0`)
  - When set to `1`, allows recovery of an existing managed Weston runtime.
- `VALIDATE_WAYLAND_PROTO` (default `1`)
  - When enabled, the script captures `WAYLAND_DEBUG=1` output, checks for `create_surface` and `commit`, and looks for `weston_content_protection` protocol markers (logged as a warning only, not gated, since marker names can vary across client/Weston protocol versions).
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
cd Runner/suites/Multimedia/Display/weston-content_protection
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
- `weston-content_protection` is present in `PATH`
- The compositor supports the `weston_content_protection` protocol
- The client runs for the configured `DURATION` without an unexpected exit
- Wayland protocol validation passes (when enabled)

### FAIL

- `weston-content_protection` exits unexpectedly before `DURATION` elapses (for a reason other than an unsupported protocol)
- `weston-content_protection` exits too quickly (within 1 second of launch)
- Wayland protocol validation finds no protocol activity
- Screenshot delta validation finds no visible change (when enabled)

### SKIP

- No connected display is detected
- No usable Weston runtime is available
- `weston-content_protection` binary is not present in `PATH`
- The compositor does not advertise the `weston_content_protection` protocol extension (detected from an early client exit with a matching log marker)

## Logs and results

- `weston-content_protection.res` contains `weston-content_protection PASS/FAIL/SKIP`
- `weston-content_protection_run.log` contains `WAYLAND_DEBUG` output when protocol validation is enabled
- `weston-content_protection_stdout_*.log` contains extra logs (including screenshot helper output)
