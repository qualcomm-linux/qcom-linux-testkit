# Vulkan_Vkcube_Validation

## Overview
Renders the vkcube Vulkan cube on the Adreno GPU and checks that Vulkan
rendering and presentation work on both the base (Mesa/freedreno) and the
overlay (Adreno driver) graphics stacks.

## Test flow
1. Resolve the vkcube binary: `--bin-path`, then `--app-dir/vkcube`, then `vkcube` in PATH.
   A staged file without the execute bit gets `chmod u+x`.
2. Probe that the binary supports `-c <count>`.
3. **Headless**: `vkcube -n -o results/cube.png` renders one frame off screen.
4. **Wayland**: adopt the Weston runtime and run `vkcube -m wayland -c <frames>`.
5. **Kernel log**: scan the window of both runs for GPU/display faults.

Each vkcube run must exit 0, use the Adreno device, report
`Rendered N frames` with N at least the requested count, and print `vkcube: PASS`.

## vkcube build
The suite needs a vkcube that supports `-c <count>` and prints a result line:
```
vkcube: display mode wayland, frame count 3000
Rendered 3000 frames in 2.512 sec (1194.267 fps)
vkcube: PASS
```
A plain upstream krh/vkcube or the LunarG vkcube from Vulkan-Tools does not, and
the suite FAILs with a message naming the missing `-c` option.

Source: [krh/vkcube](https://github.com/krh/vkcube) (MIT), commit `ffd5669`, with
these changes to `main.c`:

1. Add the option `-c <count>`: exit after presenting `<count>` frames (default 0,
   no limit), and list it in the usage text as `-c <count>`.
2. Count the rendered frames. Leave the render loop when the count is reached, on
   SIGINT or SIGTERM, or on Esc, and return from `main` instead of calling `exit(0)`.
3. After the display is set up, print
   `vkcube: display mode <mode>, frame count <count>`, where `<mode>` is for
   example `headless` or `wayland`.
4. Before exiting, print `Rendered <n> frames in <secs> sec (<fps> fps)`, then
   `vkcube: PASS` with exit status 0, or `vkcube: FAIL - <reason>` with exit status
   1 on a Vulkan error, when no frame was rendered, or when fewer frames than
   requested were rendered (headless mode expects 1).

Build for ARM64, natively or with a cross toolchain or SDK. It needs the
development packages of vulkan, libpng, libdrm, gbm, wayland-client,
wayland-protocols and xcb:
```sh
git clone https://github.com/krh/vkcube.git
cd vkcube
git checkout ffd566971fac916fc90d33a442369d5717ceb2a9
# make the main.c changes listed above
meson setup build
ninja -C build
```

Runtime libraries the binary needs on the target: `libvulkan.so.1`,
`libpng16.so.16`, `libwayland-client.so.0`, `libxcb.so.1`, `libm.so.6`, `libc.so.6`.

## Prerequisites
- Adreno GPU with a hardware Vulkan driver (a software device such as llvmpipe gives SKIP)
- Connected display and a Weston runtime for the Wayland run (no display gives SKIP for that run)
- Root access, for the kernel log scan

## Usage
```sh
cd Runner/suites/Multimedia/Graphics/Vulkan_Vkcube_Validation
./run.sh
./run.sh --app-dir /home/testkit-media/tools/Graphics
./run.sh --bin-path /path/to/vkcube --frames 5000 --timeout 180
```

| Option | Variable | Default | Meaning |
|---|---|---|---|
| `--bin-path FILE` | `VKCUBE_BIN_PATH` | empty | vkcube to run |
| `--app-dir DIR` | `APP_FALLBACK_DIR` | empty | directory of a staged vkcube |
| `--frames N` | `FRAMES` | 3000 | frames for the Wayland run |
| `--timeout N` | `RUN_TIMEOUT` | 120 | seconds per vkcube run |
| `--wait-secs N` | `WAIT_SECS` | 10 | Weston readiness wait |

## Results
- `Vulkan_Vkcube_Validation.res` in the suite directory
- `results/headless.log`, `results/wayland.log`, `results/cube.png`, `results/kernel.log`

## Verdict
- **PASS**: every run passed and no GPU/display kernel fault was logged.
- **FAIL**: an explicit binary is missing, the binary lacks `-c`, a run exits non-zero or
  times out, the device is not Adreno, too few frames, no `vkcube: PASS` line,
  no Weston socket with a display connected, or a kernel fault.
- **SKIP**: no vkcube found, or only a software Vulkan device.
