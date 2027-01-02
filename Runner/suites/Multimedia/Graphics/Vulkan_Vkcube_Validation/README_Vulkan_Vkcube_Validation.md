# Vulkan_Vkcube_Validation

Functional validation of the vulkan-tools cube clients (`vkcube`, C, and
`vkcubepp`, C++) on the hardware Vulkan device. Serves PR39632 and PR55095.
Base build (Mesa Turnip) and overlay build (Qualcomm Adreno driver, with
`/dev/kgsl-3d0` held by the client).

## What it checks
1. `vulkaninfo --summary`: at least one `PHYSICAL_DEVICE_TYPE_INTEGRATED_GPU`
   named Adreno or Turnip; llvmpipe/lavapipe are never accepted. apiVersion
   and driverVersion are logged. The clients are pinned with `--gpu_number`.
2. For each client and WSI (`wayland` under Weston via `weston_prepare_runtime`,
   `display` = VK_KHR_display with Weston stopped and restored on exit):
   `--c FRAMES` in every present mode `vulkaninfo` lists for the surface that
   the clients accept (fifo, immediate, mailbox, fifo_relaxed); fifo always runs.
   The client must exit 0 inside the deadline (vkcube quits after the frame
   count), without `VK_ERROR_DEVICE_LOST` and without naming a software device.
3. Fifo frame rate from elapsed time must reach `VK_FPS_FLOOR_PCT` percent of
   the connector refresh (budget = frames / (pct x refresh) + start-up allowance).
   If the refresh cannot be detected the floor is logged as not evaluated.
4. Overlay build: `/dev/kgsl-3d0` must appear in `/proc/PID/fd` of the client.
5. `vkcube --validate` (when `VK_LAYER_KHRONOS_validation` is installed, or
   forced with `--validate 1`) must log no `VUID-` message.
6. `kernel_fault_scan` over the whole run: no oops, WARNING, lockup, SMMU fault.


## Client binary
The cube client is taken from `--binary PATH` (YAML `BINARY`: a vkcube the
user pushed anywhere on the target, under any name), else from the directory
the CI controller staged the hosted standalone `Graphics/vkcube` (ARM64 ELF)
in (`--app-dir`, YAML `APP_FALLBACK_DIR`), else from `PATH` (the image: Debian
and Ubuntu `vulkan-tools` ship `vkcube` and `vkcubepp`). `vkcubepp` comes from
the staged directory or `PATH` only. Nothing is downloaded. A missing client
is skipped; a `--binary` that does not exist or cannot be made executable is
a FAIL.

```
./run.sh --binary /opt/tools/vkcube --binaries vkcube
```

## Parameters (YAML and CLI)
| YAML param | option | default |
|---|---|---|
| VK_FRAMES | --frames | 1000 |
| VK_TIMEOUT | --timeout | 120 |
| VK_BINARIES | --binaries | "vkcube vkcubepp" |
| BINARY | --binary | unset (vkcube pushed to the target) |
| APP_FALLBACK_DIR | --app-dir | unset (vkcube staged by the CI controller) |
| VK_WSI_LIST | --wsi | "wayland display" |
| VK_FPS_FLOOR_PCT | --fps-floor-pct | 90 |
| VK_STARTUP_ALLOW | --startup-allow | 2 |
| VK_VALIDATE | --validate | auto |
| VK_WAIT_SECS | --wait-secs | 10 |

## Standalone usage
Copy the repository `Runner` tree to the target and run
`./Runner/suites/Multimedia/Graphics/Vulkan_Vkcube_Validation/run.sh [options]`.
No LAVA is needed. The verdict is written to `Vulkan_Vkcube_Validation.res`,
evidence (per-run logs, `runs.tsv`, vulkaninfo captures, kernel scans) to
`results/Vulkan_Vkcube_Validation` below the current directory. A bad option
publishes FAIL.

## SKIP conditions
- vulkaninfo absent, or none of the requested clients is provided by
  `--binary`, `--app-dir` or `PATH`. Yocto builds vulkan-tools with
  `-DBUILD_CUBE=OFF`, so vkcube is not on Yocto images; push one and pass
  `--binary`, let CI stage the hosted vkcube, or run on a distro whose
  vulkan-tools package ships vkcube (Debian, Ubuntu).
- No Adreno/Turnip INTEGRATED_GPU device (only software rasterizers).
  When `vulkaninfo --summary` fails before listing any device while a GPU
  node (`/dev/dri/renderD*`, `/dev/kgsl-3d0`) exists and a Vulkan ICD
  manifest is installed, the suite FAILs instead: the Vulkan stack is
  broken, not absent. It also FAILs when a hardware ICD (Mesa
  `freedreno_icd*.json` or `adrenovk.json`) and a GPU node are installed but
  only software devices are listed: the image ships the GPU driver and it
  does not enumerate.
- wayland: no usable Weston runtime (or a GNOME desktop session).
- display: no connected connector, or VK_KHR_display not exposed.
- No variant ran at all.

The display WSI stops the compositor; it is restored in the exit trap.
Boards without a connected display run the Wayland variants only and SKIP the
display variant.

## Image applicability
From the meta-qcom packaging (`recipes-products/images/`):

| Image | Vulkan stack shipped | Expected verdict |
|-------|----------------------|------------------|
| base (`qcom-multimedia-image`) | `vulkan-tools` (vulkaninfo) through `packagegroup-qcom-utilities-gpu-utils` (image line 27); Mesa Turnip, since meta-qcom `mesa.bbappend` enables `freedreno` (oe-core `mesa.inc` line 155 adds the freedreno Vulkan driver); `qcom-multimedia-image.bbappend` lists `libvulkan-adreno1` in BAD_RECOMMENDATIONS | SKIP: no cube client (`vulkan-tools` is built with `-DBUILD_CUBE=OFF`) unless `--binary` or the staged vkcube provides one; FAIL when Turnip lists no device |
| overlay (`qcom-multimedia-proprietary-image`) | base content plus `qcom-adreno` (image line 26, installs `adrenovk.json`) and `kgsl-dlkm` (line 21) | as base, with the Adreno ICD expected to enumerate |
| debug, RT (`ci/debug.yml`, `ci/linux-qcom-rt-6.18.yml`) | same packages as the image they build; only `local.conf` and the kernel change | same as that image |

With a provisioned cube client, every image is expected to PASS.

## Notes on the frame-rate floor

- The floor is frames / (frames / (pct x refresh) + start-up allowance). The 2 s
  start-up allowance (instance, swapchain and first-frame setup) is an assumption
  to tune from LAVA data; the RESULT line prints the measured percentage of the
  connector refresh (`refresh_pct`) so the effective margin is visible.
- The `--validate` run does not evaluate the floor (validation layer overhead);
  it checks exit status, deadline and VUID errors only.
- The `/dev/kgsl-3d0` holder check on overlay needs at least 3 one-second fd
  samples; shorter runs only log a warning.
