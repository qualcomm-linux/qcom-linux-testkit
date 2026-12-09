# syslog_socket_activation

Checks that sending a fresh syslog message activates `rsyslog.service` through
`syslog.socket` and that the message appears in the current-boot journal. The
test uses the shared logging helper to generate and verify a per-run token.

The test stops `rsyslog.service` during the check and restores it on normal,
failure, or signal cleanup. Run it on a dedicated test device.

`REQUIRE_SYSLOG_SOCKET` defaults to `false`. If either unit is unavailable,
the test reports SKIP by default; set the LAVA parameter to `true` when the
image is required to provide both units.

The result is written to `syslog_socket_activation.res` in the invocation
directory. Systemd and logger diagnostics are retained in a unique directory
under `results/syslog_socket_activation/`.
