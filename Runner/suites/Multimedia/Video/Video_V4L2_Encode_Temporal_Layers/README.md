# Video_V4L2_Encode_Temporal_Layers

Functional validation of hierarchical-P (temporal layer) encoding on the V4L2
codec encoder (iris or venus), driven with `iris_v4l2_test`
(<https://github.com/quic/v4l-video-test-app>, which maps `HierarchicalCodingType`,
`HierarchicalLayerCount` and `IntraRefreshType` to V4L2 controls and applies
`DynamicControls` at a frame number).

## What is validated, per codec and size

| Case | Assertion |
|------|-----------|
| `L<n>` for each `--layers` | every frame carries the dyadic temporal id `0, L-1, ..` of an n-layer cycle; the base layer (TId 0) holds `FRAMES/2^(n-1)` frames, decodes with the hardware decoder and, with ffmpeg present, with a software decode |
| `flat` | without hierarchical controls every frame is TId 0 (analyser baseline) |
| `refresh` | the cycle is unchanged with random intra refresh |
| `dyn-down`, `dyn-up` | the layer count is changed at frame `FRAMES/2` through DynamicControls, the new cycle must hold from that frame |

HEVC temporal ids come from `nuh_temporal_id_plus1` of each slice NAL. AVC uses
the temporal_id of the SVC prefix NAL (type 14) when the encoder emits it, and
otherwise the `nal_ref_idc` pattern (only the top layer is non-reference) with
the cycle derived from the verified pattern. The mode is printed as `tid_source`.
An IDR restarts the cycle. Input is a generated NV12 moving pattern, so no
media bundle is required.

A layer count `n` (`--layers`, the plans) counts all temporal layers, TId 0 to
n-1. The suite sets the V4L2 layer control to `n-1`, because the drivers take
the number of enhancement layers: qcom-iris adds the base layer itself and HFI
gen1 sends the value as the maximum enhancement layer count. The SKIP range
check compares `n-1` with the control range.

## Standalone usage

```
./run.sh [--app /usr/bin/iris_v4l2_test] [--codecs "avc hevc"] [--sizes "1280x720 1920x1080"]
         [--frames 48] [--layers "2 3 4"] [--refresh-period 10] [--timeout 300] [--fps 30]
```

YAML params map one to one (`APP`, `APP_FALLBACK_DIR`, `CODECS`, `SIZES`, `FRAMES`,
`LAYERS`, `REFRESH_PERIOD`, `TIMEOUT`, `FPS`). Evidence is under `results/`.
The 3840x2160 and 4096x2160 sizes are selectable with `--sizes` and need about
`12.4 MB x FRAMES` of free space for the generated input.

## SKIP conditions

AVC layer-count proof: when the encoder emits no SVC prefix NAL (type 14), the
layer count of an AVC stream with 3 or more layers cannot be shown by the
`nal_ref_idc` pattern alone, and the case SKIPs with an `UNVERIFIED` reason
printed on the console. On such an image the AVC 3/4-layer cases are SKIP-only
and the HEVC cases (nuh_temporal_id_plus1) remain the layer-count proof. Whether
iris emits prefix NALs is confirmed on the first hardware run.


- python3 or `iris_v4l2_test` absent, no driver-bound codec device.
- No node of the codec device exposes the hierarchical type and layer controls
  for the codec (VIDIOC_QUERYCTRL, after VIDIOC_S_FMT of the bitstream queue to
  that codec, because msm_vidc creates the HEVC controls only on that format
  change), or the layer count or size exceeds the reported range.
- The encoder's level control maximum is below the level the case needs. The
  level is the lowest one whose H.264 Table A-1 / H.265 Table A.8 limits carry
  the size at the frame rate and bitrate (720p30: 3.1, 1080p30: 4.0); the
  console prints the chosen level and the driver maximum.

The dynamic cases change the layer control mid-stream: 3 to 2 layers, and 4
to 2 and back to 4. A session can only go back up to the count it started
with, because msm_vidc takes the static count as the maximum and clamps a
larger dynamic value to it. On a dynamic-case FAIL the console shows the
encoder app's dynamic control lines, so you can tell whether the change
reached the driver.

A FAIL is a wrong temporal-id cycle, a wrong frame count, a base layer decode
error, an ignored dynamic layer change, an encoder error, or a codec kernel fault.

## Image applicability

The codec driver this suite drives depends on the image, from meta-qcom packaging:

| Image | Packaging | V4L2 codec driver |
| --- | --- | --- |
| base, `qcom-multimedia-image` | meta-qcom-distro `recipes-products/images/qcom-multimedia-image.bb` (`require qcom-console-image.bb`), no video module package | in-kernel `qcom-iris` (linux-qcom), `venus` on qrb2210 |
| overlay, `qcom-multimedia-proprietary-image` | `qcom-multimedia-proprietary-image.bb` (`require qcom-multimedia-image.bb`, `CORE_IMAGE_BASE_INSTALL += iris-video-dlkm`), meta-qcom `recipes-kernel/iris-video-module/iris-video-dlkm_1.0.29.bb` | out-of-tree `iris_vidc` on qcm6490, qcs9100, qcs8300 and glymur (`ALTERNATIVE_PRIORITY_${PN}-bl-vidc:<machine> = "50"` blacklists the in-kernel driver), in-kernel `qcom-iris` on every other machine (`-bl-vidc` priority 150) |

Both images ship a codec driver, so the suite applies to both, and LAVA runs it on `image_type=both`. Neither image packages `iris_v4l2_test` (qualcomm-linux/meta-qcom#1308), so the lab stages it. The debug and RT images are not part of the multimedia validation matrix.
