#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause

# ---------- Repo env + helpers ----------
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

# Only source once (idempotent)
# NOTE: We intentionally **do not export** any new vars. They stay local to this shell.
if [ -z "${__INIT_ENV_LOADED:-}" ]; then
    # shellcheck disable=SC1090
    . "$INIT_ENV"
    __INIT_ENV_LOADED=1
fi

# shellcheck disable=SC1090
. "$INIT_ENV"
# shellcheck disable=SC1091
. "$TOOLS/functestlib.sh"
# shellcheck disable=SC1091
. "$TOOLS/lib_pmu.sh"

TESTNAME="PMU_L3D_Cache_WB"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
EVENT_NAME="l3d_cache_wb"
SHARE_SESSIONS="${PMU_L3D_SHARE_SESSIONS:-2}"
SHARE_SECONDS="${PMU_L3D_SHARE_SECONDS:-3}"
BG_PIDS=""

# usage
# Describe supported options. No side effects.
usage() {
    echo "Usage: $0 [--sessions N] [--share-seconds N] [--timeout SECONDS]"
    echo "  --sessions N      Concurrent perf sessions sharing the event (default $SHARE_SESSIONS, min 2)"
    echo "  --share-seconds N Seconds each shared session streams memory (default $SHARE_SECONDS, min 2)"
    echo "  --timeout SECONDS Per perf invocation timeout (default $PMU_PERF_TIMEOUT)"
}

# parse_args <arguments...>
# Validate options before running perf. Return nonzero on invalid input.
parse_args() {
    while [ "$#" -gt 0 ]; do
        case "$1" in
            --help|-h)
                usage
                exit 0
                ;;
            --sessions)
                [ "$#" -ge 2 ] || return 1
                SHARE_SESSIONS="$2"
                shift 2
                ;;
            --share-seconds)
                [ "$#" -ge 2 ] || return 1
                SHARE_SECONDS="$2"
                shift 2
                ;;
            --timeout)
                [ "$#" -ge 2 ] || return 1
                PMU_PERF_TIMEOUT="$2"
                shift 2
                ;;
            *)
                return 1
                ;;
        esac
    done
    is_unsigned_number "$SHARE_SESSIONS" && [ "$SHARE_SESSIONS" -ge 2 ] || return 1
    is_unsigned_number "$SHARE_SECONDS" && [ "$SHARE_SECONDS" -ge 2 ] || return 1
    is_unsigned_number "$PMU_PERF_TIMEOUT" && [ "$PMU_PERF_TIMEOUT" -gt 0 ]
}

# cleanup
# Stop every background perf session owned by this run. Each session subshell
# owns a managed timeout and cancels its whole command (taskset, perf and the
# workload) on TERM, so signal the session subshells and wait, bounded, for
# that teardown before the result is published.
cleanup() {
    for cl_pid in $BG_PIDS; do
        kill -s TERM "$cl_pid" 2>/dev/null || true
    done
    cl_waited=0
    while [ "$cl_waited" -lt 15 ]; do
        cl_alive=0
        for cl_pid in $BG_PIDS; do
            if kill -0 "$cl_pid" 2>/dev/null; then
                cl_alive=1
            fi
        done
        [ "$cl_alive" -eq 1 ] || break
        sleep 1
        cl_waited=$((cl_waited + 1))
    done
    for cl_pid in $BG_PIDS; do
        if kill -0 "$cl_pid" 2>/dev/null; then
            log_warn "Shared perf session $cl_pid did not stop after TERM, killing it"
            kill -s KILL "$cl_pid" 2>/dev/null || true
        else
            wait "$cl_pid" 2>/dev/null || true
        fi
    done
    BG_PIDS=""
    return 0
}

# run_shared_session <id> <pmu> <cpu> <gate-dir>
# One gated perf session: announce readiness, wait for the release file, then
# stream memory for SHARE_SECONDS while counting the shared event. Start and end
# times are recorded so the caller can prove that the sessions overlapped.
# Call it as a background job so it runs in its own subshell. The command is owned by run_with_managed_timeout
# (in its own session when setsid exists) and the subshell cancels it with
# managed_timeout_cancel_bounded when it is interrupted or terminated, so no
# nested timeout, perf or workload process outlives the session.
run_shared_session() {
    rss_id="$1"
    rss_dev="$2"
    rss_cpu="$3"
    rss_dir="$4"
    trap 'managed_timeout_cancel_bounded 2 >/dev/null 2>&1 || true; exit 143' HUP INT TERM
    # shellcheck disable=SC2016 # Script is intentionally expanded by the child shell.
    set -- sh -c ': >"$1/ready_$2"; while [ ! -e "$1/go" ]; do sleep 0.1 2>/dev/null || sleep 1; done; date +%s >"$1/start_$2"; end=$(( $(date +%s) + $3 )); while [ "$(date +%s)" -lt "$end" ]; do dd if=/dev/zero of=/dev/null bs="$4" count=4 >/dev/null 2>&1; done; date +%s >"$1/end_$2"' sh "$rss_dir" "$rss_id" "$SHARE_SECONDS" "$PMU_MEM_BS"
    if [ -n "$rss_cpu" ]; then
        set -- taskset -c "$rss_cpu" "$@"
    fi
    if command -v setsid >/dev/null 2>&1; then
        # shellcheck disable=SC2034 # Read by run_with_managed_timeout.
        MANAGED_TIMEOUT_USE_SESSION=1
    fi
    run_with_managed_timeout "$PMU_PERF_TIMEOUT" "$rss_dir" "l3d-session-$rss_id" \
        perf stat -x, -e "$rss_dev/$EVENT_NAME/" -- "$@" >"$rss_dir/share_session_$rss_id.csv" 2>&1
}

test_result_init "$TESTNAME" "$RES_FILE" || exit 1
parse_args "$@" || test_result_finish FAIL "Invalid PMU L3D cache WB options"
# shellcheck disable=SC2034 # Consumed by shared finalization.
TEST_RESULT_CLEANUP=cleanup
trap 'test_result_finish FAIL "PMU L3D cache WB validation interrupted"' HUP INT TERM

pmu_check_prereqs
prereq_rc=$?
case "$prereq_rc" in
    0) ;;
    1) test_result_finish FAIL "$PMU_FAIL_REASON" ;;
    *) test_result_finish SKIP "$PMU_SKIP_REASON" ;;
esac

# The L3D events are optional in the Arm PMU architecture. Select the PMU
# instances that expose l3d_cache_wb and skip when none does.
l3d_devices=""
l3d_count=0
for dev in $(pmu_list_devices); do
    if [ -r "$PMU_SYSFS_ROOT/$dev/events/$EVENT_NAME" ]; then
        l3d_devices="$l3d_devices $dev"
        l3d_count=$((l3d_count + 1))
    fi
done
[ -n "$l3d_devices" ] || test_result_finish SKIP "No Arm PMUv3 CPU PMU exposes the $EVENT_NAME event"

OUT_DIR=$(test_create_run_directory "$PWD/results/$TESTNAME") || test_result_finish FAIL "Cannot create evidence directory"

# 1. Event encoding: L3D_CACHE_WB is architected as event number 0x2c.
for dev in $l3d_devices; do
    encoding="$(read_first_line "$PMU_SYSFS_ROOT/$dev/events/$EVENT_NAME")"
    if printf '%s\n' "$encoding" | grep -qiE '^event=0x0*2c$'; then
        test_result_record PASS "$dev/$EVENT_NAME encoding is $encoding (L3D_CACHE_WB 0x2c)"
    else
        test_result_record FAIL "$dev/$EVENT_NAME encoding '$encoding' is not event=0x2c"
    fi
done

# 2. Count the event on every PMU instance that exposes it. A write-streaming
# workload larger than the caches must force dirty lines out to L3.
for dev in $l3d_devices; do
    cpu="$(pmu_schedulable_cpu_of_device "$dev")"
    cpu_rc=$?
    if [ "$cpu_rc" -eq 2 ]; then
        if [ "$l3d_count" -gt 1 ]; then
            test_result_record SKIP "$dev cannot be pinned, taskset is missing"
            continue
        fi
        cpu=""
    elif [ "$cpu_rc" -ne 0 ]; then
        test_result_record SKIP "$dev has no schedulable online CPU to run on"
        continue
    fi
    out="$OUT_DIR/${dev}_$EVENT_NAME.csv"
    pmu_measure "$dev/$EVENT_NAME/" "$out" mem "$cpu"
    rc=$?
    case "$rc" in
        0)
            if [ "$PMU_COUNT" -gt 0 ]; then
                test_result_record PASS "$dev/$EVENT_NAME/ on CPU$cpu counted $PMU_COUNT write-backs"
            else
                pmu_replay_output "$out"
                test_result_record FAIL "$dev/$EVENT_NAME/ on CPU$cpu counted zero under a cache-thrashing workload"
            fi
            ;;
        2|3)
            pmu_replay_output "$out"
            test_result_record FAIL "$dev/$EVENT_NAME/ is exposed in sysfs but cannot be counted, see $out"
            ;;
        *)
            pmu_replay_output "$out"
            test_result_record FAIL "$dev/$EVENT_NAME/ perf stat failed, see $out"
            ;;
    esac
done

# 3. Event sharing: several perf sessions count the same event at the same
# time on the same PMU. Sessions start together behind a release gate, run for
# SHARE_SECONDS each, and their recorded start/end times must overlap, so the
# result cannot pass when one session finished before another began.
share_dev="$(printf '%s\n' "$l3d_devices" | awk '{ print $1 }')"
share_cpu="$(pmu_schedulable_cpu_of_device "$share_dev")"
share_rc=$?
if [ "$share_rc" -eq 0 ]; then
    gate_dir="$OUT_DIR/share_gate"
    mkdir -p "$gate_dir"
    n=1
    while [ "$n" -le "$SHARE_SESSIONS" ]; do
        run_shared_session "$n" "$share_dev" "$share_cpu" "$gate_dir" &
        BG_PIDS="$BG_PIDS $!"
        n=$((n + 1))
    done

    # Release every session only once all of them are running and waiting.
    waited=0
    ready=0
    while [ "$waited" -lt 30 ]; do
        ready=$(find "$gate_dir" -name 'ready_*' 2>/dev/null | wc -l)
        [ "$ready" -ge "$SHARE_SESSIONS" ] && break
        sleep 1
        waited=$((waited + 1))
    done
    if [ "$ready" -ge "$SHARE_SESSIONS" ]; then
        : >"$gate_dir/go"
    else
        : >"$gate_dir/go"
        test_result_record FAIL "Only $ready of $SHARE_SESSIONS shared sessions became ready, see $OUT_DIR/share_session_*.csv"
    fi
    for pid in $BG_PIDS; do
        wait "$pid" 2>/dev/null
    done
    BG_PIDS=""

    n=1
    shared_ok=1
    while [ "$n" -le "$SHARE_SESSIONS" ]; do
        session_out="$gate_dir/share_session_$n.csv"
        value="$(pmu_parse_count "$session_out")"
        case "$value" in
            ''|*[!0-9]*)
                pmu_replay_output "$session_out"
                test_result_record FAIL "Shared session $n of $share_dev/$EVENT_NAME/ did not count ('${value:-none}'), see $session_out"
                shared_ok=0
                ;;
            *)
                if [ "$value" -gt 0 ]; then
                    log_info "Shared session $n counted $value"
                else
                    pmu_replay_output "$session_out"
                    test_result_record FAIL "Shared session $n of $share_dev/$EVENT_NAME/ counted zero"
                    shared_ok=0
                fi
                ;;
        esac
        n=$((n + 1))
    done

    # Prove overlap: the latest start must precede the earliest end.
    max_start="$(cat "$gate_dir"/start_* 2>/dev/null | sort -n | tail -n 1)"
    min_end="$(cat "$gate_dir"/end_* 2>/dev/null | sort -n | head -n 1)"
    start_files=$(find "$gate_dir" -name 'start_*' 2>/dev/null | wc -l)
    end_files=$(find "$gate_dir" -name 'end_*' 2>/dev/null | wc -l)
    if [ "$start_files" -ne "$SHARE_SESSIONS" ] || [ "$end_files" -ne "$SHARE_SESSIONS" ]; then
        test_result_record FAIL "Shared sessions did not all run to completion (started $start_files, finished $end_files of $SHARE_SESSIONS)"
        shared_ok=0
    elif [ "$max_start" -lt "$min_end" ]; then
        log_info "Shared sessions overlapped: latest start $max_start, earliest end $min_end"
    else
        test_result_record FAIL "Shared sessions did not overlap (latest start $max_start, earliest end $min_end)"
        shared_ok=0
    fi
    if [ "$shared_ok" -eq 1 ]; then
        test_result_record PASS "$SHARE_SESSIONS overlapping perf sessions shared $share_dev/$EVENT_NAME/ on CPU$share_cpu"
    fi
elif [ "$share_rc" -eq 2 ]; then
    # Without taskset the sessions could count on different CPUs, which would
    # not prove same-CPU sharing, so say so explicitly instead of passing.
    test_result_record SKIP "Event sharing not checked, taskset is missing so the sessions cannot be kept on one CPU of $share_dev"
else
    test_result_record SKIP "Event sharing not checked, $share_dev has no schedulable online CPU"
fi

# 4. The same event grouped with cycles must schedule on one counter group.
# Unlike sharing this does not need a common CPU, so it runs unpinned when
# taskset is missing.
if [ "$share_rc" -eq 0 ] || [ "$share_rc" -eq 2 ]; then
    group_cpu="$share_cpu"
    group_out="$OUT_DIR/group_cycles_$EVENT_NAME.csv"
    pmu_measure "{cycles,$share_dev/$EVENT_NAME/}" "$group_out" mem "$group_cpu"
    group_rc=$?
    group_count="$(awk -F, '/^#/ {next} $1 ~ /^[0-9]+$/ && $1 > 0 { n++ } END { print n+0 }' "$group_out" 2>/dev/null)"
    if [ "$group_rc" -eq 0 ] && [ "$group_count" -ge 2 ]; then
        test_result_record PASS "{cycles,$share_dev/$EVENT_NAME/} scheduled together as one group"
    else
        pmu_replay_output "$group_out"
        test_result_record FAIL "Group {cycles,$share_dev/$EVENT_NAME/} was not counted, see $group_out"
    fi
else
    test_result_record SKIP "Group check not run, $share_dev has no schedulable online CPU"
fi

test_result_finish
