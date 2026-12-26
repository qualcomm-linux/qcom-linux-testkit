# Video_Decode_Playback_Matrix

Functional validation of V4L2 hardware decode playback over a matrix of codec,
resolution, frame rate, container and audio presence. Level: functional.
Base and overlay build.

## What it checks

Each row is a clip, either generated with the V4L2 encoder (`videotestsrc` ->
`v4l2h264enc`/`v4l2h265enc` -> mp4/mkv, with an AAC track when `avenc_aac` or
`voaacenc` exists, video-only otherwise) or a lab clip listed in a manifest.
The row is played as `filesrc ! demux ! parser ! v4l2<codec>dec ! identity !
fpsdisplaysink`, audio to `fakesink`, in two passes: realtime (`sync=true`) and
free-running (`sync=false`). Per pass it asserts:

- gst-launch exits 0, reaches EOS, prints no GStreamer ERROR;
- the decoder instance in the log is the `v4l2` element of the codec and no
  software decoder (`avdec_*`, `openh264dec`, `libde265dec`, `vp9dec`...) appears;
- decoder src caps width x height equal the row;
- decoded buffer count (identity) equals the row frame count;
- the parser caps carry a profile (equal to the manifest profile when given);
- realtime pass: no late/dropped buffer warning and `dropped: 0` from
  fpsdisplaysink;
- no new kernel error from the video codec drivers appears in dmesg during the
  run.

PASS needs at least one executed row for every codec in `--codecs`.

## Parameters (YAML param = option)

| Param | Option | Default |
|---|---|---|
| VIDEO_CODECS | `--codecs` | `h264,h265` (`vp9` needs a manifest clip) |
| VIDEO_ROWSET | `--rowset smoke\|full\|none` | `smoke` (6 rows, CI sized) |
| VIDEO_CLIP_PATH | `--clip-path` | empty; reads `manifest.txt` inside |
| VIDEO_MANIFEST | `--manifest` | `<clip-path>/manifest.txt` |
| VIDEO_ROWS | `--rows` | all selected |
| VIDEO_PLAY_MODE | `--mode both\|realtime\|free` | `both` |
| VIDEO_STACK | `--stack` | `auto` |
| VIDEO_TIMEOUT_MARGIN | `--timeout-margin` | `40` s over the stream duration |
| VIDEO_MAX_WIDTH | `--max-width` | decoder caps from gst-inspect |
| VIDEO_GST_DEBUG | `--gst-debug` | `2` |
| REQUIRE | `--require` | `0` |

Manifest line: `file|codec|WxH|fps|frames[|profile[|audio 0|1]]`; fps may be an
integer, a decimal such as `23.976` or `N/D`; the container follows the file
extension (mp4/m4v/mov, mkv, webm). `full` adds 15/24/50/59.94/120/240 fps,
2048x1080, 3840x2160 and 4096x2160 rows.

## SKIP reasons

No V4L2 decoder for the codec; width above what the decoder advertises or
`--max-width`; encoder missing or failing for a generated row; clip missing;
a requested codec with no executed row. A decoder probe that times out or sees a
codec driver fault in dmesg is FAIL, not SKIP. `--require 1` turns the SKIPs
for "nothing could run" into FAIL.

## Standalone usage

```
cd Runner/suites/Multimedia/GSTreamer/Video/Video_Decode_Playback_Matrix
./run.sh --codecs h264,h265 --rowset smoke
./run.sh --codecs h264,vp9 --rowset none --clip-path /data/clips --mode realtime
cat Video_Decode_Playback_Matrix.res
```

Evidence is under `results/Video_Decode_Playback_Matrix/run-*/`: per-pass
gst-launch logs, `results.tsv` (row, mode, decoder, size, fps, frames, drops,
elapsed, decode fps), generated clips and dmesg captures. The same table and
the failing log tail are printed to the console.

## Not covered here

Decode KPI against stream fps, 2-4 parallel playbacks and iteration stability
are separate level suites. Level and profile selection of generated rows is the
encoder's choice; use manifest clips to assert specific profiles. Bitrates up
to 120 Mb/s and public VP9 clips need lab clips.
