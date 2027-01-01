#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# Trace every remote ETM that reaches one sink together with up to
# --max-cpu-sources CPU ETMs into that sink at the same time, with CPU
# workloads running, and require data for every source ID.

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
# shellcheck disable=SC1090,SC1091
. "$TOOLS/functestlib.sh"
# shellcheck disable=SC1091
. "$TOOLS/coresight_common.sh"
# shellcheck disable=SC1091
. "$TOOLS/coresight_remote_etm.sh"

TESTNAME="CoreSight_Remote_ETM_Concurrency"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1
# shellcheck disable=SC2034 # Consumed by check_dependencies.
CHECK_DEPS_RECOVER=0

DSP_FILTER=""
BUFFER_SIZE="0x40000"
MAX_CPU="auto"
WORKLOAD="20000"
BG_WORKERS="auto"
ACTIVITY_CMD=""

usage() {
    cat <<EOF
Usage: $0 [options]

  --dsp VALUE
      Processors or device names to trace, comma separated (adsp, cdsp, modem, ...). Default every remote ETM.
  --buffer-size VALUE
      ETR buffer size while the sink is an ETR, restored afterwards (default $BUFFER_SIZE)
  --max-cpu-sources VALUE
      CPU ETMs traced together with the remote ETMs: a number, or auto for every CPU ETM on a
      schedulable CPU that reaches the remote ETMs' sink (default $MAX_CPU)
  --workload VALUE
      Shell loop iterations pinned to each CPU source (default $WORKLOAD)
  --bg-workers VALUE
      Background busy workers running during the capture: a number, 0 for none, or auto for one
      per online CPU that is not traced (default $BG_WORKERS)
  --activity-cmd VALUE
      Optional shell command run in the background while the sources trace (for example a FastRPC client)
  --help
EOF
}

while [ "$#" -gt 0 ]; do
    case "$1" in
        --dsp)
            [ "$#" -ge 2 ] || test_result_finish FAIL "--dsp needs a value"
            DSP_FILTER=$2
            shift 2
            ;;
        --buffer-size)
            [ "$#" -ge 2 ] || test_result_finish FAIL "--buffer-size needs a value"
            BUFFER_SIZE=$2
            shift 2
            ;;
        --max-cpu-sources)
            [ "$#" -ge 2 ] || test_result_finish FAIL "--max-cpu-sources needs a value"
            MAX_CPU=$2
            shift 2
            ;;
        --workload)
            [ "$#" -ge 2 ] || test_result_finish FAIL "--workload needs a value"
            WORKLOAD=$2
            shift 2
            ;;
        --bg-workers)
            [ "$#" -ge 2 ] || test_result_finish FAIL "--bg-workers needs a value"
            BG_WORKERS=$2
            shift 2
            ;;
        --activity-cmd)
            [ "$#" -ge 2 ] || test_result_finish FAIL "--activity-cmd needs a value"
            ACTIVITY_CMD=$2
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
case "$BUFFER_SIZE" in
    0x*|0X*)
        case "${BUFFER_SIZE#0[xX]}" in
            ''|*[!0-9a-fA-F]*) test_result_finish FAIL "--buffer-size must be a decimal or 0x hex byte count, got '$BUFFER_SIZE'" ;;
        esac
        ;;
    ''|*[!0-9]*) test_result_finish FAIL "--buffer-size must be a decimal or 0x hex byte count, got '$BUFFER_SIZE'" ;;
esac
case "$MAX_CPU" in
    auto) ;;
    ''|*[!0-9]*) test_result_finish FAIL "--max-cpu-sources must be auto or a number, got '$MAX_CPU'" ;;
    *) [ "$MAX_CPU" -ge 1 ] || test_result_finish FAIL "--max-cpu-sources must be at least 1, got $MAX_CPU" ;;
esac
case "$WORKLOAD" in
    ''|*[!0-9]*) test_result_finish FAIL "--workload must be a number, got '$WORKLOAD'" ;;
esac
[ "$WORKLOAD" -ge 1 ] || test_result_finish FAIL "--workload must be at least 1, got $WORKLOAD"
case "$BG_WORKERS" in
    auto) ;;
    ''|*[!0-9]*) test_result_finish FAIL "--bg-workers must be auto or a number, got '$BG_WORKERS'" ;;
esac

if ! CHECK_DEPS_NO_EXIT=1 check_dependencies awk od cat readlink wc sort; then
    test_result_finish SKIP "Image-provided utilities for remote ETM validation are unavailable (awk od cat readlink wc sort)"
fi
# Seed the wall clock before the first evidence and log line.
cre_clock_prepare
OUT_DIR=$(test_create_run_directory "$PWD/results/$TESTNAME") ||
    test_result_finish FAIL "Cannot create evidence under CWD=$PWD"
log_info "Evidence: $OUT_DIR"
ETR_RESTORE="$OUT_DIR/etr-restore.txt"
: >"$ETR_RESTORE" || test_result_finish FAIL "Cannot write $ETR_RESTORE"

# suite_cleanup
# Replaced by suites that own more state than ETR buffer sizes.
# shellcheck disable=SC2317
suite_cleanup() {
    return 0
}
# cleanup
# Restore every control this test changed.
cleanup() {
    cl_rc=0
    suite_cleanup || cl_rc=1
    coresight_etr_restore_buffers "$ETR_RESTORE" || {
        log_fail "Could not restore the ETR buffer settings recorded in $ETR_RESTORE"
        cl_rc=1
    }
    if [ "$cl_rc" -ne 0 ]; then
        printf '%s FAIL\n' "$TESTNAME" >"$RES_FILE"
    fi
    return "$cl_rc"
}
# shellcheck disable=SC2034 # Consumed by shared finalization.
TEST_RESULT_CLEANUP=cleanup
trap cleanup 0
trap 'test_result_finish FAIL "$TESTNAME interrupted, inspect $OUT_DIR"' HUP INT TERM

log_info "[env] test $TESTNAME, build requirement: debug (CoreSight remote ETM driver is a posted/downstream series)"
coresight_log_environment
LOG_MARK=$(kernel_log_mark || printf '0\n')
cre_select "$OUT_DIR" "$DSP_FILTER"

chosen=""
remotes=""
while IFS='|' read -r dev dsp sink rp; do
    reason=$(cre_target_gate "$dsp" "$rp" "$sink")
    grc=$?
    if [ "$grc" -ne 0 ]; then
        log_info "[$dev] not traceable: $reason"
        [ "$grc" -eq 4 ] || test_result_record FAIL "$dev ($dsp): $reason"
        continue
    fi
    if [ -z "$chosen" ]; then
        chosen=$sink
    fi
    if [ "$sink" = "$chosen" ]; then
        remotes="$remotes $dev"
    fi
done <"$OUT_DIR/targets.txt"
[ -n "$chosen" ] || test_result_finish_skip_unless_failed "No remote ETM with a running processor and a reachable sink"
reason=$(cre_idle_check) || test_result_finish SKIP "$reason"
cre_set_buffer "$chosen" "$BUFFER_SIZE" "$ETR_RESTORE" || test_result_finish FAIL "${chosen##*/} rejected buffer_size=$BUFFER_SIZE"

cpus=""
ncpu=0
coresight_cpu_sources "$CRE_ROOT" >"$OUT_DIR/cpu-sources.txt"
while read -r name _; do
    [ "$MAX_CPU" = auto ] || [ "$ncpu" -lt "$MAX_CPU" ] || break
    if coresight_find_sink "$CRE_ROOT/$name" /dev "" "$chosen" >/dev/null 2>&1; then
        cpus="$cpus $name"
        ncpu=$((ncpu + 1))
    fi
done <"$OUT_DIR/cpu-sources.txt"
log_info "Remote ETMs into ${chosen##*/}:$remotes, CPU ETMs reaching the same sink:${cpus:- none} ($ncpu selected, --max-cpu-sources $MAX_CPU of $(wc -l <"$OUT_DIR/cpu-sources.txt" | tr -d ' ') CPU ETM(s) on schedulable CPUs)"
[ -n "$cpus" ] || test_result_finish_skip_unless_failed "No CPU ETM on a schedulable CPU reaches ${chosen##*/}, the sink of the remote ETMs (CPU sources: $(awk '{ printf "%s ", $1 }' "$OUT_DIR/cpu-sources.txt"))"

mkdir -p "$OUT_DIR/multi" || test_result_finish FAIL "Cannot create $OUT_DIR/multi"
# Background clients that overlap the capture: busy workers on CPUs that are not
# traced and the optional processor activity command.
bg_pids=""
nproc_online=$(getconf _NPROCESSORS_ONLN 2>/dev/null || printf '1\n')
is_unsigned_number "$nproc_online" || nproc_online=1
if [ "$BG_WORKERS" = auto ]; then
    BG_WORKERS=$((nproc_online - ncpu))
    [ "$BG_WORKERS" -ge 0 ] || BG_WORKERS=0
    log_info "--bg-workers auto: $nproc_online online CPU(s) - $ncpu traced CPU(s) = $BG_WORKERS busy worker(s)"
fi
w=0
while [ "$w" -lt "$BG_WORKERS" ]; do
    # shellcheck disable=SC2016 # Expanded by the worker shell.
    sh -c 'n=0; while [ "$n" -lt "$1" ]; do n=$((n + 1)); done' sh "$((WORKLOAD * 2))" &
    bg_pids="$bg_pids $!"
    w=$((w + 1))
done
if [ -n "$ACTIVITY_CMD" ]; then
    run_with_managed_timeout 120 "$OUT_DIR" cre-activity sh -c "$ACTIVITY_CMD" >"$OUT_DIR/activity.log" 2>&1 &
    bg_pids="$bg_pids $!"
fi
log_info "Background clients overlapping the capture: $BG_WORKERS busy worker(s) on $nproc_online online CPU(s)${ACTIVITY_CMD:+, activity: $ACTIVITY_CMD}"
log_info "capture: coresight_multi_capture sinks '$chosen' sources '$remotes $cpus' workload '${WORKLOAD:-none}' -> $OUT_DIR/multi/capture.log"
coresight_multi_capture "$CRE_ROOT" /dev "$OUT_DIR/multi" "$chosen" "$remotes $cpus" "$WORKLOAD" >"$OUT_DIR/multi/capture.log" 2>&1
rc=$?
if [ -n "$bg_pids" ]; then
    # shellcheck disable=SC2086 # PID list.
    if wait_pids_bounded 120 "$OUT_DIR/bg-workers.txt" $bg_pids; then
        log_info "Background clients finished (pid status: $(tr '\n' ';' <"$OUT_DIR/bg-workers.txt"))"
    else
        test_result_record FAIL "A background client did not finish within 120 s, see $OUT_DIR/bg-workers.txt"
    fi
    wait
fi
cat "$OUT_DIR/multi/capture.log"
case "$rc" in
    0) ;;
    4) test_result_finish SKIP "A component is busy: $(cre_fail_reason "$OUT_DIR/multi" "$OUT_DIR/multi/capture.log")" ;;
    *) test_result_finish FAIL "The concurrent capture failed: $(cre_fail_reason "$OUT_DIR/multi" "$OUT_DIR/multi/capture.log")" ;;
esac
bin="$OUT_DIR/multi/${chosen##*/}.bin"
coresight_frame_decode "$bin" ids "" 4194304 >"$OUT_DIR/multi/ids.txt"
log_info "Sink ${chosen##*/} IDs (id bytes): $(tr '\n' ';' <"$OUT_DIR/multi/ids.txt"), sources (name id cpu): $(tr '\n' ';' <"$OUT_DIR/multi/sources.txt")"
known=""
for n in $cpus; do
    known="$known $(awk -v n="$n" '$1 == n { print $2 }' "$OUT_DIR/multi/sources.txt")"
done
for n in $cpus; do
    cid=$(awk -v n="$n" '$1 == n { print $2 }' "$OUT_DIR/multi/sources.txt")
    cb=$(coresight_id_bytes "$OUT_DIR/multi/ids.txt" "$cid")
    if [ "$cb" -gt 0 ]; then
        test_result_record PASS "CPU ETM $n (ID $cid) has $cb bytes in the shared capture"
    else
        test_result_record FAIL "CPU ETM $n (ID $cid) has no data in the shared capture next to the remote ETM"
    fi
done
# Remote ETMs without an exported trace ID share the IDs that belong to no
# other source: together they must leave data on at least one such ID each.
noid=""
noid_n=0
for n in $remotes; do
    rid=$(awk -v n="$n" '$1 == n { print $2 }' "$OUT_DIR/multi/sources.txt")
    if [ "$rid" != - ]; then
        known="$known $rid"
    fi
done
for n in $remotes; do
    rid=$(awk -v n="$n" '$1 == n { print $2 }' "$OUT_DIR/multi/sources.txt")
    if [ "$rid" = - ]; then
        noid="$noid $n"
        noid_n=$((noid_n + 1))
    else
        rb=$(coresight_id_bytes "$OUT_DIR/multi/ids.txt" "$rid")
        if [ "$rb" -gt 0 ]; then
            test_result_record PASS "Remote ETM $n (ID $rid) has $rb bytes in the shared capture next to $ncpu CPU ETM(s)"
        else
            test_result_record FAIL "Remote ETM $n (ID $rid) has no data in the shared capture while $ncpu CPU ETM(s) traced into ${chosen##*/}"
        fi
    fi
    [ "$(cat "$CRE_ROOT/$n/enable_source")" = 0 ] || test_result_record FAIL "$n is still enabled after the capture"
done
if [ "$noid_n" -gt 0 ]; then
    unk=$(awk -v known="$known" 'BEGIN { split(known, k, " "); for (i in k) skip[k[i]] = 1 } $1 != 0 && $2 > 0 && !($1 in skip) { ids = ids " " $1; c++; n += $2 } END { printf "%d %d%s\n", c, n, ids }' "$OUT_DIR/multi/ids.txt")
    read -r unk_ids unk_bytes unk_list <<EOF2
$unk
EOF2
    if [ "$unk_ids" -ge "$noid_n" ]; then
        test_result_record PASS "Remote ETM(s)$noid without an exported trace ID: $unk_bytes bytes on $unk_ids ID(s) that belong to no other source (${unk_list:-none}), at least one per remote ETM"
    else
        test_result_record FAIL "Remote ETM(s)$noid without an exported trace ID: only $unk_ids ID(s) that belong to no other source carry data (${unk_list:-none}, $unk_bytes bytes), fewer than the $noid_n remote ETM(s) traced"
    fi
fi
[ "$(cat "$chosen/enable_sink")" = 0 ] || test_result_record FAIL "${chosen##*/} is still enabled after the capture"
if ! cre_kernel_check "$LOG_MARK" "$OUT_DIR" "the concurrent capture"; then
    test_result_record FAIL "Kernel logged CoreSight errors during the test, see $OUT_DIR/kernel-cs-faults.log: $(head -n 1 "$OUT_DIR/kernel-cs-faults.log")"
fi
test_result_finish
