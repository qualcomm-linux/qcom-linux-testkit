# Video_Decode_Stream_Robustness_Stability

Repeated decode of a clean and a byte-damaged stream per codec (PRD PR77441), base
and overlay build. Clips are generated once; each iteration decodes every clip.

Per iteration: the clean clip must reach EOS with every parsed buffer decoded and
no error, the damaged clip must not hang or crash, no `gst-launch-1.0` process may
remain, and the system-wide count of open `/dev/video*` and `/dev/media*` handles must not grow beyond `--max-fd-growth` from
iteration 1. A line with the system resource snapshot is printed per iteration.
The run stops at the first failing iteration and names it. At the end the decoder
elements must still be available, and from 4 iterations on the trend of
kernel-held memory (`system_resource_trend_growth`, iteration 1 is warm-up) must not
exceed `--max-kernel-growth-kb` in both median and trimmed mean. The default
(32768 kB) is the limit the BWMON stability suite uses for the same counter; there
is no video LAVA data yet, so this gate is advisory; adjust it from the printed series.

Parameters: `--iterations` (default 10), `--duration` (seconds, 0 = off; one of the
two limits is required), `--codecs`, `--frames`, `--framerate`, `--timeout`,
`--max-kernel-growth-kb`, `--max-fd-growth`, `--decoder-args`, `--keep-work`.
SKIP: GStreamer absent or no clip could be generated (missing element named).

## Standalone usage

```sh
cd Runner/suites/Multimedia/GSTreamer/Video/Video_Decode_Stream_Robustness_Stability
./run.sh --iterations 20 --codecs h264,h265
cat Video_Decode_Stream_Robustness_Stability.res
```

Logs per pipeline: `results/Video_Decode_Stream_Robustness_Stability/`.
