# Video_V4L2_Decode_Conformance

Functional: every runnable stream is decoded through `iris_v4l2_test` with a runtime-generated decoder JSON (`NumFrames -1`, NV12, `Outputpath` dump) in the end-of-stream drain variant. The frame count and per-frame MD5 must match the reference, the app must exit cleanly in time and the codec driver must log no fault. PASS needs at least one executed stream (per explicitly requested codec).

Streams below the decoder's `VIDIOC_ENUM_FRAMESIZES` minimum (for example the 8x8, 16x16 and 66x66 vectors against the iris minimum of 96) are not conformance cases on that decoder. They run first as negative cases: the decoder must reject each one cleanly, with the app ending in time and no codec fault, and the conformance rows decoded after them show that the decoder still works. A below-minimum stream that the driver decodes anyway is verified like a conformance row. A hang, a fault or a wrong output is a FAIL. The other suites exclude these streams and print them as `REJECT-ROWS`.

The default drain variant is the app's end-of-stream drain after the last input buffer. Stopping with input still queued needs the app's JSON member, given with `--queued-drain-json`, and the LAST-flagged buffer check needs `--last-re`, because the app's config keys and log lines for them are not known to this suite. Without them these two assertions are not run and not claimed: the default run is one plain decode to end of stream, verified by frame count and MD5.


## Manifest

One stream per line, `clip|codec|WxH|frames|md5 file|md5 format`, `#` comments.
`WxH` and `frames` may be `-` (probe with ffprobe, take from the reference). An
md5 file is looked up in the clip directory, then beside the manifest; `-` uses
an FFmpeg software decode (NV12 framemd5) as the reference. A reference with one
hash is the MD5 of the whole output, with more hashes one MD5 per frame. `i420`
references are compared after the NV12 output is repacked to planar frames by
the bundled `Runner/utils/nv12_planar_repack.py` (python3), or by FFmpeg when
python3 is absent; the Yocto images ship no FFmpeg.

The LAVA definitions decode the lab iris clip pack that the controller stages
(`CLIPS_TAR=/home/testkit-media/video_clips_iris.tar.gz`) with
`iris_pack_manifest.txt`: H.264 and HEVC 256x144 (144 frames) and VP9 320x240
(299 frames), against the per-frame I420 MD5s in `iris_pack/`, which the LAVA
media reference workflow produced from the same pack with the FFmpeg software
decoder. `conformance_manifest.txt` lists public ITU-T JVT H.264, JCT-VC
HEVC_v1, libvpx `vp90-2-*` and libaom `av1-1-b8-*` vectors, which are not
shipped here: place them under `--clip-dir` and leave `--manifest` unset. A lab
clip pack with its own `conformance_manifest.txt` at its root uses that one.

## SKIP and FAIL

SKIP: `iris_v4l2_test` absent, no unique iris/venus codec device, unreadable
kernel log, no clip directory, per stream a missing clip or md5 file, an
undetermined size, a codec that `v4l2-ctl --list-formats-out` does not list on
the decoder OUTPUT queue, a size above `VIDIOC_ENUM_FRAMESIZES`, or no FFmpeg for
a software reference (an `i420` reference needs python3 or FFmpeg to repack the output). Without `v4l2-ctl` the decoder capability cannot be told
and the stream runs. An explicit `--codecs` entry with no executed stream gives
SKIP. FAIL: MD5 or frame-count mismatch, app error, a below-minimum stream that hangs, faults or decodes wrong, a hang past the timeout, a
missing `--last-re` marker, a codec driver fault in the stream's kernel log
window, a malformed manifest row, a bad option.

A frame-count FAIL whose reason ends with "iris_v4l2_test stopped on a transient
mem2mem POLLERR before the drain LAST buffer" comes from the tool, not the
decoder. The app ends the session on the first `POLLERR`, which the in-kernel
mem2mem poll returns while both queues are briefly empty. It then exits 0 after
writing a correct prefix of the stream
(https://github.com/quic/v4l-video-test-app/issues/26). The FAIL is kept until
the staged tool is fixed.

Build: image base (upstream iris/venus) and overlay (downstream), any distro.
Not destructive. Logs and per-stream evidence are in `results/<suite>/run-*`.

## Standalone usage

`./run.sh --clip-dir /path/to/clips --app /path/to/iris_v4l2_test [options]` on the target, with no LAVA, controller or network. The result is `Video_V4L2_Decode_Conformance.res` in the working directory. `./run.sh --help` lists the options.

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
| `--queued-drain-json` | unset | JSON members added to each decoder case that make the app stop with input still queued (`QUEUED_DRAIN_JSON`) |
| `--variants` | `eos` | Drain variants, `queued` runs only with `--queued-drain-json` (`VARIANTS`) |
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
