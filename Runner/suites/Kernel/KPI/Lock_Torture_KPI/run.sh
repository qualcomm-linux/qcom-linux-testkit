#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# Lock_Torture_KPI: locktorture writer acquisition rate per lock type.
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
# shellcheck disable=SC1091
. "$TOOLS/functestlib.sh"
# shellcheck disable=SC1091
. "$TOOLS/lib_locktorture.sh"

TESTNAME="Lock_Torture_KPI"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
SAMPLES=3
SAMPLE_SECONDS=10
WARMUP_SECONDS=5
STAT_INTERVAL=5
TYPES="spin_lock mutex_lock"
WRITERS=auto
MIN_RATE=0

usage() {
    echo "Usage: $0 [--samples V] [--sample-seconds V] [--warmup-seconds V] [--stat-interval V] [--types V] [--writers V] [--min-rate V]"
}

parse_args() {
    while [ "$#" -gt 0 ]; do
        case "$1" in
            --help|-h) usage; exit 0 ;;
            --samples)
                [ "$#" -ge 2 ] || return 1
                is_unsigned_number "$2" && [ "$2" -gt 0 ] || return 1
                SAMPLES="$2"
                shift 2
                ;;
            --sample-seconds)
                [ "$#" -ge 2 ] || return 1
                is_unsigned_number "$2" && [ "$2" -gt 0 ] || return 1
                SAMPLE_SECONDS="$2"
                shift 2
                ;;
            --warmup-seconds)
                [ "$#" -ge 2 ] || return 1
                is_unsigned_number "$2" || return 1
                WARMUP_SECONDS="$2"
                shift 2
                ;;
            --stat-interval)
                [ "$#" -ge 2 ] || return 1
                is_unsigned_number "$2" && [ "$2" -gt 0 ] || return 1
                STAT_INTERVAL="$2"
                shift 2
                ;;
            --types)
                [ "$#" -ge 2 ] || return 1
                [ -n "$2" ] || return 1
                TYPES="$2"
                shift 2
                ;;
            --writers)
                [ "$#" -ge 2 ] || return 1
                [ -n "$2" ] || return 1
                WRITERS="$2"
                shift 2
                ;;
            --min-rate)
                [ "$#" -ge 2 ] || return 1
                is_unsigned_number "$2" || return 1
                MIN_RATE="$2"
                shift 2
                ;;
            *) return 1 ;;
        esac
    done
}

# Remove everything the test started: background load, then the module.
suite_cleanup() {
    :
    lt_unload || { log_warn "locktorture is still loaded after cleanup"; return 1; }
    return 0
}

on_signal() {
    test_result_finish FAIL "$TESTNAME interrupted by signal"
}

test_result_init "$TESTNAME" "$RES_FILE" || exit 1
# shellcheck disable=SC2034
TEST_RESULT_CLEANUP=suite_cleanup
trap on_signal HUP INT TERM

if ! parse_args "$@"; then
    usage
    test_result_finish FAIL "invalid command line option: $*"
fi
OUT_DIR=$(test_create_run_directory "$PWD/results/$TESTNAME") ||
    test_result_finish FAIL "cannot create the evidence directory under $PWD/results/$TESTNAME"
# shellcheck disable=SC2034
LT_OUT="$OUT_DIR"
log_info "Evidence: $OUT_DIR"
lt_prepare
ncpu=$(get_online_cpus | wc -l | tr -d " ")
if ! is_unsigned_number "$ncpu" || [ "$ncpu" -le 0 ]; then
    test_result_finish FAIL "no online CPU listed in /sys/devices/system/cpu/online"
fi
scan_dmesg_errors "$OUT_DIR/pre" "$LT_MODULE_REGEX" >/dev/null 2>&1 || true
if [ "${DMESG_ACCESS_STATUS:-unknown}" != available ]; then
    test_result_finish SKIP "kernel log evidence unavailable status=${DMESG_ACCESS_STATUS:-unknown}"
fi
case "$WRITERS" in
    auto) ;;
    *[!0-9]*|0*) test_result_finish FAIL "invalid --writers value: $WRITERS (auto or a positive number)" ;;
esac
if [ "$WRITERS" = auto ]; then
    WRITERS=$(lt_default_writers "$ncpu")
fi
log_info "Selection: samples=$SAMPLES x ${SAMPLE_SECONDS}s warmup=${WARMUP_SECONDS}s types=$TYPES writers=$WRITERS min_rate=$MIN_RATE writes/s (0=report only) online_cpus=$ncpu kernel=$(uname -r)"

TABLE="$OUT_DIR/kpi.tsv"
printf 'type\tsample\twrites\telapsed_s\twrites_per_s\n' >"$TABLE"
log_info "workload: locktorture $WRITERS writers per type, build $(uname -r), writes/s = Writes Total / wall seconds from modprobe to rmmod end (10 ms resolution)"
invalid=0
for t in $TYPES; do
    if [ "$WARMUP_SECONDS" -gt 0 ]; then
        lt_run "$t" "$WARMUP_SECONDS" "$WRITERS" - "$STAT_INTERVAL" "$t-warm" || true
        log_info "[$t] warm-up (discarded) writes=${LT_WRITES:-?} end=${LT_END:-none}"
    fi
    : >"$OUT_DIR/$t.rates"
    s=0
    while [ "$s" -lt "$SAMPLES" ]; do
        s=$((s + 1))
        lt_run "$t" "$SAMPLE_SECONDS" "$WRITERS" - "$STAT_INTERVAL" "$t-$s"
        rc=$?
        if [ "$rc" -ne 0 ] || [ "$LT_END" != SUCCESS ] || [ "$LT_ALIVE" -ne 1 ] || ! is_unsigned_number "$LT_WRITES" || [ "$LT_WRITES" -eq 0 ] || [ "$LT_SPAN_CS" -le 0 ] || [ -s "$OUT_DIR/$t-$s.faults.log" ]; then
            test_result_record FAIL "$t sample $s invalid: rc=$rc end='${LT_END:-none}' alive=$LT_ALIVE writes='${LT_WRITES:-}' span_cs=$LT_SPAN_CS faults=$(wc -c <"$OUT_DIR/$t-$s.faults.log" 2>/dev/null || echo 0)B"
            invalid=1
            continue
        fi
        rate=$((LT_WRITES * 100 / LT_SPAN_CS))
        echo "$rate" >>"$OUT_DIR/$t.rates"
        printf '%s\t%s\t%s\t%s\t%s\n' "$t" "$s" "$LT_WRITES" "$((LT_SPAN_CS / 100)).$(printf %02d $((LT_SPAN_CS % 100)))" "$rate" | tee -a "$TABLE"
    done
    n=$(wc -l <"$OUT_DIR/$t.rates" | tr -d ' ')
    if [ "$n" -eq 0 ]; then
        continue
    fi
    sort -n "$OUT_DIR/$t.rates" >"$OUT_DIR/$t.sorted"
    min=$(sed -n 1p "$OUT_DIR/$t.sorted")
    max=$(sed -n "${n}p" "$OUT_DIR/$t.sorted")
    med=$(sed -n "$(( (n + 1) / 2 ))p" "$OUT_DIR/$t.sorted")
    log_info "[$t] writes/s samples=$n median=$med min=$min max=$max"
    printf '%s\tsummary\t-\t-\tmedian=%s min=%s max=%s\n' "$t" "$med" "$min" "$max" >>"$TABLE"
    if [ "$n" -lt "$SAMPLES" ]; then
        test_result_record FAIL "$t: only $n of $SAMPLES samples valid"
    elif [ "$MIN_RATE" -gt 0 ] && [ "$med" -lt "$MIN_RATE" ]; then
        test_result_record FAIL "$t: median $med writes/s below goal $MIN_RATE"
    else
        test_result_record PASS "$t: median $med writes/s (min $min, max $max, $n samples)"
    fi
done
log_info "results table: $TABLE"
[ "$invalid" -eq 0 ] || log_info "some samples were invalid, see FAIL records above"
test_result_finish
