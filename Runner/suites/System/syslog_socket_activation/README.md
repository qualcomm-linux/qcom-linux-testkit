# syslog_socket_activation

Checks that `rsyslog.service` is stopped while `syslog.socket` is closed, then
arms the socket and verifies a fresh test token reaches the rsyslog sink and
current-boot journal. System log traffic may activate rsyslog while the socket
is being armed, so the testcase records that state and still requires the
unique token to reach both destinations.

The test stops `rsyslog.service` during the check and restores it on normal,
failure, or signal cleanup. Run it on a dedicated test device.

`REQUIRE_SYSLOG_SOCKET` defaults to `false`. If either unit is unavailable,
the test reports SKIP by default; set the LAVA parameter to `true` when the
image is required to provide both units.

The result is written to `syslog_socket_activation.res` in the invocation
directory. Systemd and logger diagnostics are retained in a unique directory
under `results/syslog_socket_activation/`.
