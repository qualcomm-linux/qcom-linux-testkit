# FastRPC_IOCTL_Negative_Stability

Stability level companion of FastRPC_IOCTL_Negative_Validation (PRD PR54672), image
overlay build. It reuses `Runner/utils/fastrpc_ioctl_client.py` and
`Runner/utils/lib_fastrpc_negative.sh`; see the Validation README for the probe list.

ITERATIONS rounds (default 20) of probe set plus a valid request; the first failing iteration is reported, leftover client processes are counted, MemAvailable and Slab are printed (a goal is applied only with --max-mem-drop-kb).

## Standalone usage

    ./run.sh [--node /dev/fastrpc-cdsp] [--iterations N] [--max-mem-drop-kb KB] [--mem-guard-pct P] [--mem-guard-kb KB] [--probe-timeout SEC]

Result: `FastRPC_IOCTL_Negative_Stability.res` in the current directory, evidence under `results/`.

## SKIP conditions

Not root, python3 absent, no accessible /dev/fastrpc-* character device.

The memory guard is a safety cap against a board reset, not a leak goal (`--max-mem-drop-kb` is the goal). `--mem-guard-pct` (default 10) and the optional absolute `--mem-guard-kb` (the lower cap applies, useful on large-RAM boards) stop the run when MemAvailable is beyond the cap and strictly fell across 3 consecutive iteration samples (i-2, i-1, i; the initial baseline sample is not in that chain), so an unrelated one-off drop does not trip it; the FAIL reports MemAvailable and Slab figures as an observation. LAVA run 51972811513 showed about 40 MB lost per iteration on qrb2210-rb1 before the board reset.
