#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# Repeat CPU offline/online cycles on every hot-pluggable CPU and check, on
# every cycle, that the CPU leaves and rejoins the online mask, that a pinned
# task runs on it again, that its CPUFreq policy and cpuidle states are back,
# and, on every iteration, that no new kernel error appeared and memory,
# thread and file descriptor use stayed flat.

SCRIPT_DIR="$(
    cd "$(dirname "$0")" || exit 1
    pwd
)"
INIT_ENV=""
SEARCH="$SCRIPT_DIR"
while [ "$SEARCH" != "/" ]; do
    if [ -f "$SEARCH/init_env" ]; then
        INIT_ENV="$SEARCH/init_env"
        break
    fi
    SEARCH=$(dirname "$SEARCH")
done
if [ -z "$INIT_ENV" ]; then
    echo "[ERROR] Could not find init_env (starting at $SCRIPT_DIR)" >&2
    exit 1
fi
if [ -z "${__INIT_ENV_LOADED:-}" ]; then
    # shellcheck disable=SC1090
    . "$INIT_ENV"
    __INIT_ENV_LOADED=1
fi
# shellcheck disable=SC1090
. "$INIT_ENV"
# shellcheck disable=SC1091
. "$TOOLS/functestlib.sh"

TESTNAME="CPU_Hotplug_Stability"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1
# shellcheck disable=SC2034 # Consumed by check_dependencies.
CHECK_DEPS_RECOVER=0

ITERATIONS=5
DURATION=0
SEL_CPUS=""
INCLUDE_BOOT_CPU=0
TIMEOUT=1200
IDLE_WAIT=5
# Resource growth allowed between the first and the last iteration.
MEM_DROP_KB=65536
SUNRECLAIM_GROWTH_KB=16384
THREAD_GROWTH=64
FILE_GROWTH=256

usage() {
    cat <<EOF
Usage: $0 [--iterations N] [--duration S] [--cpus LIST] [--include-boot-cpu 0|1] [--timeout S] [--idle-wait S] [--help]

  --iterations N  Offline/online cycles per CPU, 1 to 10000 (default $ITERATIONS)
  --duration S    Run iterations until S seconds have passed instead of a
                  fixed count, 0 to 86400 (default $DURATION, use --iterations),
                  must be below --timeout
  --cpus LIST     Hot-pluggable CPUs to cycle, Linux CPU list such as 1-3,5
                  (default: every online CPU with a writable cpuN/online,
                  without the boot CPU0 unless --include-boot-cpu 1)
  --include-boot-cpu B  1 adds the boot CPU0 to the default selection,
                  cycled last (default $INCLUDE_BOOT_CPU). A boot CPU that does
                  not come back online leaves the rest of the boot without it,
                  so run it in its own boot
  --timeout S     Bound for the whole run, 60 to 86400 (default $TIMEOUT)
  --idle-wait S   Seconds to wait for a restored CPU to enter cpuidle again,
                  1 to 60 (default $IDLE_WAIT)
EOF
}

# parse_args <args...>
# Parse the command line into the suite settings.
parse_args() {
    while [ "$#" -gt 0 ]; do
        case "$1" in
            --iterations|--duration|--cpus|--include-boot-cpu|--timeout|--idle-wait)
                [ "$#" -ge 2 ] || test_result_finish FAIL "$1 needs a value"
                case "$1" in
                    --iterations) ITERATIONS=$2 ;;
                    --duration) DURATION=$2 ;;
                    --cpus) SEL_CPUS=$2 ;;
                    --include-boot-cpu) INCLUDE_BOOT_CPU=$2 ;;
                    --timeout) TIMEOUT=$2 ;;
                    --idle-wait) IDLE_WAIT=$2 ;;
                esac
                shift 2
                ;;
            --help|-h)
                usage
                exit 0
                ;;
            *)
                test_result_finish FAIL "Unsupported option: $1, see --help"
                ;;
        esac
    done
}

# check_range <option> <value> <min> <max>
# FAIL the run when value is not a decimal within [min, max].
check_range() {
    case "$2" in
        ''|*[!0-9]*) test_result_finish FAIL "$1 must be a decimal number, got '$2'" ;;
    esac
    if [ "${#2}" -gt 6 ] || [ "$2" -lt "$3" ] || [ "$2" -gt "$4" ]; then
        test_result_finish FAIL "$1 must be between $3 and $4, got '$2'"
    fi
}

parse_args "$@"

# Seed the wall clock before the first step so the console timestamps
# are real; every duration below stays on the monotonic clock.
ensure_reasonable_clock || log_warn "System clock is still before 2020; durations stay monotonic"
wait_for_time_sync || log_info "System clock is not synchronized; durations stay monotonic"

check_range --iterations "$ITERATIONS" 1 10000
check_range --duration "$DURATION" 0 86400
check_range --include-boot-cpu "$INCLUDE_BOOT_CPU" 0 1
check_range --timeout "$TIMEOUT" 60 86400
check_range --idle-wait "$IDLE_WAIT" 1 60
if [ "$DURATION" -gt 0 ] && [ "$DURATION" -ge "$TIMEOUT" ]; then
    test_result_finish FAIL "--duration $DURATION must be below --timeout $TIMEOUT, which bounds the whole run, set --timeout (HOTPLUG_TIMEOUT) above the duration plus one iteration"
fi

if ! CHECK_DEPS_NO_EXIT=1 check_dependencies awk grep sed tr cat sort taskset wc find date sleep readlink; then
    test_result_finish SKIP "Image-provided utilities for CPU hotplug are unavailable (awk grep sed tr cat sort taskset wc find date sleep readlink)"
fi
OUT_DIR=$(test_create_run_directory "$PWD/results/$TESTNAME") ||
    test_result_finish FAIL "Cannot create evidence under CWD=$PWD"
WRITE_DIR="$OUT_DIR/writes"
mkdir -p "$WRITE_DIR" || test_result_finish FAIL "Cannot create $WRITE_DIR"
log_info "Evidence: $OUT_DIR"

[ "$(id -u)" -eq 0 ] || test_result_finish FAIL "CPU hotplug needs root to write /sys/devices/system/cpu/cpuN/online"
BASE_ONLINE=$(read_first_line /sys/devices/system/cpu/online)
kernel_cpu_list_valid "$BASE_ONLINE" ||
    test_result_finish FAIL "/sys/devices/system/cpu/online is unreadable or malformed ('$BASE_ONLINE')"
online_count=$(expand_cpu_list "$BASE_ONLINE" | kernel_count_lines)
[ "$online_count" -ge 2 ] ||
    test_result_finish SKIP "Only $online_count CPU is online ($BASE_ONLINE), the last online CPU cannot be taken offline"

CAPABLE=$(cpu_hotplug_capable_cpus | tr '\n' ' ')
if [ -z "$CAPABLE" ]; then
    hp_cfg=$(kernel_config_state CONFIG_HOTPLUG_CPU 2>/dev/null || printf 'unknown\n')
    if [ "$hp_cfg" = y ]; then
        test_result_finish FAIL "CONFIG_HOTPLUG_CPU=y but no online CPU of $BASE_ONLINE has a writable cpuN/online, the enable method refused hotplug for every CPU"
    fi
    test_result_finish SKIP "No online CPU has a writable cpuN/online (CONFIG_HOTPLUG_CPU=$hp_cfg), build the kernel with CONFIG_HOTPLUG_CPU=y"
fi
boot_note=""
if [ -n "$SEL_CPUS" ]; then
    kernel_cpu_list_valid "$SEL_CPUS" || test_result_finish FAIL "--cpus '$SEL_CPUS' is not a Linux CPU list"
    SELECTED=$(expand_cpu_list "$SEL_CPUS" | tr '\n' ' ')
    for hp_cpu in $SELECTED; do
        case " $CAPABLE " in
            *" $hp_cpu "*) ;;
            *) test_result_finish FAIL "--cpus selects CPU$hp_cpu, which is not an online hot-pluggable CPU (hot-pluggable: $CAPABLE)" ;;
        esac
    done
    case " $SELECTED " in
        *" 0 "*) ;;
        *) [ "$INCLUDE_BOOT_CPU" -eq 0 ] ||
            log_info "--include-boot-cpu 1 is ignored: --cpus '$SEL_CPUS' does not list the boot CPU0, only the listed CPUs are cycled" ;;
    esac
else
    SELECTED=$CAPABLE
    # A boot CPU that does not come back online, or panics doing so, takes
    # the rest of the boot with it: cycle it only when selected.
    # shellcheck disable=SC2086 # Split the CPU list.
    if [ "$INCLUDE_BOOT_CPU" -eq 0 ] && SELECTED=$(cpu_hotplug_without_boot_cpu $CAPABLE); then
        boot_note=", the boot CPU0 not cycled (--include-boot-cpu 1)"
        log_info "The boot CPU0 is not cycled, select it with --include-boot-cpu 1 (INCLUDE_BOOT_CPU) or --cpus, in its own boot"
        [ -n "$SELECTED" ] ||
            test_result_finish SKIP "Only the boot CPU0 is hot-pluggable ($CAPABLE), cycle it with --include-boot-cpu 1 (INCLUDE_BOOT_CPU) or --cpus 0"
    fi
fi
# shellcheck disable=SC2086 # Split the CPU list.
SELECTED=$(cpu_hotplug_boot_cpu_last $SELECTED)
sel_count=$(printf '%s\n' "$SELECTED" | wc -w | tr -d '[:space:]')
if [ "$sel_count" -ge "$online_count" ]; then
    log_info "Every online CPU is hot-pluggable, they are cycled one at a time so $((online_count - 1)) stay online"
fi
log_info "Kernel: $(uname -r) cpuidle driver: $(read_first_line /sys/devices/system/cpu/cpuidle/current_driver || true) online: $BASE_ONLINE"
log_info "Hot-pluggable CPUs: $CAPABLE, cycled in order: $SELECTED (boot CPU last when selected)"
if boot_off=$(cpu_hotplug_boot_cpu_offline_note "$BASE_ONLINE"); then
    log_warn "$boot_off"
fi

cpu_hotplug_reset_registry
# cleanup
# Bring every CPU this run offlined back online and retain a restore failure.
cleanup() {
    if ! cpu_hotplug_cleanup_registered; then
        printf '%s FAIL\n' "$TESTNAME" >"$RES_FILE"
        return 1
    fi
    return 0
}
# shellcheck disable=SC2034 # Consumed by shared finalization.
TEST_RESULT_CLEANUP=cleanup
trap cleanup 0
trap 'test_result_finish FAIL "CPU hotplug stability interrupted"' HUP INT TERM

# Baseline per-CPU CPUFreq policy and cpuidle states.
BASE_FILE="$OUT_DIR/baseline.txt"
: >"$BASE_FILE"
for hp_cpu in $SELECTED; do
    printf 'cpu%s cluster=%s freq: %s idle: %s\n' "$hp_cpu" "$(cpu_cluster_key "$hp_cpu")" \
        "$(cpufreq_cpu_policy_state "$hp_cpu" || printf 'none')" \
        "$(cpuidle_cpu_state_signature "$hp_cpu" || printf 'none')" >>"$BASE_FILE"
done
log_file_with_label BASELINE "$BASE_FILE"

deadline=$(($(get_monotonic_seconds) + TIMEOUT))
# shellcheck disable=SC2034 # Bound consumed by the shared hotplug helpers.
CPU_HOTPLUG_DEADLINE=$deadline
start_s=$(get_monotonic_seconds)
CYCLES="$OUT_DIR/cycles.tsv"
HEALTH="$OUT_DIR/health.tsv"
printf 'iteration\tcpu\tresult\tdetail\n' >"$CYCLES"
printf 'iteration\tresources\n' >"$HEALTH"
printf '0\t%s\n' "$(system_resource_snapshot | tr ' ' '\t')" >>"$HEALTH"
first_fail=""
warm=""
iter=0
cycles_ok=0
iter_max_s=0
# A later iteration can take longer than the longest so far: every cycled CPU
# may add up to --idle-wait seconds of idle-entry wait and 3 s of EBUSY
# offline retries (cpu_hotplug_cycle_once).
iter_margin_s=$((sel_count * (IDLE_WAIT + 3)))
# Without that margin left after --duration, the run would stop short of it.
if [ "$DURATION" -gt 0 ] && [ $((DURATION + iter_margin_s)) -ge "$TIMEOUT" ]; then
    test_result_finish FAIL "--duration $DURATION plus the $iter_margin_s s iteration margin ($sel_count CPUs x (--idle-wait $IDLE_WAIT + 3 s)) must be below --timeout $TIMEOUT, or the run stops before the duration; set --timeout (HOTPLUG_TIMEOUT) above $((DURATION + iter_margin_s)) plus one iteration or lower --duration"
fi
partial=""
short=""

while :; do
    iter=$((iter + 1))
    iter_start=$(get_monotonic_seconds)
    if [ "$DURATION" -gt 0 ]; then
        if [ "$iter" -gt 1 ]; then
            [ $((iter_start - start_s)) -lt "$DURATION" ] || break
            # Do not start an iteration that the run bound could cut short.
            if [ $((iter_start + iter_max_s + iter_margin_s)) -ge "$deadline" ]; then
                log_warn "Stopping at $((iter_start - start_s)) s of --duration $DURATION: the next iteration (longest so far $iter_max_s s plus a $iter_margin_s s margin) could reach --timeout $TIMEOUT"
                short=", stopped at $((iter_start - start_s)) s before --duration $DURATION to stay within --timeout $TIMEOUT"
                break
            fi
        fi
    else
        [ "$iter" -le "$ITERATIONS" ] || break
    fi
    mark=$(kernel_log_mark 2>/dev/null || printf '0\n')
    iter_ok=""
    for hp_cpu in $SELECTED; do
        now_s=$(get_monotonic_seconds)
        if [ "$now_s" -ge "$deadline" ]; then
            # Once --duration has passed, the run bound only ends the run.
            if [ "$DURATION" -gt 0 ] && [ $((now_s - start_s)) -ge "$DURATION" ]; then
                partial="iteration $iter reached --timeout $TIMEOUT before CPU$hp_cpu, after --duration $DURATION had passed"
                log_warn "Ending the run: $partial, the incomplete iteration is not counted"
                break
            fi
            first_fail="$iter: run deadline of $TIMEOUT s reached before CPU$hp_cpu"
            break
        fi
        # The console log is the only evidence left when the boot CPU does
        # not come back or the kernel panics bringing it online.
        [ "$hp_cpu" != 0 ] ||
            log_info "Iteration $iter: CPUs ${iter_ok:-none} passed in this iteration, $cycles_ok cycles so far, cycling the boot CPU0 now"
        base_freq=$(cpufreq_cpu_policy_state "$hp_cpu" || true)
        base_idle=$(cpuidle_cpu_state_signature "$hp_cpu" || true)
        cpu_hotplug_record_offlined_cpu "$hp_cpu"
        why=$(cpu_hotplug_cycle_once "$hp_cpu" "$WRITE_DIR")
        idle_u0=$(cpuidle_cpu_usage_total "$hp_cpu" || true)
        detail=""
        if [ -z "$why" ] && [ -n "$base_freq" ]; then
            now_freq=$(cpufreq_cpu_policy_state "$hp_cpu" || true)
            if [ -z "$now_freq" ]; then
                why="CPUFreq policy is gone after online (was: $base_freq)"
            else
                for k in policy governor min; do
                    [ "$(system_resource_field "$now_freq" "$k")" = "$(system_resource_field "$base_freq" "$k")" ] ||
                        why="CPUFreq $k changed across hotplug: before '$base_freq' after '$now_freq'"
                done
                n_max=$(system_resource_field "$now_freq" max)
                n_min=$(system_resource_field "$now_freq" min)
                if [ -z "$why" ] && { ! is_unsigned_number "$n_max" || [ "$n_max" -gt "$(system_resource_field "$base_freq" max)" ] || [ "$n_max" -lt "$n_min" ]; }; then
                    why="CPUFreq max is out of range after online: before '$base_freq' after '$now_freq'"
                fi
                case ",$(system_resource_field "$now_freq" affected)," in
                    *",$hp_cpu,"*) ;;
                    *) [ -n "$why" ] || why="CPUFreq $(system_resource_field "$now_freq" policy) does not list the restored CPU in affected_cpus ($now_freq)" ;;
                esac
                detail="$(system_resource_field "$now_freq" policy) $(system_resource_field "$now_freq" governor)"
            fi
        fi
        if [ -z "$why" ] && [ -n "$base_idle" ]; then
            now_idle=$(cpuidle_cpu_state_signature "$hp_cpu" || true)
            if [ "$now_idle" != "$base_idle" ]; then
                why="cpuidle states changed across hotplug: before '$base_idle' after '${now_idle:-none}'"
            else
                waited=0
                idle_u1=$(cpuidle_cpu_usage_total "$hp_cpu" || true)
                while [ "${idle_u1:-0}" -le "${idle_u0:-0}" ] && [ "$waited" -lt "$IDLE_WAIT" ]; do
                    sleep 1
                    waited=$((waited + 1))
                    idle_u1=$(cpuidle_cpu_usage_total "$hp_cpu" || true)
                done
                if [ "${idle_u1:-0}" -le "${idle_u0:-0}" ]; then
                    why="the restored CPU did not enter any cpuidle state within $IDLE_WAIT s (usage ${idle_u0:-NA} -> ${idle_u1:-NA})"
                else
                    detail="$detail idle+$((idle_u1 - idle_u0))"
                fi
            fi
        fi
        if [ -n "$why" ]; then
            printf '%s\t%s\tFAIL\t%s\n' "$iter" "$hp_cpu" "$why" >>"$CYCLES"
            first_fail="$iter: CPU$hp_cpu $why"
            log_file_with_label OFFLINE "$WRITE_DIR/cpu$hp_cpu-offline.log"
            break
        fi
        printf '%s\t%s\tPASS\t%s\n' "$iter" "$hp_cpu" "${detail# }" >>"$CYCLES"
        cycles_ok=$((cycles_ok + 1))
        iter_ok="${iter_ok:+$iter_ok }$hp_cpu"
    done
    if kernel_log_since "$mark" "$OUT_DIR/kernel-iter$iter.log" 2>/dev/null; then
        if cpu_hotplug_scan_kernel_faults "$OUT_DIR/kernel-iter$iter.log" "$OUT_DIR/kernel-faults-iter$iter.log" "$OUT_DIR/kernel-other-iter$iter.log"; then
            [ -n "$first_fail" ] || first_fail="$iter: kernel logged a hotplug fault: $(head -n 1 "$OUT_DIR/kernel-faults-iter$iter.log")"
            log_file_with_label_escaped HOTPLUG-FAULT "$OUT_DIR/kernel-faults-iter$iter.log"
        else
            rm -f "$OUT_DIR/kernel-faults-iter$iter.log"
        fi
        if [ -s "$OUT_DIR/kernel-other-iter$iter.log" ]; then
            log_warn "Iteration $iter: the kernel logged $(wc -l <"$OUT_DIR/kernel-other-iter$iter.log") fault lines whose stack is outside the hotplug and idle paths, not counted against hotplug: $(head -n 1 "$OUT_DIR/kernel-other-iter$iter.log")"
            log_file_with_label_escaped KERNEL-OTHER "$OUT_DIR/kernel-other-iter$iter.log" 10
        fi
    elif [ "$iter" -eq 1 ]; then
        log_warn "The kernel log is unavailable, new kernel errors are not checked"
    fi
    snap=$(system_resource_snapshot)
    printf '%s\t%s\n' "$iter" "$(printf '%s' "$snap" | tr ' ' '\t')" >>"$HEALTH"
    [ -n "$warm" ] || warm=$snap
    now_online=$(read_first_line /sys/devices/system/cpu/online)
    if [ -z "$first_fail" ] && [ "$now_online" != "$BASE_ONLINE" ]; then
        first_fail="$iter: online CPUs are '$now_online' after the iteration, expected '$BASE_ONLINE'"
    fi
    log_info "Iteration $iter: $cycles_ok cycles passed so far, $snap"
    [ -z "$first_fail" ] || break
    [ -z "$partial" ] || break
    iter_s=$(($(get_monotonic_seconds) - iter_start))
    [ "$iter_s" -le "$iter_max_s" ] || iter_max_s=$iter_s
done
iter_done=$iter
[ -n "$first_fail" ] || iter_done=$((iter - 1))
elapsed_s=$(($(get_monotonic_seconds) - start_s))

# Restore before the verdict, so it can say whether the boot CPU came back.
restore_ok=1
cpu_hotplug_cleanup_registered || restore_ok=0
# shellcheck disable=SC2086 # Split the CPU list.
boot_lost=$(cpu_hotplug_boot_cpu_lost $SELECTED || true)
if [ -n "$first_fail" ]; then
    test_result_record FAIL "First failing iteration $first_fail${boot_lost:+, $boot_lost}, see $CYCLES"
else
    test_result_record PASS "$iter_done iterations in $elapsed_s s$short, $cycles_ok offline/online cycles on CPUs $SELECTED: each CPU left and rejoined the online mask, ran a pinned task again and got its CPUFreq policy and cpuidle states back${boot_note:-}"
fi

# Resource health from the end of the first (warm-up) iteration to the end.
if [ "$iter_done" -ge 2 ] && [ -n "$warm" ]; then
    last=$(system_resource_snapshot)
    w_mem=$(system_resource_field "$warm" mem_available_kb)
    l_mem=$(system_resource_field "$last" mem_available_kb)
    w_su=$(system_resource_field "$warm" sunreclaim_kb)
    l_su=$(system_resource_field "$last" sunreclaim_kb)
    w_th=$(system_resource_field "$warm" tasks)
    l_th=$(system_resource_field "$last" tasks)
    w_fh=$(system_resource_field "$warm" file_handles)
    l_fh=$(system_resource_field "$last" file_handles)
    health_bad=""
    for v in "$w_mem" "$l_mem" "$w_su" "$l_su" "$w_th" "$l_th" "$w_fh" "$l_fh"; do
        is_unsigned_number "$v" || health_bad=" a counter is unreadable ($warm -> $last);"
    done
    if [ -z "$health_bad" ]; then
        [ $((w_mem - l_mem)) -le "$MEM_DROP_KB" ] ||
            health_bad="$health_bad MemAvailable fell by $((w_mem - l_mem)) kB;"
        [ $((l_su - w_su)) -le "$SUNRECLAIM_GROWTH_KB" ] ||
            health_bad="$health_bad SUnreclaim slab grew by $((l_su - w_su)) kB;"
        [ $((l_th - w_th)) -le "$THREAD_GROWTH" ] ||
            health_bad="$health_bad task count grew by $((l_th - w_th));"
        [ $((l_fh - w_fh)) -le "$FILE_GROWTH" ] ||
            health_bad="$health_bad allocated file handles grew by $((l_fh - w_fh));"
    fi
    if [ -n "$health_bad" ]; then
        test_result_record FAIL "Resources leaked across $iter_done hotplug iterations:$health_bad see $HEALTH"
    else
        test_result_record PASS "Resources stayed flat after the first iteration: $warm -> $last"
    fi
fi

if [ "$restore_ok" -eq 0 ]; then
    test_result_record FAIL "Not every CPU could be brought back online${boot_lost:+, $boot_lost}"
fi
final_online=$(read_first_line /sys/devices/system/cpu/online)
if [ "$final_online" != "$BASE_ONLINE" ]; then
    test_result_record FAIL "Online CPUs are '$final_online' after the run, expected '$BASE_ONLINE'"
fi

if [ "$restore_ok" -eq 0 ]; then
    # The failed restore makes shared finalization replace the verdict line,
    # keep the first failure, which names a lost boot CPU, in it instead.
    test_result_finish FAIL "$(test_result_default_message FAIL)"
fi
test_result_finish
