# FastRPC_IOCTL_Negative_Concurrency

Concurrency level companion of FastRPC_IOCTL_Negative_Validation (PRD PR54672), image
overlay build. It reuses `Runner/utils/fastrpc_ioctl_client.py` and
`Runner/utils/lib_fastrpc_negative.sh`; see the Validation README for the probe list.

N clients (default min(nproc,8)) run the full probe set on the same endpoint together, with two valid GET_DSP_INFO clients; every PID is waited for, each must report all probes rejected, none may hang, and the endpoint must answer a valid request afterwards.

## Standalone usage

    ./run.sh [--node /dev/fastrpc-cdsp] [--clients N] [--probe-timeout SEC]

Result: `FastRPC_IOCTL_Negative_Concurrency.res` in the current directory, evidence under `results/`.

## SKIP conditions

Not root, python3 absent, no accessible /dev/fastrpc-* character device.
