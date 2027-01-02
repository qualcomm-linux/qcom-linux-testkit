# Video_V4L2_Decode_Conformance_MultiProcess

Multi-process concurrency: for each codec with a runnable stream, one stream of that codec (preferably 1920x1080) is first decoded alone, then decoded by `--concurrent` separate `iris_v4l2_test` processes (default 4), one codec session each, released together by a start gate (each worker reports ready and waits for a go file), whose PIDs are collected and waited for. Per-worker start and end times are printed and must share a common instant: when every output is correct but the intervals do not overlap although the gate released every worker, the sessions ran one after another and the round FAILs. The window runs from the gate to the process exit: it shows that the processes ran together, not how the driver scheduled their sessions, which the app does not log. Every process must be bit-exact against the reference and the codec driver must stay fault-free and bound. In-app concurrent instances are covered by `Video_V4L2_Decode_Conformance_Concurrency`.

| Option | Default | Purpose |
| --- | --- | --- |
| `--concurrent` | `4` | Processes, 2 to 16 (`CONCURRENT`) |
| `--size` | `1920x1080` | Preferred stream size per codec, else the largest runnable stream of that codec (`SIZE`) |

The manifest format is described in `../Video_V4L2_Decode_Conformance/README.md`.
## SKIP and FAIL

SKIP: `iris_v4l2_test` absent, no unique iris/venus codec device, unreadable
kernel log, no clip directory, per stream a missing clip or md5 file, an
undetermined size, a codec that `v4l2-ctl --list-formats-out` does not list on
the decoder OUTPUT queue, a size above `VIDIOC_ENUM_FRAMESIZES`, or no FFmpeg for
a software reference (an `i420` reference needs python3 or FFmpeg to repack the output). Without `v4l2-ctl` the decoder capability cannot be told
and the stream runs. An explicit `--codecs` entry with no executed stream gives
SKIP. FAIL: MD5 or frame-count mismatch, app error, a hang past the timeout, a
missing `--last-re` marker, a codec driver fault in the stream's kernel log
window, a malformed manifest row, a bad option.

Build: image base (upstream iris/venus) and overlay (downstream), any distro.
Not destructive. Logs and per-stream evidence are in `results/<suite>/run-*`.

## Standalone usage

`./run.sh --clip-dir /path/to/clips --app /path/to/iris_v4l2_test [options]` on the target, with no LAVA, controller or network. The result is `Video_V4L2_Decode_Conformance_MultiProcess.res` in the working directory. `./run.sh --help` lists the options.

| Option | Default | Purpose |
| --- | --- | --- |
| `--clip-dir` | unset | Directory with the clips and md5 files (YAML `CLIP_DIR`) |
| `--clips-tar` | unset (YAML: the staged `video_clips_iris.tar.gz`) | Clip archive extracted under `results/<suite>/run-*/clips` (`CLIPS_TAR`) |
| `--manifest` | `$CLIP_DIR/conformance_manifest.txt`, else the public-vector manifest (YAML: `iris_pack_manifest.txt` of Video_V4L2_Decode_Conformance) | Stream list (`MANIFEST`) |
| `--codecs` | `auto` | Comma list of `AVC,HEVC,VP9,AV1` that must each execute a stream, `auto` = every codec with a runnable stream (`CODECS`) |
| `--app`, `--app-dir` | installed | `iris_v4l2_test` binary or staged directory, an installed one wins (`APP`, `APP_FALLBACK_DIR`) |
| `--timeout` | `60` | Per-stream decode timeout in seconds (`TIMEOUT`) |
| `--success-re` | `SUCCESS` | Success marker of the app log |
| `--last-re` | unset | Regex the app log must hold for the LAST-flagged capture buffer or EOS, asserted only when set (`LAST_RE`) |
| `--max-streams` | `0` | Run at most n streams, 0 for all (`MAX_STREAMS`) |
| `--codec-device` | discovered | Sysfs path of the codec device, for a standalone run on a staged tree |
| `--keep-output` | `0` | Keep the decoded YUV of passing streams |

## Image applicability

The codec driver this suite drives depends on the image, from meta-qcom packaging:

| Image | Packaging | V4L2 codec driver |
| --- | --- | --- |
| base, `qcom-multimedia-image` | meta-qcom-distro `recipes-products/images/qcom-multimedia-image.bb` (`require qcom-console-image.bb`), no video module package | in-kernel `qcom-iris` (linux-qcom, qcm2290/qrb2210 included through its `qcom,qcm2290-venus` compatible); `venus` only on SoCs that iris does not claim |
| overlay, `qcom-multimedia-proprietary-image` | `qcom-multimedia-proprietary-image.bb` (`require qcom-multimedia-image.bb`, `CORE_IMAGE_BASE_INSTALL += iris-video-dlkm`), meta-qcom `recipes-kernel/iris-video-module/iris-video-dlkm_1.0.29.bb` | out-of-tree `iris_vidc` on qcm6490, qcs9100, qcs8300 and glymur (`ALTERNATIVE_PRIORITY_${PN}-bl-vidc:<machine> = "50"` blacklists the in-kernel driver), in-kernel `qcom-iris` on every other machine (`-bl-vidc` priority 150) |

Both images ship a codec driver, so the suite applies to both, and LAVA runs it on `image_type=both`. Neither image packages `iris_v4l2_test` (qualcomm-linux/meta-qcom#1308), so the lab stages it. The debug and RT images are not part of the multimedia validation matrix.
