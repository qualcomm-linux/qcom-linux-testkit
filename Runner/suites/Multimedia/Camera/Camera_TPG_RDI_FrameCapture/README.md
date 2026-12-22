# CAMSS TPG RDI frame capture

Captures frames through a runtime-selected TPG → CSID → VFE RDI → video
route per CAMSS media device. RAW capture uses `yavta`. JPEG capture uses GStreamer `v4l2src`,
`bayer2rgb`, `videoconvert`, `jpegenc` and `multifilesink`.

This validates the camera test-pattern generator and capture path, not a
physical sensor, image quality or the CAMX/libcamera stack. Physical-camera
tests retain their existing definitions and behavior.

## Requirements

- A media device bound to `qcom-camss`, exposing a native `msm_tpg` entity,
  CSID/RDI links and capture video nodes.
- Access to the media, video and TPG subdevice nodes. Use an isolated camera
  target, do not run alongside another camera application.
- `media-ctl`, `v4l2-ctl`, `python3`, and the selected capture tool.
- A writable invocation directory for logs and captured frames.

Yocto uses image-provided tools. Debian, Ubuntu and CentOS reuse installed tools
first and may recover missing mapped packages through the shared provider.
Existing image-only, package-recovery and privilege restrictions remain in
effect. If an indispensable tool/plugin is still absent, capture skips with
the missing requirement. No media download or display server is needed.

## Run

```sh
./run.sh
./run.sh --capture-method gstreamer
./run.sh --frames 20 --timeout 120
./run.sh --routes all
```

The defaults are five frames and 60 seconds per native operation. Format and
dimensions come from the active TPG pad. The pattern is the advertised
`Color bars` menu entry, not a fixed numeric index. By default, `--routes single`
selects one compatible route per CAMSS media device. It prefers already-enabled
links, then fewer conflicting links to change, with stable runtime-identity
tie-breakers. JPEG selection excludes incompatible packed Bayer formats.
Selection happens before capture, a failed selected route is not replaced by
another route to obtain PASS. No board or resource-index allowlist is used.
Use `--routes all` to test every discovered route sequentially.

Optional overrides are `--format` (a Bayer media-bus code such as
`SBGGR8_1X8`), paired `--width`/`--height`, and `--pattern` (a supported,
nonzero native menu index). Unsupported patterns skip before mutation.
JPEG capture supports unpacked 8-bit Bayer, packed RAW formats are not
silently relabeled as GStreamer unpacked formats. Use the RAW definition for
those formats. Invalid arguments fail without changing the graph.

The two YAML definitions select RAW or JPEG capture and expose `FRAMES`,
`TIMEOUT`, `ROUTES` (default `single`), `FORMAT`, `WIDTH`, `HEIGHT` and `PATTERN`. Null overrides preserve
runtime discovery.

## Results

`Camera_TPG_RDI_RAW_FrameCapture.res` or
`Camera_TPG_RDI_JPEG_FrameCapture.res` reports the selected capture method.
Native commands, routes, control values and frame counts appear on stdout and
under a unique `tpg-capture/run-*` directory below the invocation directory.

PASS requires successful route/control readback, successful finite capture,
exactly the requested number of nonempty frame files, and verified restoration
of the original pattern, affected pad formats, links and video format. Any
route failure remains FAIL even if another route passes. Signals and native
command failures also trigger restoration. A restoration failure stops further
routes and requires inspecting the retained logs before reusing the camera.
New relevant driver faults fail the test when a kernel-log delta is available.

Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
SPDX-License-Identifier: BSD-3-Clause
