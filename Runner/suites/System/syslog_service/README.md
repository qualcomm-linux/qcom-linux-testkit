# rsyslog_service

Checks that `rsyslog.service` is loaded and active/running using a bounded
systemd property query.

`REQUIRE_RSYSLOG` defaults to `false`. If the service is unavailable, the test
reports SKIP by default; set the LAVA parameter to `true` when the image is
required to provide rsyslog, and absence is reported as FAIL.

The result is written to `rsyslog_service.res` in the invocation directory.
The systemd query output is stored in a unique directory under
`results/rsyslog_service/` and replayed through the shared labeled-log helper.
