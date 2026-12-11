# modetest

## Overview

`modetest` validates KMS mode-setting on the target using the libdrm
`modetest` userspace utility. Unlike the Weston/Wayland client tests in this
suite, `modetest` talks directly to the kernel KMS driver via
`drmModeSetCrtc()`, bypassing the Wayland/Weston compositor entirely. This
makes it useful for isolating DRM/KMS driver issues from compositor-level
issues.

Because `modetest` needs exclusive DRM master ownership of the display
device, this test:

1. Confirms `/usr/bin/modetest` (or the path supplied via
   `--modetest-path` / `MODETEST_BIN`) exists and is executable. Since
   `modetest` is expected to be preinstalled on all supported target images,
   a missing/non-executable binary is treated as a hard **FAIL**.
2. Confirms at least one DRM connector is connected (`display_debug_snapshot`
   / `display_log_snapshot_and_require_connector`). No connected display is a
   **SKIP**.
3. Stops the running Weston compositor (if any) so that `modetest` can
   acquire DRM master.
4. Runs `modetest -M <module> -c` (or `-D <device>` when `--device` is
   explicitly supplied — see "Device/module selection" below) to list
   connectors, and resolves a numeric connector id either from
   `--connector-id` or by auto-detecting the primary connected connector
   and matching its sysfs name against the connector table. It also
   resolves the matching `/sys/class/drm/cardN-*` entry for that connector,
   regardless of whether the id was auto-detected or supplied explicitly,
   so the real applied mode can be read back later.
5. Resolves a mode name either from `--mode-name` or by reading the first
   line of `/sys/class/drm/<connector>/modes`.
6. Launches `modetest -M <module> -s <connector_id>:<mode_name>` **in the
   background**, with its stdin attached to a FIFO held open by a helper
   process (see "Why the mode must be held" below — this is required for
   modetest to actually *hold* the mode instead of exiting almost
   immediately), waits a short settle period (`--settle`, default `3`s),
   then **positively verifies** the mode was actually applied by reading
   the live CRTC state from DRM debugfs
   (`/sys/kernel/debug/dri/<card>/state`, via `lib_display.sh`'s
   `display_connector_cur_mode`) and comparing it against the requested
   resolution/refresh.
7. Holds the mode for the remainder of the configured `--timeout`,
   **actively polling** modetest throughout that remaining period (not a
   single blind `sleep`) so that any unexpected exit — at any point, with
   any exit status, including `0` — is detected and treated as a failure.
   Only after the full configured duration has been held successfully does
   the test deliberately kill the background `modetest` process and its
   stdin-holder helper.
8. Restores the Weston runtime unconditionally (success or failure) via the
   EXIT/signal traps and an explicit restore step, so later tests in the same
   run are not left without a working compositor.

## Device/module selection

`modetest`'s `-c` option takes **no argument** — it is a standalone flag
that lists connectors. Driver/device selection is instead done via:

- `-M <module>` — a DRM **driver name** (e.g. `msm`), or
- `-D <device>` — an explicit DRM device node (e.g. `/dev/dri/card0`).

Passing a driver/module name directly after `-c` (e.g. `modetest -c
msm_drm`) is accepted by `getopt` only because `-c` takes no argument — the
following token is parsed as an unrelated positional argument, **not** as a
device selector.

This test uses `-M <module>` (default `msm`, overridable via `--module` /
`MODETEST_MODULE`) by default for every invocation (connector listing AND
mode-setting), since this is the option proven to work reliably across
target `modetest` builds. Some `modetest` builds instead expect `-D` to
receive a DRM **busid string** rather than a plain `/dev/dri/cardN` path,
and fail with `No such device` if given one — so `-D <device>` is used only
when the caller explicitly supplies `--device` / `MODETEST_DEVICE`.

## Why the mode must be held open with a FIFO

`modetest -s <connector>:<mode>` is designed to perform the mode-set and
then **block, waiting on stdin**, so the test pattern stays displayed until
the user presses Ctrl-C (or stdin is otherwise closed/EOF'd). This is how it
behaves when run directly in an interactive terminal.

When launched from a non-interactive script with its stdin inherited from
something that reports an immediate EOF (e.g. `/dev/null`, or a closed
pipe), `modetest` instead reads EOF right away on its first attempt and
exits almost instantly — which makes the mode flash briefly rather than
being held for any meaningful duration, even though the mode-set itself
still fully completes.

To faithfully reproduce the real interactive "hold" behavior, this test:

- Creates a named pipe (FIFO).
- Starts a small background helper process that opens the FIFO for writing
  and simply sleeps, so there is always an open writer and reads on the
  other end never see EOF.
- Launches `modetest` with its stdin redirected from that FIFO.

Both the helper and `modetest` are torn down together once the configured
hold duration elapses (or immediately, via the signal traps, if the test is
interrupted).

## Important: why this test does NOT simply trust the process exit code

Even with the mode genuinely held open, the process's exit/termination code
by itself is still **not** reliable evidence that the mode was actually
applied in hardware — a bounded-timeout kill of the process only proves the
process was *terminated after N seconds*, not that `drmModeSetCrtc()`
actually succeeded. Trusting rc 124/143 (or any kill-induced code) alone as
"proof the mode was set" would be a weak, indirect signal.

To avoid that, this test instead:

- Runs `modetest` in the background with its stdin held open as above.
- After a short settle period, reads back the **actual** mode programmed
  into the CRTC from DRM debugfs state and compares it to what was
  requested. This is the real, authoritative pass/fail signal.
- Treats **any** exit of the background `modetest` process — whether during
  the initial settle period or at any point during the remaining hold
  period, and regardless of its exit status (even `0`) — as an unambiguous
  FAIL. Because stdin is deliberately held open via the FIFO, `modetest`
  should never exit naturally; if it does, something went wrong even if the
  exit status happens to be zero. The remaining hold period is actively
  polled (not covered by a single blind `sleep`) so a mid-hold exit cannot
  go unnoticed, and the real captured exit status is reported. This
  child-initiated exit is explicitly distinguished from, and always takes
  priority over, the deliberate test-initiated termination performed only
  after the full configured duration has been held successfully.
- Falls back to a best-effort, clearly-logged rc-based assessment only if
  debugfs state cannot be resolved/read on this particular image (e.g.
  debugfs unavailable or unmounted) — it never silently claims a stronger
  guarantee than it can actually provide.

## Manual reproduction

```sh
/usr/bin/modetest -M msm -c
/usr/bin/modetest -M msm -s 32:1920x1080-60
# or, using an explicit DRM device node:
/usr/bin/modetest -D /dev/dri/card0 -c
/usr/bin/modetest -D /dev/dri/card0 -s 32:1920x1080-60
```

## Usage

```sh
./run.sh [--modetest-path BINARY_PATH] [--module NAME] [--device /dev/dri/cardN] \
         [--connector-id ID] [--mode-name WxH[-Hz]] \
         [--timeout SECONDS] [--settle SECONDS]
```

| Option / Env var          | Default              | Description                                             |
|----------------------------|----------------------|----------------------------------------------------------|
| `--modetest-path` / `MODETEST_BIN` | `/usr/bin/modetest` | Path to the `modetest` binary.                   |
| `--device` / `MODETEST_DEVICE`     | (unset)             | Explicit DRM device node (e.g. `/dev/dri/card0`), passed to modetest via `-D`. Only used when explicitly supplied. |
| `--module` / `MODETEST_MODULE`     | `msm`               | DRM driver *name* (modetest's `-M`), used by default for every invocation. |
| `--connector-id` / `CONNECTOR_ID`  | auto-detected       | Numeric modetest connector id to mode-set.       |
| `--mode-name` / `MODE_NAME`        | auto-detected        | Mode string, e.g. `1920x1080-60`.                |
| `--timeout` / `MODETEST_TIMEOUT`   | `15`                 | Total time (seconds) to hold the mode/pattern before tearing it down. |
| `--settle` / `MODETEST_SETTLE`     | `3`                  | Time (seconds) to wait after launching modetest before reading back the applied mode from DRM debugfs state. Clamped to `MODETEST_TIMEOUT` if larger. |

## Pass / Fail / Skip criteria

**FAIL**
- `/usr/bin/modetest` (or the configured override path) does not exist or
  cannot be made executable (`chmod +x` also fails). This is a hard
  requirement failure since `modetest` is expected to be preinstalled.
- `MODETEST_TIMEOUT` is not a positive integer, or `MODETEST_SETTLE` is not
  a non-negative integer.
- The resolved `CONNECTOR_ID` is not a positive integer.
- `MODE_NAME` was not supplied and could not be auto-detected from
  `/sys/class/drm/<connector>/modes`.
- Weston could not be stopped before the modetest run.
- Weston could not be restarted after the modetest run. This takes
  precedence over the modetest result itself, since leaving the compositor
  down would otherwise silently break every later test in the same run.
- The stdin FIFO required to hold modetest open could not be created.
- `modetest` exits **on its own** at any point before the full configured
  hold duration elapses — whether during the initial settle period or
  during the remaining (actively polled) hold period — with **any** exit
  status, including `0`. Since its stdin is deliberately held open via a
  FIFO, it should never exit naturally; any such exit indicates a genuine
  problem (bad connector, bad mode, DRM master unavailable, a crash, etc.),
  not a successful hold. This is distinguished from, and always takes
  priority over, the expected test-initiated termination performed only
  after the full duration is held successfully.
- DRM debugfs state was successfully read, but the actual programmed CRTC
  resolution (or refresh rate, when one was requested, with ±1Hz
  tolerance) does **not** match the requested mode. This is the primary,
  hardware-level confirmation check for this test.
- The modetest output log contains a recognizable libdrm/modetest-level
  setup or mode-set failure string — including pre-modeset failures such as
  dumb-buffer/framebuffer allocation errors that occur *before*
  `drmModeSetCrtc()` is ever reached — regardless of exit code or debugfs
  state. This check runs ahead of the final result decision so it can veto
  an otherwise debugfs-"verified" PASS that would otherwise be produced by
  a CRTC mode left over from a prior run/boot.

**SKIP**
- No connected DRM display is found (checked before any mode-set is
  attempted).
- `--connector-id` was not supplied and the primary connector could not be
  auto-detected, or its modetest connector id could not be resolved from the
  connector table.

**PASS**
- DRM debugfs state confirms the CRTC is actually programmed to the
  requested resolution (and refresh rate, when requested), no failure
  string is found in modetest's output, and Weston (if it was running) was
  successfully restored afterwards.
- If DRM debugfs state could not be resolved/read at all on this image
  (e.g. no debugfs mount or no matching sysfs connector), a **best-effort**
  PASS is granted instead, based on modetest holding the mode for the full
  configured duration without an early error and no failure string in the
  log. This weaker fallback path is explicitly logged as such so it is
  never confused with the stronger, debugfs-verified PASS.

## Output artifacts

- `modetest_connectors.log` — raw output of `modetest -M <module> -c` (or
  `-D <device> -c` when `--device` is supplied) used for connector-id
  auto-detection, connector-name resolution, and diagnosis.
- `modetest_run.log` — output of the backgrounded `modetest -M <module> -s
  <connector_id>:<mode_name>` invocation.
- `modetest.res` — final PASS/FAIL/SKIP result consumed by the test
  framework / LAVA.
