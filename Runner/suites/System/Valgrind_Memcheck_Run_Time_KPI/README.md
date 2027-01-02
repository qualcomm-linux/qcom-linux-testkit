# Valgrind_Memcheck_Run_Time_KPI

KPI suite: wall time in milliseconds of one memcheck run of each workload (build: base image, python3 ctypes workload, PYTHONMALLOC=malloc). A sample counts only when the run completed and the defect was reported. The native python3 run time and the slowdown (x10) are reported for reference. Results table: `results/Valgrind_Memcheck_Run_Time_KPI/valgrind_run_time_kpi.csv`, also printed to the console. The goal `--max-median-ms` is optional and has no default because no board data exists yet.

Build requirement: base image (runs unchanged on the overlay image).

## Standalone usage

```sh
cd Runner/suites/System/Valgrind_Memcheck_Run_Time_KPI
./run.sh [--timeout N] [--samples N] [--warmup N] [--modes N] [--max-median-ms N]
cat Valgrind_Memcheck_Run_Time_KPI.res
```

The script needs no LAVA, network or compiler: the workloads are python3 ctypes programs (`Runner/utils/valgrind_workload.py`) run as `valgrind --tool=memcheck --leak-check=full --errors-for-leak-kinds=definite` with `PYTHONMALLOC=malloc`. Every option has a YAML parameter of the same name and default.

## Parameters

| Option | Env / YAML param | Default | Meaning |
|---|---|---|---|
| --timeout | VG_TIMEOUT | 300 | seconds allowed for one valgrind run |
| --samples | VG_SAMPLES | 5 | measured samples per workload |
| --warmup | VG_WARMUP | 1 | unmeasured warm-up runs per workload |
| --modes | VG_KPI_MODES | control leak invalid_write | space separated workload modes to measure |
| --max-median-ms | VG_MAX_MEDIAN_MS | 0 | optional goal: fail when a median run time exceeds it, 0 = report only |

## Cases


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
