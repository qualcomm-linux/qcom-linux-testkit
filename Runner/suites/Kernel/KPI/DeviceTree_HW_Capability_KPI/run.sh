#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# Measure the cost of reading the runtime device-tree root identity (compatible, model, msm-id, board-id) and of hashing /sys/firmware/fdt with SHA-256, median/min/max over SAMPLES samples after a warm-up. Base build, default workload. Optional goals MAX_IDENTITY_US and MAX_FDT_HASH_MS.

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
# shellcheck disable=SC1090,SC1091
. "$TOOLS/lib_dt_identity.sh"

TESTNAME="DeviceTree_HW_Capability_KPI"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1
trap 'test_result_finish FAIL "$TESTNAME interrupted"' HUP INT TERM

SAMPLES="${SAMPLES:-7}"
OPS="${OPS:-20}"
MAX_IDENTITY_US="${MAX_IDENTITY_US:-}"
MAX_FDT_HASH_MS="${MAX_FDT_HASH_MS:-}"
# /proc/uptime has 10 ms resolution, so each sample hashes HASH_OPS times and
# reports microseconds per hash.
HASH_OPS="${HASH_OPS:-20}"

usage() {
    echo "Usage: $0 [--samples N] [--ops N] [--hash-ops N] [--max-identity-us US] [--max-fdt-hash-ms MS]"
}
while [ "$#" -gt 0 ]; do
    case "$1" in
        --samples) [ "$#" -ge 2 ] || test_result_finish FAIL "--samples needs a value"; SAMPLES="$2"; shift ;;
        --ops) [ "$#" -ge 2 ] || test_result_finish FAIL "--ops needs a value"; OPS="$2"; shift ;;
        --hash-ops) [ "$#" -ge 2 ] || test_result_finish FAIL "--hash-ops needs a value"; HASH_OPS="$2"; shift ;;
        --max-identity-us) [ "$#" -ge 2 ] || test_result_finish FAIL "--max-identity-us needs a value"; MAX_IDENTITY_US="$2"; shift ;;
        --max-fdt-hash-ms) [ "$#" -ge 2 ] || test_result_finish FAIL "--max-fdt-hash-ms needs a value"; MAX_FDT_HASH_MS="$2"; shift ;;
        --help|-h) usage; exit 0 ;;
        *) usage >&2; test_result_finish FAIL "Unsupported option or missing value: $1" ;;
    esac
    shift
done
for v in "$SAMPLES" "$OPS" "$HASH_OPS"; do
    case "$v" in ''|*[!0-9]*|0) test_result_finish FAIL "SAMPLES/OPS/HASH_OPS '$v' must be positive integers" ;; esac
done
for v in "$MAX_IDENTITY_US" "$MAX_FDT_HASH_MS"; do
    case "$v" in *[!0-9]*) test_result_finish FAIL "goal '$v' must be an integer" ;; esac
done

# Seed an implausible clock (RTC, then kernel build time) and wait, bounded,
# for NTP once before any evidence is logged; durations stay on the
# monotonic clock.
ensure_reasonable_clock || log_warn "System clock is still implausible, timestamps in this log may be wrong; durations use the monotonic clock"
wait_for_time_sync || true

if ! CHECK_DEPS_NO_EXIT=1 check_dependencies awk grep od sort tr wc; then
    test_result_finish SKIP "$TESTNAME SKIP: required base utilities are unavailable"
fi
# DTRHC_ROOT overrides the runtime root for host fixtures.
DT_ROOT="${DTRHC_ROOT:-}"
if [ -z "$DT_ROOT" ] && ! DT_ROOT=$(dt_runtime_root); then
    test_result_finish SKIP "$TESTNAME SKIP: runtime device tree is not exposed"
fi
OUT_DIR=$(test_create_run_directory "$PWD/results/$TESTNAME") ||
    test_result_finish FAIL "Cannot create evidence under CWD=$PWD"
SNAP0=$(dt_identity_snapshot "$DT_ROOT") ||
    test_result_finish FAIL "Root device tree $DT_ROOT has no readable compatible property"
SHA0=$(dt_identity_fdt_sha256 "${DTRHC_FDT_FILE:-/sys/firmware/fdt}" 2>/dev/null || true)
log_info "Target: $(uname -srm), DT root $DT_ROOT, /sys/firmware/fdt sha256=${SHA0:-unavailable}"
log_info "Baseline identity (compatible|model|msm-id|board-id hex): $SNAP0"
msec() { get_monotonic_ms; }
one_identity() {
    k=0
    t0=$(msec)
    while [ "$k" -lt "$OPS" ]; do
        s=$(dt_identity_snapshot "$DT_ROOT") || { echo "dt_identity_snapshot $DT_ROOT failed" >"$OUT_DIR/mismatch.txt"; return 1; }
        [ "$s" = "$SNAP0" ] || { echo "identity '$s', baseline '$SNAP0'" >"$OUT_DIR/mismatch.txt"; return 2; }
        k=$((k + 1))
    done
    t1=$(msec)
    echo $(( (t1 - t0) * 1000 / OPS ))
}
one_hash() {
    k=0
    t0=$(msec)
    while [ "$k" -lt "$HASH_OPS" ]; do
        h=$(dt_identity_fdt_sha256 "${DTRHC_FDT_FILE:-/sys/firmware/fdt}") || { echo "sha256sum ${DTRHC_FDT_FILE:-/sys/firmware/fdt} failed" >"$OUT_DIR/mismatch.txt"; return 1; }
        [ "$h" = "$SHA0" ] || { echo "sha256 '$h', baseline '$SHA0'" >"$OUT_DIR/mismatch.txt"; return 2; }
        k=$((k + 1))
    done
    t1=$(msec)
    echo $(( (t1 - t0) * 1000 / HASH_OPS ))
}
log_info "Workload: $OPS identity snapshots per sample (us/snapshot), $HASH_OPS fdt sha256 per sample (us/hash, 10 ms clock resolution), $SAMPLES samples, 1 warm-up, base build"
log_info "Identity op (dt_identity_snapshot, each present property, compared with the baseline; the time includes process spawn):"
for prop in compatible model qcom,msm-id qcom,board-id; do
    log_info "  od -An -v -tx1 '$DT_ROOT/$prop'"
done
log_info "Hash op: sha256sum ${DTRHC_FDT_FILE:-/sys/firmware/fdt} (dt_identity_fdt_sha256), compared with the baseline"
one_identity >/dev/null || test_result_finish FAIL "Warm-up identity read failed or changed: $(cat "$OUT_DIR/mismatch.txt" 2>/dev/null)"
: >"$OUT_DIR/identity_us.txt"
: >"$OUT_DIR/fdt_hash_us.txt"
HAVE_SHA=0
[ -z "$SHA0" ] || HAVE_SHA=1
n=1
while [ "$n" -le "$SAMPLES" ]; do
    v=$(one_identity) || test_result_finish FAIL "Sample $n: identity read failed or differs from the baseline: $(cat "$OUT_DIR/mismatch.txt" 2>/dev/null)"
    echo "$v" >>"$OUT_DIR/identity_us.txt"
    line="sample $n: identity ${v} us/snapshot"
    if [ "$HAVE_SHA" -eq 1 ]; then
        hv=$(one_hash) || test_result_finish FAIL "Sample $n: fdt sha256 failed or differs from the baseline: $(cat "$OUT_DIR/mismatch.txt" 2>/dev/null)"
        echo "$hv" >>"$OUT_DIR/fdt_hash_us.txt"
        line="$line, fdt sha256 ${hv} us/hash"
    fi
    log_info "$line"
    n=$((n + 1))
done
read -r _ id_min id_med id_max <<EOF
$(numeric_min_median_max "$OUT_DIR/identity_us.txt")
EOF
mkdir -p "$PWD/results"
printf 'metric,unit,median,min,max,samples\n' >"$PWD/results/$TESTNAME.csv"
printf 'identity_snapshot,us,%s,%s,%s,%s\n' "$id_med" "$id_min" "$id_max" "$SAMPLES" >>"$PWD/results/$TESTNAME.csv"
log_info "identity_snapshot us: median=$id_med min=$id_min max=$id_max"
fail=""
# The helper prints three decimals, so compare as decimals.
if [ -n "$MAX_IDENTITY_US" ] && decimal_greater_than "$id_med" "$MAX_IDENTITY_US"; then
    fail="identity median $id_med us exceeds goal $MAX_IDENTITY_US us"
fi
if [ "$HAVE_SHA" -eq 1 ]; then
    read -r _ h_min h_med h_max <<EOF
$(numeric_min_median_max "$OUT_DIR/fdt_hash_us.txt")
EOF
    printf 'fdt_sha256,us,%s,%s,%s,%s\n' "$h_med" "$h_min" "$h_max" "$SAMPLES" >>"$PWD/results/$TESTNAME.csv"
    log_info "fdt_sha256 us: median=$h_med min=$h_min max=$h_max"
    if [ -n "$MAX_FDT_HASH_MS" ] && decimal_greater_than "$h_med" $((MAX_FDT_HASH_MS * 1000)); then
        fail="${fail:+$fail; }fdt sha256 median $h_med us/hash exceeds goal $MAX_FDT_HASH_MS ms"
    fi
else
    log_warn "fdt sha256 not measured (${DTRHC_FDT_FILE:-/sys/firmware/fdt} unreadable or sha256sum missing); table: $PWD/results/$TESTNAME.csv"
    if [ -n "$MAX_FDT_HASH_MS" ]; then
        fail="${fail:+$fail; }MAX_FDT_HASH_MS=$MAX_FDT_HASH_MS set but the fdt sha256 could not be measured (${DTRHC_FDT_FILE:-/sys/firmware/fdt} unreadable or sha256sum missing)"
    fi
fi
cat "$PWD/results/$TESTNAME.csv"
if [ -n "$fail" ]; then
    test_result_finish FAIL "$fail"
fi
HASH_NOTE="fdt sha256 not measured"
[ "$HAVE_SHA" -eq 0 ] || HASH_NOTE="fdt sha256 median $h_med us/hash"
test_result_finish PASS "Measured $SAMPLES samples: identity median $id_med us (min $id_min, max $id_max), $HASH_NOTE"
