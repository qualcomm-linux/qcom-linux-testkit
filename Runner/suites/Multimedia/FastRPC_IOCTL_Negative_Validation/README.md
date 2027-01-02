# FastRPC_IOCTL_Negative_Validation

Functional negative-path suite for the FastRPC character devices (PRD PR54672).
Requires the image overlay build (FastRPC driver and DSP firmware).

For every accessible `/dev/fastrpc-<domain>[-secure]` node a bundled python
client (`Runner/utils/fastrpc_ioctl_client.py`, ioctl numbers of
`include/uapi/misc/fastrpc.h`) sends invalid requests, each on a fresh fd in a
forked child with a timeout so a hang is detected:

- unknown ioctl numbers -> ENOTTY (default of `fastrpc_device_ioctl`)
- NULL and unmapped argument pointers for every struct ioctl, including INVOKE
  with an unmapped `args` array -> EFAULT (`copy_from_user`)
- INVOKE of the init handle from user space before attach -> EPERM/EINVAL/EPIPE
- INIT_CREATE with `filelen` above 2 MiB or an invalid file fd; INIT_CREATE_STATIC
  with an oversized name length
- MMAP with flags 0 or a user `vaddrin`; MUNMAP and MEM_UNMAP of never-mapped
  addresses -> EINVAL; MEM_MAP with an invalid or non dma-buf fd
- FREE_DMA_BUFF (not implemented by the driver, rejected)
- GET_DSP_INFO with attribute >= 256 -> EOVERFLOW; SET_OPTION with an unknown
  request or non-zero reserved words -> EINVAL

Probes marked strict fail on a different errno; the others only require that the
request is rejected. Driver `dev_err` lines caused by rejected requests are
expected and are not faults; the gate is `kernel_fault_report` on the kernel-log
delta (FastRPC, remoteproc, SMMU), no remoteproc crash/recovery line, remoteproc
still `running`, and a positive control (signed-PD `fastrpc_test`, else a valid
GET_DSP_INFO).

## Standalone usage

    ./run.sh [--node /dev/fastrpc-cdsp] [--probe-timeout 10] [--bin-dir DIR]

Run as root on the target. The verdict is written to
`FastRPC_IOCTL_Negative_Validation.res` in the current directory; evidence is under
`results/`. YAML params `NODE`, `PROBE_TIMEOUT`, `BIN_DIR` map to the options.

## SKIP conditions

Not root, python3 absent, or no accessible `/dev/fastrpc-*` character device.

## Not covered here

Companion suites: FastRPC_IOCTL_Negative_Concurrency and FastRPC_IOCTL_Negative_Stability. The KPI level is omitted.
