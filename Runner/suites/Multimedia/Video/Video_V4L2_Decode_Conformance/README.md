# Video_V4L2_Decode_Conformance

Functional: every runnable stream is decoded through `iris_v4l2_test` with a runtime-generated decoder JSON (`NumFrames -1`, NV12, `Outputpath` dump) in the end-of-stream drain variant. The frame count and per-frame MD5 must match the reference, the app must exit cleanly in time and the codec driver must log no fault. PASS needs at least one executed stream (per explicitly requested codec).

The default drain variant is the app's end-of-stream drain after the last input buffer. Stopping with input still queued needs the app's JSON member, given with `--queued-drain-json`, and the LAST-flagged buffer check needs `--last-re`, because the app's config keys and log lines for them are not known to this suite. Without them these two assertions are not run and not claimed: the default run is one plain decode to end of stream, verified by frame count and MD5.


## Manifest

One stream per line, `clip|codec|WxH|frames|md5 file|md5 format`, `#` comments.
`WxH` and `frames` may be `-` (probe with ffprobe, take from the reference). An
md5 file of `-` uses an FFmpeg software decode (NV12 framemd5) as the
reference. A reference with one hash is the MD5 of the whole output, with more
hashes one MD5 per frame, `i420` references are compared after FFmpeg converts
the NV12 output to planar frames. The default manifest lists public ITU-T JVT
H.264, JCT-VC HEVC_v1, libvpx `vp90-2-*` and libaom `av1-1-b8-*` vectors, which
are not shipped here: place them under `--clip-dir`. The lab clip pack (Allegro,
Argon and vendor sets) uses the same format in its own `conformance_manifest.txt`.

## SKIP and FAIL

SKIP: `iris_v4l2_test` absent, no unique iris/venus codec device, unreadable
kernel log, no clip directory, per stream a missing clip or md5 file, an
undetermined size, a codec that `v4l2-ctl --list-formats-out` does not list on
the decoder OUTPUT queue, a size above `VIDIOC_ENUM_FRAMESIZES`, or no FFmpeg for
a software reference. Without `v4l2-ctl` the decoder capability cannot be told
and the stream runs. An explicit `--codecs` entry with no executed stream gives
SKIP. FAIL: MD5 or frame-count mismatch, app error, a hang past the timeout, a
missing `--last-re` marker, a codec driver fault in the stream's kernel log
window, a malformed manifest row, a bad option.

Build: image base (upstream iris/venus) and overlay (downstream), any distro.
Not destructive. Logs and per-stream evidence are in `results/<suite>/run-*`.

## Standalone usage

`./run.sh --clip-dir /path/to/clips --app /path/to/iris_v4l2_test [options]` on the target, with no LAVA, controller or network. The result is `Video_V4L2_Decode_Conformance.res` in the working directory. `./run.sh --help` lists the options.

| Option | Default | Purpose |
| --- | --- | --- |
| `--clip-dir` | unset | Directory with the clips and md5 files (YAML `CLIP_DIR`) |
| `--clips-tar` | unset | Clip archive extracted under `results/<suite>/run-*/clips` (`CLIPS_TAR`) |
| `--manifest` | `$CLIP_DIR/conformance_manifest.txt`, else the suite manifest | Stream list (`MANIFEST`) |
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
