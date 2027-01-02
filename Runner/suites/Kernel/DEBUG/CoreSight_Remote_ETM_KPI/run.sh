#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# Measure remote ETM enable and disable write latency (the QMI round trip to
# the processor) and the remote trace volume per traced window. Reports the
# median, minimum and maximum of each metric per remote ETM.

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

TESTNAME="CoreSight_Remote_ETM_KPI"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1
# shellcheck disable=SC2034 # Consumed by check_dependencies.
CHECK_DEPS_RECOVER=0

DSP_FILTER=""
ACTIVITY_CMD=""
BUFFER_SIZE="0x40000"
CAPTURE_SECS="3"
SAMPLES="5"
WARMUP="1"
MIN_KBPS="0"
MAX_ENABLE_MS="0"

usage() {
    cat <<EOF
Usage: $0 [options]

  --dsp VALUE
      Processors or device names to trace, comma separated (adsp, cdsp, modem, ...). Default every remote ETM.
  --activity-cmd VALUE
      Optional shell command that loads the processor during the window (for example a FastRPC client). Default: the processor runs its own workload.
  --buffer-size VALUE
      ETR buffer size while the sink is an ETR, restored afterwards (default $BUFFER_SIZE)
  --seconds VALUE
      Traced window per sample (default $CAPTURE_SECS)
  --samples VALUE
      Measured captures per remote ETM (default $SAMPLES)
  --warmup VALUE
      Captures discarded first (default $WARMUP)
  --min-kbps VALUE
      Optional goal: FAIL below this median remote trace rate (KiB/s), 0 disables (default $MIN_KBPS)
  --max-enable-ms VALUE
      Optional goal: FAIL above this median enable_source write latency (ms), 0 disables (default $MAX_ENABLE_MS)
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
        --activity-cmd)
            [ "$#" -ge 2 ] || test_result_finish FAIL "--activity-cmd needs a value"
            ACTIVITY_CMD=$2
            shift 2
            ;;
        --buffer-size)
            [ "$#" -ge 2 ] || test_result_finish FAIL "--buffer-size needs a value"
            BUFFER_SIZE=$2
            shift 2
            ;;
        --seconds)
            [ "$#" -ge 2 ] || test_result_finish FAIL "--seconds needs a value"
            CAPTURE_SECS=$2
            shift 2
            ;;
        --samples)
            [ "$#" -ge 2 ] || test_result_finish FAIL "--samples needs a value"
            SAMPLES=$2
            shift 2
            ;;
        --warmup)
            [ "$#" -ge 2 ] || test_result_finish FAIL "--warmup needs a value"
            WARMUP=$2
            shift 2
            ;;
        --min-kbps)
            [ "$#" -ge 2 ] || test_result_finish FAIL "--min-kbps needs a value"
            MIN_KBPS=$2
            shift 2
            ;;
        --max-enable-ms)
            [ "$#" -ge 2 ] || test_result_finish FAIL "--max-enable-ms needs a value"
            MAX_ENABLE_MS=$2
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
case "$CAPTURE_SECS" in
    ''|*[!0-9]*) test_result_finish FAIL "--seconds must be a number, got '$CAPTURE_SECS'" ;;
esac
[ "$CAPTURE_SECS" -ge 1 ] || test_result_finish FAIL "--seconds must be at least 1, got $CAPTURE_SECS"
case "$SAMPLES" in
    ''|*[!0-9]*) test_result_finish FAIL "--samples must be a number, got '$SAMPLES'" ;;
esac
[ "$SAMPLES" -ge 1 ] || test_result_finish FAIL "--samples must be at least 1, got $SAMPLES"
case "$WARMUP" in
    ''|*[!0-9]*) test_result_finish FAIL "--warmup must be a number, got '$WARMUP'" ;;
esac
[ "$WARMUP" -ge 0 ] || test_result_finish FAIL "--warmup must be at least 0, got $WARMUP"
case "$MIN_KBPS" in
    ''|*[!0-9]*) test_result_finish FAIL "--min-kbps must be a number, got '$MIN_KBPS'" ;;
esac
[ "$MIN_KBPS" -ge 0 ] || test_result_finish FAIL "--min-kbps must be at least 0, got $MIN_KBPS"
case "$MAX_ENABLE_MS" in
    ''|*[!0-9]*) test_result_finish FAIL "--max-enable-ms must be a number, got '$MAX_ENABLE_MS'" ;;
esac
[ "$MAX_ENABLE_MS" -ge 0 ] || test_result_finish FAIL "--max-enable-ms must be at least 0, got $MAX_ENABLE_MS"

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
# Another owner's session is checked before any sink setting is changed.
reason=$(cre_idle_check) || test_result_finish SKIP "$reason"

KPI="$OUT_DIR/kpi.tsv"
printf 'metric\tunit\tsamples\tmedian\tmin\tmax\n' >"$KPI"

# kpi_row <metric> <unit> <values-file>
# Append the sample count, median, minimum and maximum of a values file.
kpi_row() {
    if kr_stats=$(numeric_min_median_max "$3"); then
        # shellcheck disable=SC2086 # Four numeric words.
        set -- "$1" "$2" $kr_stats
        printf '%s\t%s\t%s\t%s\t%s\t%s\n' "$1" "$2" "$3" "$5" "$4" "$6" >>"$KPI"
    fi
}
# kpi_median <metric>
# Print the median column of one kpi.tsv row.
kpi_median() {
    awk -F '\t' -v m="$1" '$1 == m { print $4 }' "$KPI"
}

measured=0
while IFS='|' read -r dev dsp sink rp; do
    reason=$(cre_target_gate "$dsp" "$rp" "$sink")
    grc=$?
    case "$grc" in
        0) ;;
        4) test_result_record SKIP "$dev ($dsp): $reason"; continue ;;
        *) test_result_record FAIL "$dev ($dsp): $reason"; continue ;;
    esac
    cre_set_buffer "$sink" "$BUFFER_SIZE" "$ETR_RESTORE" || { test_result_record FAIL "${sink##*/} rejected buffer_size=$BUFFER_SIZE"; continue; }
    capacity=$(coresight_sink_capacity "$sink") || capacity=0
    : >"$OUT_DIR/$dev-kbps.txt"
    : >"$OUT_DIR/$dev-bytes.txt"
    : >"$OUT_DIR/$dev-enable-ms.txt"
    : >"$OUT_DIR/$dev-disable-ms.txt"
    total=$((WARMUP + SAMPLES))
    n=0
    voided=0
    ok=1
    full=0
    log_info "[$dev] processor=$dsp sink=${sink##*/} capacity=$capacity bytes, ${WARMUP} warm-up + ${SAMPLES} samples of ${CAPTURE_SECS}s, build: debug"
    while [ "$n" -lt "$total" ]; do
        n=$((n + 1))
        d="$OUT_DIR/$dev-$n"
        mkdir -p "$d" || test_result_finish FAIL "Cannot create $d"
        log_info "capture: $dev -> ${sink##*/} for ${CAPTURE_SECS}s, activity '${ACTIVITY_CMD:-none}' (sample $n)"
        cre_capture "$dev" "$sink" "$d" "$CAPTURE_SECS" "$ACTIVITY_CMD" >"$d/capture.log" 2>&1
        rc=$?
        case "$rc" in
            0) ;;
            4)
                cat "$d/capture.log"
                test_result_record SKIP "$dev sample $n: $(cre_fail_reason "$d" "$d/capture.log")"
                ok=0
                break
                ;;
            *)
                cat "$d/capture.log"
                test_result_record FAIL "$dev sample $n failed: $(cre_fail_reason "$d" "$d/capture.log")"
                ok=0
                break
                ;;
        esac
        rb=$(cat "$d/remote-bytes.txt")
        if [ "$rb" -le 0 ]; then
            cat "$d/capture.log"
            test_result_record FAIL "$dev sample $n holds no remote trace data, the measurement is invalid"
            ok=0
            break
        fi
        read -r en_ns dis_ns <"$d/timing-ns.txt"
        if [ "$en_ns" = - ] || [ "$dis_ns" = - ]; then
            voided=$((voided + 1))
            if [ "$voided" -gt 3 ]; then
                test_result_record FAIL "$dev: $voided samples were voided because the wall clock stepped during the enable or disable write, the latency cannot be measured on this target"
                ok=0
                break
            fi
            log_warn "[$dev] sample $n voided, the wall clock stepped during a write (enable=$en_ns disable=$dis_ns ns), taking it again"
            n=$((n - 1))
            rm -rf "$d"
            continue
        fi
        en_ms=$(awk -v v="$en_ns" 'BEGIN { printf "%.3f", v / 1e6 }')
        dis_ms=$(awk -v v="$dis_ns" 'BEGIN { printf "%.3f", v / 1e6 }')
        kbps=$(awk -v b="$rb" -v s="$CAPTURE_SECS" 'BEGIN { printf "%.3f", b / 1024 / s }')
        log_info "[$dev] sample $n/$total$([ "$n" -le "$WARMUP" ] && printf ' (warm-up)'): remote_bytes=$rb rate=${kbps} KiB/s enable=${en_ms} ms disable=${dis_ms} ms"
        if [ "$n" -gt "$WARMUP" ]; then
            printf '%s\n' "$kbps" >>"$OUT_DIR/$dev-kbps.txt"
            printf '%s\n' "$rb" >>"$OUT_DIR/$dev-bytes.txt"
            printf '%s\n' "$en_ms" >>"$OUT_DIR/$dev-enable-ms.txt"
            printf '%s\n' "$dis_ms" >>"$OUT_DIR/$dev-disable-ms.txt"
            [ "$capacity" -le 0 ] || [ "$(wc -c <"$d/trace.bin" | tr -d ' ')" -lt "$capacity" ] || full=$((full + 1))
        fi
        rm -f "$d/trace.bin"
    done
    [ "$ok" -eq 1 ] || continue
    kpi_row "$dev remote-trace-rate" KiB/s "$OUT_DIR/$dev-kbps.txt"
    kpi_row "$dev remote-trace-bytes" bytes "$OUT_DIR/$dev-bytes.txt"
    kpi_row "$dev enable-latency" ms "$OUT_DIR/$dev-enable-ms.txt"
    kpi_row "$dev disable-latency" ms "$OUT_DIR/$dev-disable-ms.txt"
    note=""
    [ "$full" -eq 0 ] || note=" ($full sample(s) filled the sink, the rate is a lower bound)"
    msg="$dev ($dsp): median $(kpi_median "$dev remote-trace-rate") KiB/s, enable $(kpi_median "$dev enable-latency") ms, disable $(kpi_median "$dev disable-latency") ms over $SAMPLES samples$note"
    verdict=PASS
    if [ "$MIN_KBPS" -gt 0 ] && ! awk -v v="$(kpi_median "$dev remote-trace-rate")" -v g="$MIN_KBPS" 'BEGIN { exit !(v >= g) }'; then
        verdict=FAIL
        msg="$msg, below the goal of $MIN_KBPS KiB/s"
    fi
    if [ "$MAX_ENABLE_MS" -gt 0 ] && ! awk -v v="$(kpi_median "$dev enable-latency")" -v g="$MAX_ENABLE_MS" 'BEGIN { exit !(v <= g) }'; then
        verdict=FAIL
        msg="$msg, above the goal of $MAX_ENABLE_MS ms enable latency"
    fi
    test_result_record "$verdict" "$msg"
    measured=$((measured + 1))
done <"$OUT_DIR/targets.txt"

log_info "KPI table (processor workload: $([ -n "$ACTIVITY_CMD" ] && printf '%s' "$ACTIVITY_CMD" || printf 'own execution only'), build: debug):"
log_file_with_label kpi "$KPI" 40
if ! cre_kernel_check "$LOG_MARK" "$OUT_DIR" "the KPI run"; then
    test_result_record FAIL "Kernel logged CoreSight errors during the run, see $OUT_DIR/kernel-cs-faults.log: $(head -n 1 "$OUT_DIR/kernel-cs-faults.log")"
fi
[ "$measured" -gt 0 ] || test_result_finish_skip_unless_failed "No remote ETM could be measured"
test_result_finish
