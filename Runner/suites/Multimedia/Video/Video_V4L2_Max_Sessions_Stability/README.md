# Video_V4L2_Max_Sessions_Stability

Repeat starting and stopping the full session limit.

Level: stability. Applies to base and overlay builds with the iris or venus V4L2 codec driver.
Covers the combined encode and decode session limit of the video codec (PRD PR03151).

## Parameters

| Option | Default | Purpose |
| --- | --- | --- |
| `--app` | installed | `iris_v4l2_test` binary |
| `--app-dir` | unset | Directory with a staged `iris_v4l2_test`, used when none is installed |
| `--timeout` | `180` | Per-session deadline in seconds |
| `--max-sessions` | `auto` | `auto` finds the driver's own limit: the codec nodes are opened alone until an open is refused (the instance cap, for example `EBUSY` from iris), then the mixed workload is opened up to that cap until a session is refused (the resource limit, `ENOMEM` at `REQBUFS` or a `STREAMON` refusal). Without an open refusal the search stops at a generic safety bound of 256 sessions (lower when the open-file limit is lower), which is logged as such. `N` caps the search at `N` sessions instead (operator override). The detected limit, the refusal stage and errno, and the source of the cap (`detected`, safety bound or `cli`) are printed |
| `--frames` | `30` | Frames of each 720p AVC encoder session |
| `--hd-frames` | `20` | Frames of each 1080p decoder session |
| `--dec-size` | `1920x1080` | Decoder frame size, must be inside the `ENUM_FRAMESIZES` range the decoder and encoder nodes report for AVC (HEVC decoders are left out when HEVC does not fit); otherwise the suite SKIPs and prints the offered range |
| `--enc-size` | `1280x720` | Encoder frame size, must be inside the encoder's AVC `ENUM_FRAMESIZES` range, otherwise SKIP with the offered range |
| `--enc-client` | `auto` | Encoder client. `auto` uses `iris_v4l2_test`. When it fails with its known client limitation (`VIDIOC_QUERYBUF failed while allocating mmap buf`, the upstream iris driver) and `v4l2-ctl` encodes the same input on the same node with the same controls (profile, level, rate control mode, frame-level rate control, bitrate, header mode, printed as set and as read back), every encoder session of the run uses `v4l2-ctl`, and the console says which client ran. Any other `iris_v4l2_test` failure, or both failing, is a FAIL. `iris_v4l2_test` or `v4l2-ctl` forces one |
| `--enc-profile` | `auto` | AVC encoder profile. `auto` takes the first of high, main and baseline in the encoder's profile menu (`QUERYMENU`), with no profile control set when the menu is not registered. `high`, `main` or `baseline` selects one, SKIP when the menu does not offer it. HEVC encodes use main, and HEVC decoders are left out when the HEVC menu has no main |
| `--fps` | `auto` | Encoder frame rate. `auto` uses 30 when the encoder offers it at both sizes (`ENUM_FRAMEINTERVALS`, NV12), otherwise the nearest offered rate, and 30 when the encoder enumerates no intervals. `N` selects that rate, SKIP when it is outside the offered range. The v4l2-ctl encoder client cannot set a rate (single-plane `VIDIOC_S_PARM`), so its sessions run at the rate a fresh handle reports (`VIDIOC_G_PARM`): a detected rate is replaced by it and printed, and an `N` that differs from it SKIPs. The selected profile, level and rate are printed with their source (`detected`, `cli` or `default`) |
| `--iterations` | `3` | Counted rounds after one warm-up round |
| `--workload` | `1` | `1` runs the mixed encode and decode set in every round, `0` only starts and stops sessions |
| `--leak-limit-kb` | `65536` | Steady growth of `kernel_kb` or `sunreclaim_kb` over the run that fails |

The LAVA YAML maps each parameter to the option of the same name (upper case). An installed
`iris_v4l2_test` takes precedence over the staged copy in `/home/testkit-media/tools/Lava_binaries`.
No clip bundle is needed, the inputs are generated. About 1 GiB free space under the working
directory is needed with the defaults, otherwise the suite SKIPs and names the amount.

## What it checks

Each round starts the discovery limit of client sessions, requires one more to be refused, runs the verified mixed workload at the limit of the real streams (unless `--workload 0`; that limit is found once before the rounds as the concurrency suite does: a refusal at open is the instance cap, a resource refusal raises a real set while client sessions opened next to it are accepted), then checks that no descriptor of a codec node stays open, that the kernel log has no codec fault, and records `system_resource_snapshot`. Round 0 is a warm-up that is not part of the trend. `kernel_kb` and `sunreclaim_kb` are judged with `system_resource_trend_growth` (median and trimmed mean of the per-round increments), not by endpoints. The first failing round is reported and ends the run. The leak limit is a parameter that has no per-board data yet, so it is generous.

## Standalone usage

Copy the repository (or `Runner/utils` and this directory) to the target and run as root:

```sh
cd Runner/suites/Multimedia/Video/Video_V4L2_Max_Sessions_Stability
./run.sh --help
./run.sh                    # detect the session limit
./run.sh --max-sessions 8   # search at most 8 sessions (override)
```

The verdict is the same as in LAVA: the result is `Video_V4L2_Max_Sessions_Stability.res` in the working directory and the
logs are under `results/Video_V4L2_Max_Sessions_Stability/run-*`. No network or LAVA helper is used. The session client is
`Runner/utils/video_session_client.py` (needs `python3`).

## Known limits

The session client starts a decoder session without feeding a bitstream, as the decoder capture
queue only starts once the stream header is parsed. The limit it finds is the driver admission
limit on formats and sizes; the load a session adds also depends on its frame rate, so a session
that the real run adds on top of the discovered limit can still be refused and then FAILs.
