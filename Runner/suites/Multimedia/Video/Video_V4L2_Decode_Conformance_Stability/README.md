# Video_V4L2_Decode_Conformance_Stability

Stability: the first runnable stream of each codec is decoded `--iterations` times (default 3). Every iteration must be bit-exact against the same reference, so all repeats give identical MD5, fault-free, with the shell's open fds not growing and the codec driver still bound. The count of running `iris_v4l2_test` processes must not exceed the start baseline after any iteration, and on a debug build with kmemleak the number of scan report lines naming iris, venus or vidc must not grow over the run (scanned before and after). MemAvailable is logged per iteration but is system-wide and not a gate. A stream whose reference cannot be produced (no FFmpeg for a planar reference) is a SKIP, not a FAIL. Zero completed decodes is a SKIP, never a PASS.

| Option | Default | Purpose |
| --- | --- | --- |
| `--iterations` | `3` | Repeats per stream, 1 to 1000 (`ITERATIONS`) |

The manifest format is described in `../Video_V4L2_Decode_Conformance/README.md`.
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

`./run.sh --clip-dir /path/to/clips --app /path/to/iris_v4l2_test [options]` on the target, with no LAVA, controller or network. The result is `Video_V4L2_Decode_Conformance_Stability.res` in the working directory. `./run.sh --help` lists the options.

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
