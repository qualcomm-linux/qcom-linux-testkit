# FastRPC_IOCTL_Negative_Stability

Stability level companion of FastRPC_IOCTL_Negative_Validation (PRD PR54672), image
overlay build. It reuses `Runner/utils/fastrpc_ioctl_client.py` and
`Runner/utils/lib_fastrpc_negative.sh`; see the Validation README for the probe list.

ITERATIONS rounds (default 20) of probe set plus a valid request; the first failing iteration is reported, leftover client processes are counted, MemAvailable and Slab are printed (a goal is applied only with --max-mem-drop-kb).

## Standalone usage

    ./run.sh [--node /dev/fastrpc-cdsp] [--iterations N] [--max-mem-drop-kb KB] [--probe-timeout SEC]

Result: `FastRPC_IOCTL_Negative_Stability.res` in the current directory, evidence under `results/`.

## SKIP conditions

Not root, python3 absent, no accessible /dev/fastrpc-* character device.
