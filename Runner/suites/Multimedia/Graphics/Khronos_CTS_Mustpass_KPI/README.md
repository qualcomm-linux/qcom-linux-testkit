# Khronos_CTS_Mustpass_KPI

KPI: wall time (s) and Pass, NotSupported, warning and Fail counts of the caselist, after `--warmup` discarded runs and `--iterations` samples. The table is written to `results/Khronos_CTS_Mustpass_KPI.tsv` and printed with median, min and max. An invalid sample (incomplete qpa, failing status, no Pass) FAILs. Goals are optional and never defaulted: `--max-wall-s` (median wall time) and `--min-pass` (lowest Pass count).

The CTS (`deqp-vk` for Vulkan, `glcts` for OpenGL ES, their data and the
mustpass lists) is an external payload: it is never built or downloaded here.
The binary is taken from `--deqp-bin`, else from the CTS tree the user pushed
to the target (`--cts-dir`), else from the tree the CI controller staged
(`--app-dir`, YAML `APP_FALLBACK_DIR`), else from `PATH`. LAVA PR validation
stages the hosted `Graphics/vk-gl-cts.tar.gz` (top directory `vk-gl-cts/`).
The run starts in the binary's directory, so a tree laid out as the CTS build
leaves it (`vulkan/` next to `deqp-vk`, `gl_cts/` next to `glcts`) works as is;
a `vulkan-data/` directory at the top of the tree is passed as
`--deqp-archive-dir`.

Tree layout:

```
vk-gl-cts/
  deqp-vk                  external/vulkancts/modules/vulkan/deqp-vk
  vulkan-data/vulkan/...   the vulkan/ data directory the build places next to deqp-vk
  glcts                    external/openglcts/modules/glcts
  gl_cts/...               the gl_cts/ data directory the build places next to glcts
  mustpass/vk-default.txt, mustpass/vk-default/*.txt
                           external/vulkancts/mustpass/main/
  mustpass/gles/khronos_mustpass/main/*.txt
                           external/openglcts/data/gl_cts/data/mustpass/gles/khronos_mustpass/main/
```

`--caselist` takes a path or a list name below `<tree>/mustpass/`. A mustpass
index (every entry names a `.txt` list, as `vk-default.txt` does) is expanded.
With `--caselist`, `--cases` keeps only the matching names, so a bounded part
of the mustpass runs and every selected name must have a result.

Build requirement: base image (Turnip/freedreno) or overlay image (Adreno
userspace with `/dev/kgsl-3d0`). The hardware device must be reported by
`vulkaninfo --summary` or `eglinfo`; a software renderer (llvmpipe, lavapipe,
swrast, SwiftShader) is never accepted.

## Verdict

- PASS: the run reached `#endSession`, every `#beginTestCaseResult` has a
  status, there is no `Fail`, `Crash`, `InternalError`, `Timeout`,
  `ResourceError`, `Incomplete` or unknown status, at least one case is `Pass`,
  every name of a plain caselist has a result, and no GPU driver fault block
  (kgsl, adreno, drm/msm, gmu) was logged during the run.
  `Pass`, `NotSupported`, `QualityWarning`, `CompatibilityWarning` and `Waiver`
  are non-fail.
- FAIL: any failing status (case names are logged as `[KHR-FAILED]`), an
  incomplete `.qpa`, a listed case without result, the timeout, a GPU fault,
  an invalid option, an explicit `--deqp-bin` or `--cts-dir` that is not
  usable, a caselist missing from the tree, or `--cases` matching no listed case.
- SKIP: the CTS is not provided by `--deqp-bin`, `--cts-dir`, `--app-dir` or
  `PATH` (no qcom image ships it, see Image applicability), no caselist or
  cases are given, `vulkaninfo` or `eglinfo` is not
  installed, or only a software device is present. `--required 1` turns these
  SKIPs into FAIL.

## Standalone usage

```sh
./run.sh --cts-dir /opt/vk-gl-cts --caselist vk-default.txt --cases 'dEQP-VK.api.smoke.*'
./run.sh --deqp-bin /opt/cts/deqp-vk --caselist /opt/cts/vk-sanity.txt
```

The verdict is written to `Khronos_CTS_Mustpass_KPI.res` in the current directory; logs and the
`.qpa` are kept under `results/Khronos_CTS_Mustpass_KPI/run-*`. The LAVA YAML only maps its
params to these options.

## Options

| Option | YAML param | Default | Purpose |
| --- | --- | --- | --- |
| `--api` | `CTS_API` | per YAML | `vulkan` or `gles` |
| `--deqp-bin` | `CTS_BINARY` | the tree's binary | CTS binary |
| `--cts-dir` | `CTS_DIR` | unset | CTS tree pushed to the target |
| `--app-dir` | `APP_FALLBACK_DIR` | unset | CTS tree staged by the CI controller, used without `--cts-dir` |
| `--caselist` | `CTS_CASELIST` | YAML: `vk-default.txt` (Vulkan), `gles/khronos_mustpass/main/gles2-khr-main.txt` (GLES) | path, or a list below `<tree>/mustpass/` |
| `--cases` | `CTS_CASES` | YAML: `dEQP-VK.api.smoke.*`, `api.command_buffers.*`, `synchronization.smoke.*`, `synchronization.basic.*` (about 180 cases of the upstream mustpass, repeated per iteration) | comma separated globs: filter of the caselist, or `--deqp-case` patterns without one |
| `--surface-type` | `CTS_SURFACE_TYPE` | `auto` | `auto` picks `window` when a DRM connector is connected and a Wayland/X session exists, else `pbuffer` |
| `--wsi` | `CTS_WSI` | unset | `--deqp-wsi` (for example `wayland` for the WSI surface cases) |
| `--timeout` | `CTS_TIMEOUT` | `840` | seconds bound of one CTS run |
| `--budget-s` | `CTS_BUDGET_S` | `840` | seconds bound of all CTS runs of the suite (keeps the definition inside the 20 min LAVA test-shell budget); no new warm-up, sample or iteration starts that would not fit |
| `--required` | `CTS_REQUIRED` | `0` | `1` makes a missing fixture or hardware stack FAIL |
| `--iterations` | `CTS_ITERATIONS` | `3` | measured samples |
| `--warmup` | `CTS_WARMUP` | `1` | discarded runs |
| `--max-wall-s` | `CTS_MAX_WALL_S` | unset | optional wall time goal |
| `--min-pass` | `CTS_MIN_PASS` | unset | optional Pass count goal |

Suggested bounded Vulkan patterns: `dEQP-VK.api.*`, `dEQP-VK.memory.allocation.*`,
`dEQP-VK.pipeline.*`, `dEQP-VK.synchronization.basic.*`, `dEQP-VK.wsi.wayland.*`.
Validate the exact names against the caselists shipped with your CTS build.

## Image applicability

| Image | Packaging | Expected verdict |
|---|---|---|
| base, `qcom-multimedia-image` | no CTS: no meta-qcom or meta-qcom-distro recipe, image or packagegroup installs `deqp-vk`/`glcts`; meta-openembedded has `meta-oe/recipes-graphics/vk-gl-cts/vulkan-cts_1.4.7.2.bb` and `opengl-es-cts_3.2.14.1.bb`, but no qcom image lists them. `vulkaninfo` (`vulkan-tools`) and `eglinfo` (`mesa-demos`) come from `packagegroup-qcom-utilities-gpu-utils` (`qcom-multimedia-image.bb` line 27); the GPU stack is Mesa freedreno/Turnip (meta-qcom `recipes-graphics/mesa/mesa.bbappend`) | SKIP (payload absent) unless the CTS tree is pushed (`--cts-dir`) or staged (`APP_FALLBACK_DIR`) |
| overlay, `qcom-multimedia-proprietary-image` | the same CTS absence; adds `qcom-adreno` (line 26, Adreno GLES/Vulkan/OpenCL) and `kgsl-dlkm` (line 21) | SKIP unless the CTS tree is pushed or staged |
| debug, RT | the same image recipes; meta-qcom `ci/debug.yml` and `ci/linux-qcom-rt-6.18.yml` change only `local.conf` and the kernel | as base/overlay |
