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

if [ -z "${__INIT_ENV_LOADED:-}" ]; then
    # shellcheck disable=SC1090
    . "$INIT_ENV"
    __INIT_ENV_LOADED=1
fi

# shellcheck disable=SC1091
. "$TOOLS/functestlib.sh"
# shellcheck disable=SC1091
. "$TOOLS/lib_pcie_rebind.sh"

TESTNAME="PCIe_Endpoint_Rebind_Latency_KPI"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
OUT_DIR="$PWD/results/$TESTNAME"
SAMPLES="10"
WARMUP="1"
TIMEOUT="20"
TIME_BUDGET="840"
MAX_REENUM_MS=""
MAX_REBIND_MS=""
BDFS=""
EXCLUDE=""
ALLOW_STORAGE=0
WORKER_PIDS=""

usage() {
    cat <<EOF
Usage: $0 [options]
  --samples N  measured samples per endpoint (default 10)
  --warmup N  discarded warm-up cycles (default 1)
  --timeout N  seconds to wait for each remove, re-enumeration and settle (default 20)
  --time-budget S  do not start a sample round that could end past S seconds
                   of run time; a cut measurement is FAIL and names the
                   samples taken (default 840)
  --max-reenum-ms N  optional goal for each endpoint's median re-enumeration
                     latency in ms (default: unset, report only)
  --max-rebind-ms N  optional goal for each endpoint's median driver rebind
                     latency in ms (default: unset, report only)
  --bdfs "<bdf> ..."   only test these endpoints (default: every safe endpoint)
  --exclude "<bdf> ..." never touch these endpoints
  --allow-storage 0|1  also test storage endpoints when the root device cannot
                       be traced to a block device (default 0)
  -h, --help           show this help
Devices behind mounted file systems (network ones included), swap and the
default-route network link are never touched. Needs root. Disruptive to the endpoint only (not a reset).
EOF
}

test_result_init "$TESTNAME" "$RES_FILE" || exit 1

cleanup() {
    for cl_pid in $WORKER_PIDS; do
        kill "$cl_pid" 2>/dev/null || true
    done
    pcirb_cleanup_run
}
# shellcheck disable=SC2034
TEST_RESULT_CLEANUP=cleanup
trap 'test_result_finish FAIL "$TESTNAME interrupted"' HUP INT TERM

while [ $# -gt 0 ]; do
    case "$1" in
        --samples) SAMPLES="${2:-}"; shift 2 ;;
        --warmup) WARMUP="${2:-}"; shift 2 ;;
        --timeout) TIMEOUT="${2:-}"; shift 2 ;;
        --time-budget) TIME_BUDGET="${2:-}"; shift 2 ;;
        --max-reenum-ms) MAX_REENUM_MS="${2:-}"; shift 2 ;;
        --max-rebind-ms) MAX_REBIND_MS="${2:-}"; shift 2 ;;
        --bdfs) BDFS="${2:-}"; shift 2 ;;
        --exclude) EXCLUDE="${2:-}"; shift 2 ;;
        --allow-storage) ALLOW_STORAGE="${2:-}"; shift 2 ;;
        -h|--help) usage; test_result_finish SKIP "usage requested, nothing run" ;;
        *) usage; test_result_finish FAIL "unknown option '$1'" ;;
    esac
done

if ! pcirb_is_uint "$SAMPLES" || [ "$SAMPLES" -lt 1 ]; then
    test_result_finish FAIL "invalid --samples '$SAMPLES' (positive integer)"
fi
if ! pcirb_is_uint "$TIMEOUT" || [ "$TIMEOUT" -lt 1 ]; then
    test_result_finish FAIL "invalid --timeout '$TIMEOUT' (positive integer)"
fi
if ! pcirb_is_uint "$TIME_BUDGET" || [ "$TIME_BUDGET" -lt 1 ]; then
    test_result_finish FAIL "invalid --time-budget '$TIME_BUDGET' (positive integer seconds)"
fi
if [ -n "$WARMUP" ] && ! pcirb_is_uint "$WARMUP"; then
    test_result_finish FAIL "invalid --warmup '$WARMUP' (non-negative integer)"
fi
if [ -n "$MAX_REENUM_MS" ] && ! pcirb_is_uint "$MAX_REENUM_MS"; then
    test_result_finish FAIL "invalid --max-reenum-ms '$MAX_REENUM_MS' (non-negative integer)"
fi
if [ -n "$MAX_REBIND_MS" ] && ! pcirb_is_uint "$MAX_REBIND_MS"; then
    test_result_finish FAIL "invalid --max-rebind-ms '$MAX_REBIND_MS' (non-negative integer)"
fi
case "$ALLOW_STORAGE" in
    0|1) ;;
    *) test_result_finish FAIL "invalid --allow-storage '$ALLOW_STORAGE' (0 or 1)" ;;
esac
# shellcheck disable=SC2034
PCIRB_BDFS="$BDFS"
# shellcheck disable=SC2034
PCIRB_EXCLUDE="$EXCLUDE"
# shellcheck disable=SC2034
PCIRB_ALLOW_STORAGE="$ALLOW_STORAGE"

log_info "--------------------------------------------------------------------------"
log_info "Starting $TESTNAME Testcase"
log_info "Configuration: samples=$SAMPLES warmup=$WARMUP timeout=$TIMEOUT time_budget=${TIME_BUDGET}s max_reenum_ms=$MAX_REENUM_MS max_rebind_ms=$MAX_REBIND_MS bdfs='${BDFS:-all}' exclude='${EXCLUDE:-none}' allow_storage=$ALLOW_STORAGE"

pcirb_clock_prepare
START_S=$(get_monotonic_seconds)
pcirb_prepare "$OUT_DIR"
pcirb_dmesg_mark "$OUT_DIR"
if [ "${PCIRB_DMESG_OK:-0}" != 1 ]; then
    log_warn "dmesg is not readable, kernel log checks will SKIP"
fi

# pcirb_baseline <bdf>: print the recorded baseline snapshot.
baseline_of() {
    cat "$OUT_DIR/baseline_$1.txt"
}

# set_list: sorted list of every PCI function (for invariance checks).
set_list() {
    find "$PCIRB_SYSFS/bus/pci/devices" -mindepth 1 -maxdepth 1 2>/dev/null | sed 's,.*/,,' | sort
}
SET_BEFORE="$(set_list)"
printf '%s\n' "$SET_BEFORE" >"$OUT_DIR/functions_before.txt"

check_set_invariance() {
    SET_AFTER="$(set_list)"
    if [ "$SET_AFTER" = "$SET_BEFORE" ]; then
        test_result_record PASS "$1: PCI function set unchanged ($(printf '%s\n' "$SET_AFTER" | wc -l | tr -d ' ') functions)"
    else
        printf '%s\n' "$SET_AFTER" >"$OUT_DIR/functions_after_$2.txt"
        test_result_record FAIL "$1: PCI function set changed (before/after in $OUT_DIR, missing: $(printf '%s\n%s\n' "$SET_BEFORE" "$SET_AFTER" | sort | uniq -u | tr '\n' ' '))"
    fi
}


stat_line() {
    sort -n "$1" | awk '{ v[NR] = $1 } END {
        if (NR == 0) { print "0 0 0 0"; exit }
        m = (NR % 2) ? v[(NR + 1) / 2] : (v[NR / 2] + v[NR / 2 + 1]) / 2
        printf "%d %d %d %d\n", NR, m, v[1], v[NR] }'
}
# Samples are kept per endpoint: endpoints differ in driver and firmware, so
# one statistic over all of them would describe none of them.
for bdf in $PCIRB_ELIGIBLE; do
    : >"$OUT_DIR/reenum_ms_$bdf.txt"
    : >"$OUT_DIR/rebind_ms_$bdf.txt"
    rm -f "$OUT_DIR/rebind_na_$bdf.txt"
done
printf 'bdf\tmethod\tsample\tms\n' >"$OUT_DIR/samples.tsv"
INVALID=""
BUDGET_STOP=""
total=$((WARMUP + SAMPLES))
# Rounds take every endpoint through one cycle, so a time budget stop
# leaves each endpoint with the same number of samples. A round that could
# end past the budget, judged by the longest round so far, is not started.
ROUND_MAX_S=0
n=0
while [ "$n" -lt "$total" ]; do
    if ! used=$(pcirb_time_budget_fits "$START_S" "$TIME_BUDGET" "$ROUND_MAX_S"); then
        BUDGET_STOP="stopped before round $((n + 1))/$total: $used s of the --time-budget $TIME_BUDGET s are used and the longest round took $ROUND_MAX_S s"
        log_warn "$BUDGET_STOP"
        break
    fi
    round_t0=$(get_monotonic_seconds)
    n=$((n + 1))
    tag=""
    if [ "$n" -le "$WARMUP" ]; then
        tag=" (warm-up)"
    fi
    for bdf in $PCIRB_ELIGIBLE; do
        base="$(baseline_of "$bdf")"
        pcirb_remove_rescan "$bdf" "$base" "$TIMEOUT"
        rc=$?
        if [ "$rc" != 0 ]; then
            INVALID="$bdf remove/rescan sample $n: $PCIRB_REASON"
            break 2
        fi
        ms=$((PCIRB_LAST_CS * 10))
        if [ "$n" -gt "$WARMUP" ]; then
            printf '%s\n' "$ms" >>"$OUT_DIR/reenum_ms_$bdf.txt"
            printf '%s\tremove_rescan\t%s\t%s\n' "$bdf" "$n" "$ms" >>"$OUT_DIR/samples.tsv"
        fi
        log_info "$bdf remove/rescan sample $n/$total: $ms ms$tag"
        pcirb_rebind "$bdf" "$base" "$TIMEOUT"
        rc=$?
        if [ "$rc" = 2 ]; then
            printf '%s\n' "$PCIRB_REASON" >"$OUT_DIR/rebind_na_$bdf.txt"
            continue
        elif [ "$rc" != 0 ]; then
            INVALID="$bdf rebind sample $n: $PCIRB_REASON"
            break 2
        fi
        ms=$((PCIRB_LAST_CS * 10))
        if [ "$n" -gt "$WARMUP" ]; then
            printf '%s\n' "$ms" >>"$OUT_DIR/rebind_ms_$bdf.txt"
            printf '%s\trebind\t%s\t%s\n' "$bdf" "$n" "$ms" >>"$OUT_DIR/samples.tsv"
        fi
        log_info "$bdf rebind sample $n/$total: $ms ms$tag"
    done
    round_s=$(($(get_monotonic_seconds) - round_t0))
    [ "$round_s" -le "$ROUND_MAX_S" ] || ROUND_MAX_S=$round_s
    log_info "round $n/$total took $round_s s, $(($(get_monotonic_seconds) - START_S)) s of the $TIME_BUDGET s budget used"
done
if [ -n "$INVALID" ]; then
    test_result_record FAIL "measurement invalid: $INVALID"
    pcirb_restore || true
fi
SAMPLE_NOTE="warm-up $WARMUP"
if [ -n "$BUDGET_STOP" ]; then
    SAMPLE_NOTE="$SAMPLE_NOTE, $SAMPLES samples requested, cut by the time budget"
fi
if [ -n "$INVALID" ]; then
    log_info "latency statistics not judged: the measurement above is invalid"
fi
printf 'bdf\tid\tmetric\tunit\tsamples\tmedian\tmin\tmax\tworkload\n' >"$OUT_DIR/kpi_results.tsv"
RN_TOTAL=0
BN_TOTAL=0
for bdf in $PCIRB_ELIGIBLE; do
    base="$(baseline_of "$bdf")"
    id="$(pcirb_field "$base" ven):$(pcirb_field "$base" dev)"
    read -r RN RMED RMIN RMAX <<EOF
$(stat_line "$OUT_DIR/reenum_ms_$bdf.txt")
EOF
    read -r BN BMED BMIN BMAX <<EOF
$(stat_line "$OUT_DIR/rebind_ms_$bdf.txt")
EOF
    printf '%s\t%s\treenumeration_latency\tms\t%s\t%s\t%s\t%s\tpci rescan after remove, until same ids, driver and link\n' \
        "$bdf" "$id" "$RN" "$RMED" "$RMIN" "$RMAX" >>"$OUT_DIR/kpi_results.tsv"
    printf '%s\t%s\tdriver_rebind_latency\tms\t%s\t%s\t%s\t%s\tdriver bind until same ids, driver and link\n' \
        "$bdf" "$id" "$BN" "$BMED" "$BMIN" "$BMAX" >>"$OUT_DIR/kpi_results.tsv"
    if ! pcirb_is_uint "$RN" || ! pcirb_is_uint "$BN"; then
        test_result_record FAIL "$bdf ($id): latency statistics could not be computed (re-enumeration '$RN $RMED $RMIN $RMAX', rebind '$BN $BMED $BMIN $BMAX'), samples in $OUT_DIR/samples.tsv"
        continue
    fi
    RN_TOTAL=$((RN_TOTAL + RN))
    BN_TOTAL=$((BN_TOTAL + BN))
    [ -z "$INVALID" ] || continue
    if [ "$RN" -lt 1 ]; then
        test_result_record FAIL "$bdf ($id): no re-enumeration sample was collected ($SAMPLE_NOTE)"
        continue
    fi
    test_result_record PASS "$bdf ($id) re-enumeration latency median ${RMED} ms (min $RMIN, max $RMAX, $RN samples, $SAMPLE_NOTE)"
    if [ -n "$MAX_REENUM_MS" ] && [ "$RMED" -gt "$MAX_REENUM_MS" ]; then
        test_result_record FAIL "$bdf ($id) re-enumeration median $RMED ms above goal $MAX_REENUM_MS ms"
    fi
    if [ "$BN" -ge 1 ]; then
        test_result_record PASS "$bdf ($id) driver rebind latency median ${BMED} ms (min $BMIN, max $BMAX, $BN samples)"
        if [ -n "$MAX_REBIND_MS" ] && [ "$BMED" -gt "$MAX_REBIND_MS" ]; then
            test_result_record FAIL "$bdf ($id) driver rebind median $BMED ms above goal $MAX_REBIND_MS ms"
        fi
    else
        test_result_record SKIP "$bdf ($id) driver rebind latency not measured: $(cat "$OUT_DIR/rebind_na_$bdf.txt" 2>/dev/null || echo 'no rebind sample')"
    fi
done
while IFS= read -r line; do
    log_info "kpi: $line"
done <"$OUT_DIR/kpi_results.tsv"
if [ -n "$BUDGET_STOP" ]; then
    done_rounds=$((n - WARMUP))
    [ "$done_rounds" -ge 0 ] || done_rounds=0
    test_result_record FAIL "time budget cut the measurement: $done_rounds of $SAMPLES measured rounds ran ($RN_TOTAL re-enumeration and $BN_TOTAL rebind samples taken over all endpoints), $BUDGET_STOP; raise --time-budget, lower --samples or select endpoints with --bdfs"
fi
pcirb_kernel_check kpi "$OUT_DIR"
test_result_finish
