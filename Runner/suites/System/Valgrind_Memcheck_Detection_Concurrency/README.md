# Valgrind_Memcheck_Detection_Concurrency

Concurrency suite: several developers or CI jobs run valgrind at once on a shared board. N clients (default auto: one per online CPU, at most one per defect mode; a given number is capped at nproc) start together with different defects (leak, invalid read, invalid write, double free, struct overflow, array overflow/underflow, use after free). Each client has its own process, log and result.

Build requirement: base image (runs unchanged on the overlay image).

## Standalone usage

```sh
cd Runner/suites/System/Valgrind_Memcheck_Detection_Concurrency
./run.sh [--timeout N] [--clients N] [--rounds N] [--load-workers N]
cat Valgrind_Memcheck_Detection_Concurrency.res
```

The script needs no LAVA, network or compiler: the workloads are python3 ctypes programs (`Runner/utils/valgrind_workload.py`) run as `valgrind --tool=memcheck --leak-check=full --errors-for-leak-kinds=definite` with `PYTHONMALLOC=malloc`. Every option has a YAML parameter of the same name and default.

## Parameters

| Option | Env / YAML param | Default | Meaning |
|---|---|---|---|
| --timeout | VG_TIMEOUT | 300 | seconds allowed for one valgrind run |
| --clients | VG_CLIENTS | auto | overlapping valgrind clients per round: auto = one per online CPU (nproc), at most one per defect mode (8); a number is capped at nproc |
| --rounds | VG_ROUNDS | 1 | rounds, each idle then under CPU background load |
| --load-workers | VG_LOAD_WORKERS | auto | busy-loop workers for the loaded phase, auto (or 0) = nproc |

## Cases

- Overlap is asserted from monotonic start/end times: the last start must precede the first end.
- Isolation: a client's report must contain its own defect pattern and none of the other clients' patterns.
- The loaded phase repeats the round with one busy-loop worker per CPU.
- No valgrind or workload process may be left afterwards.

## SKIP conditions

- valgrind not in PATH, or no `lib*/valgrind/memcheck-*` tool file.
- python3 missing.
- libstdc++.so.6 missing (mismatched case only).

## Image applicability

| Image | valgrind | python3 | libstdc++ | Verdict |
|---|---|---|---|---|
| base (qcom-multimedia-image) | shipped (the suite requirement) | shipped | shipped with the C++ runtime | runs |
| overlay (Config 2) | inherits base | inherits base | inherits base | runs |
| debug / RT | inherits base | inherits base | inherits base | not required |

Absent valgrind, memcheck tool or python3 is a SKIP naming the missing file. A
missing libstdc++.so.6 SKIPs only the mismatched-delete case. A shipped
valgrind that does not report a defect is a FAIL. The packaging lines were not
re-verified against meta-qcom-distro here: confirm before relying on the
matrix (open item in the PR).

The console log carries the valgrind version, each command line, the workload output, the matched pattern per case and, for a FAIL, the last 60 lines of the memcheck report.

## Distributions

| Distribution | valgrind and python3 |
|---|---|
| Yocto (meta-qcom) | image-managed; nothing is installed at run time |
| Debian, Ubuntu | installed through the shared package provider when missing (`apt:valgrind=valgrind`, `apt:python3=python3` in `Runner/config/pkg_command_map.conf`) |
| CentOS Stream | installed through the shared package provider when missing (`rpm:valgrind=valgrind`, `rpm:python3=python3`) |

Set `CHECK_DEPS_RECOVER=0` to stop the run from installing packages. A tool that is still missing after recovery is a SKIP naming it.

## Runtime

Each round runs the clients twice (idle, then with busy-loop load). The load
defaults to nproc/2 workers (min 1) so the valgrind clients keep CPU on a
4x Cortex-A53 board. The log prints each client's start and end and the slowest
client's duration per phase; raise `--timeout` only from that figure.
