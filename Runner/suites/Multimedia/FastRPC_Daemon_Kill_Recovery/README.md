# FastRPC_Daemon_Kill_Recovery

Config 2/overlay build required (FastRPC/DSP image with systemd).

Kills the FastRPC domain daemon with SIGKILL repeatedly and checks that systemd respawns it, that it reopens its /dev/fastrpc-* endpoint, that a signed-PD fastrpc_test transaction succeeds again and that the DSP and kernel log stay clean.

One YAML per domain: `FastRPC_Daemon_Kill_Recovery.yaml` (adsp, `adsprpcd.service`) and
`FastRPC_Daemon_Kill_Recovery_CDSP.yaml` (cdsp, `cdsprpcd.service`). `cdsp1` and `gdsp0` can be selected
with `--domain-name` when the unit is installed. The unit's `Restart=` policy
decides the respawn (the component unit uses `Restart=on-failure`,
`RestartSec=5`).

Baseline: unit active/running, MainPID is a `*rpcd*` process holding an open
`/dev/fastrpc-<domain>[-secure]` fd, the DSP remoteproc has not crashed in this
boot, a signed-PD `fastrpc_test` run passes. Each kill cycle: `systemctl
reset-failed` (so StartLimitBurst does not mask results), SIGKILL MainPID, old
PID gone within `KILL_TO`, new MainPID active/running and endpoint reopened
within `RESPAWN_TO` (`Restart=no` FAILs naming the policy), a signed-PD
transaction within `RECOVERY_TO` of the kill, remoteproc running with no new
crash, no kernel fault in the log delta. Cleanup leaves the unit
active/running. Times per cycle are printed and kept in `results/<name>/`.

## Standalone usage

```sh
cd Runner/suites/Multimedia/FastRPC_Daemon_Kill_Recovery
./run.sh
./run.sh --domain-name cdsp --result-name FastRPC_Daemon_Kill_Recovery_CDSP
./run.sh --respawn-policy manual   # start the unit here, check reattach only
```

| Option | Variable | Default |
|---|---|---|
| `--domain-name` | `DOMAIN_NAME` | adsp |
| `--kill-to` | `KILL_TO` | 5 |
| `--respawn-to` | `RESPAWN_TO` | 15 |
| `--recovery-to` | `RECOVERY_TO` | 30 |
| `--timeout` | `TIMEOUT` | 60 |
| `--boot-to` | `BOOT_TO` | 30 |
| `--settle` | `SETTLE` | 2 |
| `--respawn-policy` | `RESPAWN_POLICY` | auto |
| `--bin-dir` | `BIN_DIR` | /usr/bin |
| `--iterations` | `ITERATIONS` | 30 |
| `--result-name` | | `FastRPC_Daemon_Kill_Recovery` |

Needs root. SKIP: not root, systemd not PID 1, `fastrpc_test` or its DSP
skeletons absent, the domain remoteproc absent or not running, the daemon unit
not installed.
