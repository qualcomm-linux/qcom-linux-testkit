#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# Repeat the runtime device-tree identity read for ITERATIONS passes (or DURATION seconds) and assert on every pass that compatible, model, msm-id, board-id and the /sys/firmware/fdt sha256 equal the baseline, the shell file descriptor count is unchanged and no new OF/devicetree kernel error appears. Base build.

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

TESTNAME="DeviceTree_HW_Capability_Stability"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1
trap 'test_result_finish FAIL "$TESTNAME interrupted"' HUP INT TERM

ITERATIONS="${ITERATIONS:-50}"
DURATION="${DURATION:-0}"

usage() {
    echo "Usage: $0 [--iterations N] [--duration SECONDS]"
}
while [ "$#" -gt 0 ]; do
    case "$1" in
        --iterations) [ "$#" -ge 2 ] || test_result_finish FAIL "--iterations needs a value"; ITERATIONS="$2"; shift ;;
        --duration) [ "$#" -ge 2 ] || test_result_finish FAIL "--duration needs a value"; DURATION="$2"; shift ;;
        --help|-h) usage; exit 0 ;;
        *) usage >&2; test_result_finish FAIL "Unsupported option or missing value: $1" ;;
    esac
    shift
done
case "$ITERATIONS" in ''|*[!0-9]*|0) test_result_finish FAIL "ITERATIONS '$ITERATIONS' must be a positive integer" ;; esac
case "$DURATION" in ''|*[!0-9]*) test_result_finish FAIL "DURATION '$DURATION' must be a non-negative integer" ;; esac

# Seed an implausible clock (RTC, then kernel build time) and wait, bounded,
# for NTP once before any evidence is logged; durations stay on the
# monotonic clock.
ensure_reasonable_clock || log_warn "System clock is still implausible, timestamps in this log may be wrong; durations use the monotonic clock"
wait_for_time_sync || true

if ! CHECK_DEPS_NO_EXIT=1 check_dependencies awk find grep od sort tr wc; then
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
FDT_NOTE="identity and fdt sha256 stable"
if [ -z "$SHA0" ]; then
    FDT_NOTE="identity stable, fdt sha256 not checked (${DTRHC_FDT_FILE:-/sys/firmware/fdt} unreadable or sha256sum missing)"
    log_warn "fdt sha256 unavailable (${DTRHC_FDT_FILE:-/sys/firmware/fdt} unreadable or sha256sum missing), fdt stability not checked"
fi
log_info "Baseline identity (compatible|model|msm-id|board-id hex): $SNAP0"
# Kernel-wide file handle, slab and kernel memory counters, evidence only:
# the reads run in short-lived children, so the shell fd count alone cannot
# show a kernfs leak.
KC0=$(system_resource_snapshot)
dt_identity_dmesg_lines "$OUT_DIR/kernel_before"
BASE_ERR="$DT_IDENTITY_DMESG_LINES"
BASE_DMESG_STATUS="${DMESG_ACCESS_STATUS:-unknown}"
log_info "Kernel log baseline: DMESG_ACCESS_STATUS=$BASE_DMESG_STATUS provider=${DMESG_ACCESS_PROVIDER:-none}"
FD0=$(find /proc/$$/fd -mindepth 1 -maxdepth 1 2>/dev/null | wc -l | tr -d '[:space:]')
log_info "Run: ITERATIONS=$ITERATIONS DURATION=$DURATION s, baseline DT kernel error lines=$BASE_ERR, open fds=$FD0"
log_info "Per iteration (dt_identity_snapshot, each present property; then the fdt hash and the shell fd count):"
for prop in compatible model qcom,msm-id qcom,board-id; do
    log_info "  od -An -v -tx1 '$DT_ROOT/$prop'"
done
log_info "  sha256sum '${DTRHC_FDT_FILE:-/sys/firmware/fdt}'"
log_info "  find /proc/$$/fd -mindepth 1 -maxdepth 1 | wc -l"
START=$(get_monotonic_seconds)
i=1
done_n=0
while :; do
    if [ "$DURATION" -gt 0 ]; then
        [ $(($(get_monotonic_seconds) - START)) -lt "$DURATION" ] || break
    elif [ "$i" -gt "$ITERATIONS" ]; then
        break
    fi
    snap=$(dt_identity_snapshot "$DT_ROOT") || test_result_finish FAIL "Iteration $i: root identity became unreadable"
    sha=$(dt_identity_fdt_sha256 "${DTRHC_FDT_FILE:-/sys/firmware/fdt}" 2>/dev/null || true)
    fds=$(find /proc/$$/fd -mindepth 1 -maxdepth 1 2>/dev/null | wc -l | tr -d '[:space:]')
    printf '%s\t%s\t%s\n' "$i" "$fds" "${sha:-none}" >>"$OUT_DIR/iterations.tsv"
    if [ "$snap" != "$SNAP0" ]; then
        log_fail "Iteration $i identity: $snap"
        log_fail "Baseline identity:    $SNAP0"
        test_result_finish FAIL "Iteration $i: root identity differs from the baseline"
    fi
    if [ "$sha" != "$SHA0" ]; then
        test_result_finish FAIL "Iteration $i: /sys/firmware/fdt sha256 '${sha:-none}' differs from baseline '${SHA0:-none}'"
    fi
    if [ "$fds" != "$FD0" ]; then
        test_result_finish FAIL "Iteration $i: open file descriptors $fds, baseline $FD0 (leak)"
    fi
    if [ "$i" -le 5 ] || [ $((i % 25)) -eq 0 ]; then
        log_info "iteration $i: identity equal, fds=$fds, sha256=${sha:-none}"
    fi
    done_n=$i
    i=$((i + 1))
done
[ "$done_n" -ge 1 ] || test_result_finish FAIL "No iteration completed (DURATION=$DURATION)"
dt_identity_dmesg_lines "$OUT_DIR/kernel_after"
END_ERR="$DT_IDENTITY_DMESG_LINES"
END_DMESG_STATUS="${DMESG_ACCESS_STATUS:-unknown}"
log_info "Completed $done_n iterations, DT kernel error lines before=$BASE_ERR after=$END_ERR, dmesg access before=$BASE_DMESG_STATUS after=$END_DMESG_STATUS"
log_info "Kernel counters (evidence only, not judged): before: $KC0"
log_info "Kernel counters (evidence only, not judged): after: $(system_resource_snapshot)"
KERNEL_NOTE="no new DT kernel errors"
if [ "$BASE_DMESG_STATUS" = "available" ] && [ "$END_DMESG_STATUS" = "available" ]; then
    # Compare content, not only counts, so a wrapped ring buffer cannot hide a new line.
    : >"$OUT_DIR/new_dt_errors.log"
    if [ -s "$OUT_DIR/kernel_after/dmesg_errors.log" ]; then
        if [ -s "$OUT_DIR/kernel_before/dmesg_errors.log" ]; then
            grep -vxF -f "$OUT_DIR/kernel_before/dmesg_errors.log" "$OUT_DIR/kernel_after/dmesg_errors.log" >"$OUT_DIR/new_dt_errors.log" || true
        else
            cp "$OUT_DIR/kernel_after/dmesg_errors.log" "$OUT_DIR/new_dt_errors.log"
        fi
    fi
    NEW_ERR=$(wc -l <"$OUT_DIR/new_dt_errors.log" | tr -d '[:space:]')
    log_info "Kernel log comparison: after=$END_ERR counted lines, $((END_ERR - NEW_ERR)) also in the baseline (pre-existing, not judged), $NEW_ERR new (counted)"
    if [ -s "$OUT_DIR/new_dt_errors.log" ]; then
        log_fail "New DT kernel errors:"
        log_file_with_label_escaped dmesg-new "$OUT_DIR/new_dt_errors.log"
        test_result_finish FAIL "$NEW_ERR new OF/devicetree kernel error line(s) during the run, first: $(sed -n '1{s/<LAVA_/< LAVA_/g;p;q;}' "$OUT_DIR/new_dt_errors.log" | tr -d '\r' | cut -c1-300)"
    fi
else
    KERNEL_NOTE="kernel log not inspected (dmesg access before=$BASE_DMESG_STATUS after=$END_DMESG_STATUS)"
    log_warn "$KERNEL_NOTE"
fi
test_result_finish PASS "$done_n iterations: $FDT_NOTE, no fd growth, $KERNEL_NOTE"
