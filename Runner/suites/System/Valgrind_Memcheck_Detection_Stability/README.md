# Valgrind_Memcheck_Detection_Stability

Stability suite: repeated valgrind runs as a CI job would do nightly. Every iteration runs the control and two defect modes (rotating over eight, so four iterations cover all). Per iteration: the defect is reported, the control stays clean with a constant error count, and no valgrind process or shell descriptor is left. At the end MemAvailable drift is logged (optional goal) and the kernel log is checked for python3/memcheck fault blocks.

Build requirement: base image (runs unchanged on the overlay image).

## Standalone usage

```sh
cd Runner/suites/System/Valgrind_Memcheck_Detection_Stability
./run.sh [--timeout N] [--iterations N] [--duration N] [--max-memavail-drop-kb N]
cat Valgrind_Memcheck_Detection_Stability.res
```

The script needs no LAVA, network or compiler: the workloads are python3 ctypes programs (`Runner/utils/valgrind_workload.py`) run as `valgrind --tool=memcheck --leak-check=full --errors-for-leak-kinds=definite` with `PYTHONMALLOC=malloc`. Every option has a YAML parameter of the same name and default.

## Parameters

| Option | Env / YAML param | Default | Meaning |
|---|---|---|---|
| --timeout | VG_TIMEOUT | 300 | seconds allowed for one valgrind run |
| --iterations | VG_ITERATIONS | 4 | iterations; each runs the control and two rotating defect modes |
| --duration | VG_DURATION | 0 | seconds; when set, keep iterating until the time is used up (at least --iterations) |
| --max-memavail-drop-kb | VG_MAX_MEMAVAIL_DROP_KB | 0 | optional goal for the MemAvailable drop over the run in kB, 0 = report only |

## Cases

A console table lists per run: iteration, mode, time, exit code, error count, MemAvailable and fd count.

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
