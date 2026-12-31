# Vulkan_Vkcube_KPI

Frame-rate measurement: one discarded warm-up launch, then SAMPLES launches of FRAMES frames; fps = frames / elapsed (includes process start-up). Median, min and max are logged and written to `kpi.tsv`. The goal is optional and never invented: FAIL only when VK_MIN_FPS is supplied and the median misses it, or a launch fails. Serves PR39632 and PR55095. Base build (Turnip) and overlay build (Adreno).
The Wayland WSI under Weston is used with `--gpu_number` pinned to the hardware
device found by `vulkaninfo --summary` (INTEGRATED_GPU named Adreno or Turnip).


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
| YAML | option | default |
|---|---|---|
| VK_SAMPLES | --samples | 5 |
| VK_MIN_FPS | --min-fps | 0 (report only) |
| VK_FRAMES | --frames | 1000 |
| VK_TIMEOUT | --timeout | 120 |
| VK_BINARIES | --binaries | vkcube vkcubepp |
| BINARY | --binary | unset (vkcube pushed to the target) |
| APP_FALLBACK_DIR | --app-dir | unset (vkcube staged by the CI controller) |
| VK_PRESENT | --present | fifo |
| VK_WAIT_SECS | --wait-secs | 10 |

## Standalone usage
Copy the `Runner` tree to the target and run
`./Runner/suites/Multimedia/Graphics/Vulkan_Vkcube_KPI/run.sh [options]` without LAVA.
The verdict is in `Vulkan_Vkcube_KPI.res`, evidence in `results/Vulkan_Vkcube_KPI`. A bad option
publishes FAIL. Each launch's failure prints the tail of the client log.

## SKIP conditions
- vulkaninfo absent, or no client from `--binary`, `--app-dir` or `PATH`
  (Yocto builds vulkan-tools without vkcube; push one and use `--binary`).
- No Adreno/Turnip INTEGRATED_GPU device.
  When `vulkaninfo --summary` fails before listing any device while a GPU
  node (`/dev/dri/renderD*`, `/dev/kgsl-3d0`) exists and a Vulkan ICD
  manifest is installed, the suite FAILs instead: the Vulkan stack is
  broken, not absent. It also FAILs when a hardware ICD (Mesa
  `freedreno_icd*.json` or `adrenovk.json`) and a GPU node are installed but
  only software devices are listed: the image ships the GPU driver and it
  does not enumerate.
- No usable Weston runtime or a GNOME desktop session.

## Image applicability
From the meta-qcom packaging (`recipes-products/images/`):

| Image | Vulkan stack shipped | Expected verdict |
|-------|----------------------|------------------|
| base (`qcom-multimedia-image`) | `vulkan-tools` (vulkaninfo) through `packagegroup-qcom-utilities-gpu-utils` (image line 27); Mesa Turnip, since meta-qcom `mesa.bbappend` enables `freedreno` (oe-core `mesa.inc` line 155 adds the freedreno Vulkan driver); `qcom-multimedia-image.bbappend` lists `libvulkan-adreno1` in BAD_RECOMMENDATIONS | SKIP: no cube client (`vulkan-tools` is built with `-DBUILD_CUBE=OFF`) unless `--binary` or the staged vkcube provides one; FAIL when Turnip lists no device |
| overlay (`qcom-multimedia-proprietary-image`) | base content plus `qcom-adreno` (image line 26, installs `adrenovk.json`) and `kgsl-dlkm` (line 21) | as base, with the Adreno ICD expected to enumerate |
| debug, RT (`ci/debug.yml`, `ci/linux-qcom-rt-6.18.yml`) | same packages as the image they build; only `local.conf` and the kernel change | same as that image |

With a provisioned cube client, every image is expected to PASS.
