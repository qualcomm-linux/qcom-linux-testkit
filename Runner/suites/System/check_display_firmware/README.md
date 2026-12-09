# check_display_framebuffer

Checks for the MSM DRM framebuffer interface. It requires `/dev/fb0` to be a
character device and `/sys/class/graphics/fb0/name` to report `msmdrmfb`.

This validates the framebuffer device and driver name; it does not inspect
display firmware files or firmware versions.

The result is written to `check_display_framebuffer.res` in the invocation
directory. Any diagnostic artifacts are kept in a unique directory under
`results/check_display_framebuffer/`.
