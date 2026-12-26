# Video_Decode_Playback_Matrix_KPI

KPI level of the V4L2 decode playback matrix. Base and overlay build.

Workload: for each `codec:WxH:fps` case a clip of `VIDEO_KPI_FRAMES` frames is
produced by the V4L2 encoder and decoded free-running (`sync=false`) through the
v4l2 decoder to a fake sink. The metric is decoded frames per wall-clock second
of the whole gst-launch run (startup included), in milli-frames/s. One warm-up
pass is discarded, then `KPI_SAMPLES` samples give median, min and max. A
sample that fails any playback check (EOS, decoder, caps, frame count) makes the
measurement invalid and the case FAIL. The goal is median >= `KPI_MIN_RATIO_PCT`
percent of the stream fps (100 = decode at least as fast as the stream plays;
0 = report only). The table `kpi.tsv` and every sample are printed to the console.

## Parameters

`VIDEO_KPI_CASES --cases`, `VIDEO_KPI_FRAMES --frames` (300), `KPI_SAMPLES --samples` (5),
`KPI_WARMUP --warmup` (1), `KPI_MIN_RATIO_PCT --min-ratio-pct` (100),
`VIDEO_CLIP_FILE --clip-file` (decode this clip, with one `--cases` entry that describes it, instead of generating one),
`VIDEO_STACK --stack`, `REQUIRE --require`.

## SKIP reasons

No V4L2 decoder for a case, no V4L2 encoder or a failed clip generation when no `--clip-file` is given, or width above the advertised range; the
whole suite SKIPs when no case could be measured.

## Standalone usage

```
cd Runner/suites/Multimedia/GSTreamer/Video/Video_Decode_Playback_Matrix_KPI
./run.sh --cases h264:1920x1080:30 --samples 5
cat Video_Decode_Playback_Matrix_KPI.res
```
