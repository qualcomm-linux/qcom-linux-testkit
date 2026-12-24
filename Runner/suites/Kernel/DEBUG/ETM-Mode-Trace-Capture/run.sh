#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# Capture CPU trace into a reachable sink with each etm4x mode feature set on
# its own (cycle-accurate, timestamp, context ID, return stack, branch
# broadcast, VMID): every capture must carry the source trace ID. With
# --exclude-both 1, exclude-kernel and exclude-user both set the capture must hold less trace
# than the unrestricted baseline. mode is restored afterwards. Debug build
# validation.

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

TESTNAME="ETM-Mode-Trace-Capture"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1
# shellcheck disable=SC2034 # Consumed by check_dependencies.
CHECK_DEPS_RECOVER=0
CS_ROOT="/sys/bus/coresight/devices"
SOURCE=""
EXCLUDE_BOTH=0
DEV_ROOT="/dev"
CUR_DEV=""
CUR_MODE=""
# name:mode-bit (coresight-etm4x.h ETM_MODE_*, coresight-priv.h EXCL_*)
FEATURES="branch-broadcast:0x10 cycle-accurate:0x20 context-id:0x40 vmid:0x80 timestamp:0x800 return-stack:0x1000"
EXCL_BOTH=$((0x40000000 | 0x80000000))

usage() {
    cat <<EOF2
Usage: $0 [--source etmN|eteN] [--root DIR] [--dev-root DIR] [--exclude-both 0|1] [--help]

  --source    CPU trace source to capture from, default: first with a reachable sink
  --root      CoreSight devices directory, default $CS_ROOT
  --dev-root  directory with the sink character devices, default $DEV_ROOT
  --exclude-both  1 also runs the exclude-kernel plus exclude-user capture; the
              driver logs WARN_ON_ONCE in etm4_config_trace_mode for that
              combination, so the default is 0
EOF2
}

while [ "$#" -gt 0 ]; do
    case "$1" in
        --source)
            [ "$#" -ge 2 ] || test_result_finish FAIL "--source needs a value"
            SOURCE=$2
            shift 2
            ;;
        --root)
            [ "$#" -ge 2 ] || test_result_finish FAIL "--root needs a value"
            CS_ROOT=$2
            shift 2
            ;;
        --dev-root)
            [ "$#" -ge 2 ] || test_result_finish FAIL "--dev-root needs a value"
            DEV_ROOT=$2
            shift 2
            ;;
        --exclude-both)
            [ "$#" -ge 2 ] || test_result_finish FAIL "--exclude-both needs 0 or 1"
            EXCLUDE_BOTH=$2
            case "$EXCLUDE_BOTH" in 0|1) ;; *) test_result_finish FAIL "--exclude-both must be 0 or 1, got '$EXCLUDE_BOTH'" ;; esac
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
case "$SOURCE" in
    ''|etm[0-9]*|ete[0-9]*) ;;
    *) test_result_finish FAIL "--source must name a CPU trace source such as etm0, got '$SOURCE'" ;;
esac

if ! CHECK_DEPS_NO_EXIT=1 check_dependencies awk od cat readlink taskset wc sort; then
    test_result_finish SKIP "Image-provided utilities are unavailable (awk od cat readlink taskset wc sort)"
fi
OUT_DIR=$(test_create_run_directory "$PWD/results/$TESTNAME") ||
    test_result_finish FAIL "Cannot create evidence under CWD=$PWD"
log_info "Evidence: $OUT_DIR, root: $CS_ROOT, source: ${SOURCE:-first reachable}"

wr() {
    ( printf '%s\n' "$2" >"$1" ) 2>/dev/null
}

restore_current() {
    [ -n "$CUR_DEV" ] || return 0
    if [ -n "$CUR_MODE" ]; then
        wr "$CUR_DEV/mode" "$CUR_MODE" || log_warn "restore mode=$CUR_MODE on ${CUR_DEV##*/} failed"
        log_info "${CUR_DEV##*/} mode restored to $CUR_MODE, now $(cat "$CUR_DEV/mode" 2>/dev/null)"
    fi
    CUR_DEV=""
    CUR_MODE=""
}
trap 'restore_current; test_result_finish FAIL "ETM mode capture interrupted, mode restored, see $OUT_DIR"' HUP INT TERM

if [ ! -d "$CS_ROOT" ]; then
    if [ "$CS_ROOT" = /sys/bus/coresight/devices ]; then
        reason=$(coresight_bus_absent_reason)
        case $? in
            1) test_result_finish FAIL "$reason" ;;
            *) test_result_finish SKIP "$reason" ;;
        esac
    fi
    test_result_finish SKIP "No CoreSight device directory at $CS_ROOT"
fi
LOG_MARK=$(kernel_log_mark || printf '0\n')

coresight_cpu_sources "$CS_ROOT" >"$OUT_DIR/cpu-sources.txt"
[ -s "$OUT_DIR/cpu-sources.txt" ] ||
    test_result_finish SKIP "No CPU trace source (etm/ete with enable_source and cpu) on a schedulable CPU under $CS_ROOT"
if [ -n "$SOURCE" ]; then
    awk -v s="$SOURCE" '$1 == s' "$OUT_DIR/cpu-sources.txt" >"$OUT_DIR/sel.txt"
    [ -s "$OUT_DIR/sel.txt" ] ||
        test_result_finish FAIL "--source $SOURCE is not a registered CPU trace source: $(awk '{printf "%s ", $1}' "$OUT_DIR/cpu-sources.txt")"
    mv "$OUT_DIR/sel.txt" "$OUT_DIR/cpu-sources.txt"
fi
CANDIDATES=$(awk '{printf "%s ", $1}' "$OUT_DIR/cpu-sources.txt")
log_info "Candidate sources: $CANDIDATES"

# capture_mode <label> <mode-value> <only-source>
# Set mode, capture, print "<status> <stream-bytes>" in $OUT_DIR/<label>.result
# and return 0 captured, 4 skip, 1 failure.
capture_mode() {
    cm_dir="$OUT_DIR/$1"
    mkdir -p "$cm_dir"
    if [ -n "$CUR_DEV" ]; then
        wr "$CUR_DEV/mode" "$(printf '%x' "$2")" ||
            { log_fail "mode $(printf '0x%x' "$2") ($1) rejected on ${CUR_DEV##*/}"; return 1; }
        log_info "$1: mode written $(printf '0x%x' "$2"), read back $(cat "$CUR_DEV/mode" 2>/dev/null)"
    fi
    # shellcheck disable=SC2086 # Space-separated device names.
    coresight_capture "$CS_ROOT" "$DEV_ROOT" "$cm_dir" "$3" >"$cm_dir/capture.log" 2>&1
    cm_rc=$?
    cat "$cm_dir/capture.log"
    [ "$cm_rc" -eq 0 ] || return "$cm_rc"
    cm_id=$(cat "$cm_dir/traceid.txt" 2>/dev/null || true)
    [ -n "$cm_id" ] || { echo "no trace ID reported through mgmt/trctraceid" >"$cm_dir/why.txt"; return 1; }
    coresight_frame_id_bytes "$cm_dir/trace.bin" >"$cm_dir/trace-ids.txt"
    coresight_frame_stream "$cm_dir/trace.bin" "$((cm_id))" >"$cm_dir/stream.txt"
    CM_BYTES=$(wc -l <"$cm_dir/stream.txt" | tr -d ' ')
    log_info "$1: trace ID $cm_id, IDs in capture: $(tr '\n' ';' <"$cm_dir/trace-ids.txt"), $CM_BYTES bytes for the ID, raw $(wc -c <"$cm_dir/trace.bin" | tr -d ' ') bytes"
    return 0
}

# Baseline picks the route; later captures stay on the same source.
capture_mode baseline 0 "$CANDIDATES" >"$OUT_DIR/baseline.out" 2>&1
base_rc=$?
cat "$OUT_DIR/baseline.out"
case "$base_rc" in
    0) ;;
    4) test_result_finish SKIP "No CPU trace could be captured: $(tail -n 1 "$OUT_DIR/baseline/capture.log"), see $OUT_DIR/baseline/capture.log" ;;
    *) test_result_finish FAIL "Baseline capture failed, see $OUT_DIR/baseline/capture.log" ;;
esac
SRC_NAME=$(cut -d'|' -f1 "$OUT_DIR/baseline/route.txt")
SRC_NAME=${SRC_NAME##*/}
log_info "Capture source: $SRC_NAME"
CUR_DEV="$CS_ROOT/$SRC_NAME"
for need in mode enable_source; do
    [ -e "$CUR_DEV/$need" ] || {
        test_result_record FAIL "$SRC_NAME: sysfs attribute $need is missing"
        CUR_DEV=""
        test_result_finish
    }
done
CUR_MODE=$(cat "$CUR_DEV/mode" 2>/dev/null)
BASE_MODE=$(( CUR_MODE ))
log_info "$SRC_NAME saved mode $CUR_MODE"
BASE_BYTES=$CM_BYTES
printf 'baseline mode=%s bytes=%s\n' "$CUR_MODE" "$BASE_BYTES" | tee -a "$OUT_DIR/summary.txt"
if [ "$BASE_BYTES" -gt 0 ]; then
    test_result_record PASS "$SRC_NAME: baseline mode $CUR_MODE captured $BASE_BYTES bytes for its trace ID"
else
    test_result_record FAIL "$SRC_NAME: baseline mode $CUR_MODE produced an empty stream for its trace ID, see $OUT_DIR/baseline/trace.bin"
fi

for f in $FEATURES; do
    label=${f%%:*}
    bit=$(( ${f#*:} ))
    mval=$(( BASE_MODE | bit ))
    capture_mode "$label" "$mval" "$SRC_NAME" >"$OUT_DIR/$label.out" 2>&1
    rc=$?
    cat "$OUT_DIR/$label.out"
    case "$rc" in
        0)
            printf '%s mode=0x%x bytes=%s\n' "$label" "$mval" "$CM_BYTES" | tee -a "$OUT_DIR/summary.txt"
            if [ "$CM_BYTES" -gt 0 ]; then
                test_result_record PASS "$SRC_NAME: $label mode 0x$(printf '%x' "$mval") captured $CM_BYTES bytes for its trace ID"
            else
                test_result_record FAIL "$SRC_NAME: $label mode 0x$(printf '%x' "$mval") produced an empty stream for its trace ID, see $OUT_DIR/$label/trace.bin"
            fi
            ;;
        4) test_result_record SKIP "$SRC_NAME: $label capture not run: $(tail -n 1 "$OUT_DIR/$label/capture.log")" ;;
        *) test_result_record FAIL "$SRC_NAME: $label capture failed, see $OUT_DIR/$label/capture.log" ;;
    esac
done

# exclude-kernel and exclude-user together: the workload and everything else
# is filtered out (etm4_config_trace_mode sets the exception-level exclusion).
# One capture varies with the workload and can saturate the sink, so compare
# the median of SAMPLES baseline captures with the median of SAMPLES
# exclude-both captures, and print the raw sizes next to them.
if [ "$EXCLUDE_BOTH" -eq 1 ]; then
    SAMPLES=3
    median3() {
        printf '%s\n' "$@" | sort -n | sed -n 2p
    }
    BASE_LIST="$BASE_BYTES"
    BASE_RAW="$(wc -c <"$OUT_DIR/baseline/trace.bin" | tr -d ' ')"
    EXCL_LIST=""
    EXCL_RAW=""
    EXCL_FAIL=""
    EXCL_SKIP=""
    i=1
    while [ "$i" -le "$SAMPLES" ]; do
        if [ "$i" -gt 1 ]; then
            capture_mode "baseline-$i" "$BASE_MODE" "$SRC_NAME" >"$OUT_DIR/baseline-$i.out" 2>&1
            rc=$?
            cat "$OUT_DIR/baseline-$i.out"
            if [ "$rc" -eq 0 ]; then
                BASE_LIST="$BASE_LIST $CM_BYTES"
                BASE_RAW="$BASE_RAW $(wc -c <"$OUT_DIR/baseline-$i/trace.bin" | tr -d ' ')"
            else
                EXCL_FAIL="baseline sample $i failed (rc $rc), see $OUT_DIR/baseline-$i/capture.log"
                break
            fi
        fi
        capture_mode "exclude-both-$i" "$(( BASE_MODE | EXCL_BOTH ))" "$SRC_NAME" >"$OUT_DIR/exclude-both-$i.out" 2>&1
        rc=$?
        cat "$OUT_DIR/exclude-both-$i.out"
        case "$rc" in
            0)
                EXCL_LIST="$EXCL_LIST $CM_BYTES"
                EXCL_RAW="$EXCL_RAW $(wc -c <"$OUT_DIR/exclude-both-$i/trace.bin" | tr -d ' ')"
                ;;
            4) EXCL_SKIP="exclude-both capture $i not run: $(tail -n 1 "$OUT_DIR/exclude-both-$i/capture.log")"; break ;;
            *) EXCL_FAIL="exclude-both capture $i failed, see $OUT_DIR/exclude-both-$i/capture.log"; break ;;
        esac
        i=$((i + 1))
    done
    if [ -n "$EXCL_FAIL" ]; then
        test_result_record FAIL "$SRC_NAME: $EXCL_FAIL"
    elif [ -n "$EXCL_SKIP" ]; then
        test_result_record SKIP "$SRC_NAME: $EXCL_SKIP"
    else
        # shellcheck disable=SC2086 # Space-separated sample lists.
        base_med=$(median3 $BASE_LIST)
        # shellcheck disable=SC2086
        excl_med=$(median3 $EXCL_LIST)
        printf 'exclude-both stream bytes=[%s] median=%s; baseline stream bytes=[%s] median=%s; raw trace.bin bytes baseline=[%s] exclude=[%s]\n' \
            "$EXCL_LIST" "$excl_med" "$BASE_LIST" "$base_med" "$BASE_RAW" "$EXCL_RAW" | tee -a "$OUT_DIR/summary.txt"
        if [ "$base_med" -gt 0 ] && [ "$excl_med" -lt "$base_med" ]; then
            test_result_record PASS "$SRC_NAME: exclude-kernel+exclude-user median $excl_med bytes, less than the $base_med byte baseline median over $SAMPLES captures"
        else
            test_result_record FAIL "$SRC_NAME: exclude-kernel+exclude-user median $excl_med bytes (samples $EXCL_LIST), expected fewer than the baseline median $base_med (samples $BASE_LIST, raw sizes baseline $BASE_RAW exclude $EXCL_RAW), see $OUT_DIR/exclude-both-1/stream.txt"
        fi
    fi
else
    log_info "exclude-both capture not run: pass --exclude-both 1 (etm4_config_trace_mode raises WARN_ON_ONCE for that mode)"
fi
restore_current

if kernel_log_since "$LOG_MARK" "$OUT_DIR/kernel-during-test.log"; then
    if coresight_kernel_faults "$OUT_DIR/kernel-during-test.log" "$OUT_DIR/kernel-faults.log" "$OUT_DIR/kernel-known-issues.log"; then
        test_result_record FAIL "Kernel logged CoreSight errors during the test: $(head -n 1 "$OUT_DIR/kernel-faults.log")"
        log_file_with_label "kernel-fault" "$OUT_DIR/kernel-faults.log" 40
    fi
else
    log_warn "Kernel log is unavailable, driver messages were not checked"
fi

test_result_finish
