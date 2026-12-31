# Video_V4L2_Max_Sessions_Functional_Validation

Discover the combined encode and decode session limit and validate how the driver refuses the next session.

Level: functional. Applies to base and overlay builds with the iris or venus V4L2 codec driver.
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
| `--rounds` | `2` | Discovery rounds, every round must find the same limit |

The LAVA YAML maps each parameter to the option of the same name (upper case). An installed
`iris_v4l2_test` takes precedence over the staged copy in `/home/testkit-media/tools/Lava_binaries`.
No clip bundle is needed, the inputs are generated. About 1 GiB free space under the working
directory is needed with the defaults, otherwise the suite SKIPs and names the amount.

## What it checks

1. Opens mixed sessions (even index: 1080p decoder, alternating HEVC and AVC; odd index: 720p AVC encoder) one by one. A session counts when it was opened, formatted (`S_FMT` on both queues), given buffers (`REQBUFS`) and started (`STREAMON`). The first refusal ends the search and its stage and errno are logged.
2. Tries one more session: it must be refused cleanly while every held session still accepts `STREAMON` (still streaming) and then stops with `STREAMOFF` without error.
3. Repeats the search for `--rounds` rounds: the limit must be identical, so closing sessions returns all capacity, and no codec node descriptor may stay open.
4. Refills the limit in one go, requires the next session to be refused again, and requires half the limit to be accepted.
5. A codec fault in the kernel log (`kernel_log_window_faults`, module filter iris, venus, vidc, v4l2, vb2) fails each phase.

SKIP: `python3`, `iris_v4l2_test` or a decoder and an encoder node are absent, the kernel log is unreadable, or the driver accepts the search cap of sessions without refusing.
FAIL: the first session is refused, a held session degrades, the session beyond the limit is accepted, the limit differs between rounds, descriptors leak or a kernel fault is logged.

## Standalone usage

Copy the repository (or `Runner/utils` and this directory) to the target and run as root:

```sh
cd Runner/suites/Multimedia/Video/Video_V4L2_Max_Sessions_Functional_Validation
./run.sh --help
./run.sh                    # detect the session limit
./run.sh --max-sessions 8   # search at most 8 sessions (override)
```

The verdict is the same as in LAVA: the result is `Video_V4L2_Max_Sessions_Functional_Validation.res` in the working directory and the
logs are under `results/Video_V4L2_Max_Sessions_Functional_Validation/run-*`. No network or LAVA helper is used. The session client is
`Runner/utils/video_session_client.py` (needs `python3`).

## Known limits

The session client starts a decoder session without feeding a bitstream, as the decoder capture
queue only starts once the stream header is parsed. The limit it finds is the driver admission
limit on formats and sizes; the load a session adds also depends on its frame rate, so a session
that the real run adds on top of the discovered limit can still be refused and then FAILs.
