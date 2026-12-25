# Video_V4L2_Decode_Conformance_KPI

KPI: decode throughput of each runnable stream in frames per second, measured as decoded frames over the wall time of the whole `iris_v4l2_test` run (including its start-up and file output), with `--warmup` discarded runs and `--samples` measured runs. Median, min and max are logged and written to `kpi.csv` in the run directory and `results/<suite>.csv`. Every run is verified bit-exact, a failing run makes the measurement invalid (FAIL). `--fps-goal` is an optional goal, never defaulted from one run.

| Option | Default | Purpose |
| --- | --- | --- |
| `--samples` | `5` | Measured decodes per stream, 3 to 100 (`SAMPLES`) |
| `--warmup` | `1` | Discarded decodes, 0 to 10 (`WARMUP`) |
| `--min-frames` | `30` | Shortest stream measured, shorter streams are SKIPped because the rate would measure start-up (`MIN_FRAMES`) |
| `--fps-goal` | unset | Median goal in fps (`FPS_GOAL`) |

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

`./run.sh --clip-dir /path/to/clips --app /path/to/iris_v4l2_test [options]` on the target, with no LAVA, controller or network. The result is `Video_V4L2_Decode_Conformance_KPI.res` in the working directory. `./run.sh --help` lists the options.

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
