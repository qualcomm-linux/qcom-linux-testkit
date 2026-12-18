# check_video_device

Checks that `/dev/video0` exists as a character device. It also collects
video-related kernel messages for diagnostics when `dmesg` is available and
readable; kernel messages do not determine the result.

This validates the video device node, not video firmware files or firmware
versions.

The result is written to `check_video_device.res` in the invocation
directory. Device listings and kernel-log diagnostics are stored in a unique
directory under `results/check_video_device/`.
