# FastRPC_Daemon_Kill_Recovery_Stability

Config 2/overlay build required (FastRPC/DSP image with systemd).

Repeats the daemon SIGKILL cycle and checks on every iteration respawn, endpoint reattach, a transaction, the daemon fd and task counts against the first respawned daemon, the unit restart counter and the kernel log.

One YAML per domain: `FastRPC_Daemon_Kill_Recovery_Stability.yaml` (adsp, `adsprpcd.service`) and
`FastRPC_Daemon_Kill_Recovery_Stability_CDSP.yaml` (cdsp, `cdsprpcd.service`). `cdsp1` and `gdsp0` can be selected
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
cd Runner/suites/Multimedia/FastRPC_Daemon_Kill_Recovery_Stability
./run.sh
./run.sh --domain-name cdsp --result-name FastRPC_Daemon_Kill_Recovery_Stability_CDSP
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
| `--iterations` | `ITERATIONS` | 20 |
| `--duration` | `DURATION` | 480 |
| `--fd-slack` | `FD_SLACK` | 2 |
| `--task-slack` | `TASK_SLACK` | 2 |
| `--slab-slack` | `SLAB_SLACK_KB` | 32768 |
| `--result-name` | | `FastRPC_Daemon_Kill_Recovery_Stability` |

Needs root. SKIP: not root, systemd not PID 1, `fastrpc_test` or its DSP
skeletons absent, the domain remoteproc absent or not running, the daemon unit
not installed.

Slab growth over the first cycle is gated by `SLAB_SLACK_KB` (a leak bound, not a tight limit, since Slab is system-wide); MemAvailable is logged as evidence only.

When `DURATION` ends the run before min(`ITERATIONS`, 5) kill cycles completed, the suite FAILs naming the shortfall, because the fd, task and slab comparisons need several cycles.
