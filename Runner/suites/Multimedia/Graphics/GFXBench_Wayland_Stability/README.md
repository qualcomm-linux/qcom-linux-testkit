# GFXBench_Wayland_Stability

Config 2/overlay image only. Repeat sideloaded GFXBench 5.1 runs on Weston alternating Manhattan ES3.1 and Car Chase, asserting valid FPS, no GPU fault and no leftover process on every iteration and reporting MemAvailable drift. SKIP when the licensed binary or data is not sideloaded.

Level: stability. Build: Config 2/overlay image only (qcom-adreno, kgsl-dlkm from
`qcom-multimedia-proprietary-image.bb`); the base image SKIPs at runtime because
it ships no Adreno userspace.

The GFXBench 5.1 binary and data are licensed and never shipped. Sideload them
(for example under `/opt/gfxbench`, the same convention as the FastCV suites) or
pass `--bin` and `--data-dir`. A staged payload directory holding
`testfw_app` and `data/` can be given with `--app-dir` (YAML `APP_FALLBACK_DIR`);
it is probed before the fixed sideload paths. The tests map to the GFXBench ids `gl_manhattan31`
and `gl_4` (Car Chase). The runner prints the resolved command, the parsed FPS,
frame count and renderer of every run, the GPU fault scan window and the tail of
the benchmark output.

PASS: every run exits 0, reports a positive FPS and a non-zero frame count, shows
an Adreno/Freedreno renderer (or, when the output prints none, a held
`/dev/kgsl-3d0`), has no msm/KGSL GPU fault in its kernel log window and meets
the optional FPS goals. FAIL: crash, timeout, GPU fault, invalid output or a goal
missed. Goals have no default: set them per SoC.

## Parameters

`TESTS` (manhattan31,carchase), `SIZE` (auto: connected connector mode),
`GFXBENCH_BIN`, `GFXBENCH_DATA_DIR`, `APP_FALLBACK_DIR` (staged payload directory), `MIN_FPS_MANHATTAN31`, `MIN_FPS_CARCHASE`,
`RUN_TIMEOUT` (300 s), `ITERATIONS`, `MAX_MEM_DROP_MB`, `MIN_FPS_RATIO_PCT`.

## Standalone usage

```sh
cd Runner/suites/Multimedia/Graphics/GFXBench_Wayland_Stability
./run.sh --bin /opt/gfxbench/testfw_app --data-dir /opt/gfxbench/data --tests manhattan31
cat GFXBench_Wayland_Stability.res
```

## SKIP conditions

- Licensed binary or data directory not sideloaded.
- Base image (no Adreno overlay) or no Weston runtime adoptable.

## Per-image matrix

| Image | Ships Adreno userspace | Result |
| --- | --- | --- |
| Yocto overlay (Config 2) | yes, qcom-adreno + kgsl-dlkm | PASS when the binary and data are sideloaded or staged; SKIP otherwise (no recipe ships GFXBench) |
| Yocto base | no | SKIP |
| debian/ubuntu/centos | not validated: native runs paused | SKIP |
