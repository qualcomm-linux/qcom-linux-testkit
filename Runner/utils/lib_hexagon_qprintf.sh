#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# shellcheck disable=SC2034 # globals shared with the sourced helper libraries

# Shared helpers of the Hexagon SDK qprintf suites. Needs functestlib.sh,
# lib_diag.sh and lib_fastrpc.sh. Callers set EXAMPLES_DIR, EXAMPLES_URL,
# EXAMPLE, EXAMPLE_ARGS, SKEL_NAME, FARF_MASK, TIMEOUT, SUCCESS_PATTERN,
# QPRINTF_PATTERN, RESULT_DIR before calling.

# hq_prepare
# Locate payload, export the FastRPC runtime env and write the FARF mask file.
# Sets EXAMPLE_BIN, EXAMPLE_DIR, SKEL_DIR, FARF_FILE. Returns 0 when ready, else
# 1 with HQ_SKIP_REASON set to the exact missing item.
hq_prepare() {
    HQ_SKIP_REASON=""
    if [ ! -d "$EXAMPLES_DIR" ] && [ -n "$EXAMPLES_URL" ]; then
        LOG_DIR="$RESULT_DIR/payload"
        extract_tar_from_url "$EXAMPLES_URL" >"$RESULT_DIR/fetch.log" 2>&1
        hq_fetch_rc=$?
        log_info "payload fetch rc=$hq_fetch_rc, log $RESULT_DIR/fetch.log"
        if [ "$hq_fetch_rc" -eq 0 ] && [ -d "$LOG_DIR" ]; then
            EXAMPLES_DIR="$LOG_DIR"
        fi
    fi
    EXAMPLE_BIN=""
    if [ -d "$EXAMPLES_DIR" ]; then
        EXAMPLE_BIN=$(find "$EXAMPLES_DIR" -type f -name "$EXAMPLE" -perm -u+x 2>/dev/null | head -n 1)
    fi
    if [ -z "$EXAMPLE_BIN" ]; then
        HQ_SKIP_REASON="$EXAMPLES_DIR/$EXAMPLE not found; Hexagon SDK example payload not in image"
        return 1
    fi
    [ -n "$SKEL_NAME" ] || SKEL_NAME="lib${EXAMPLE}_skel.so"
    hq_skel=$(find "$EXAMPLES_DIR" -type f -name "$SKEL_NAME" 2>/dev/null | head -n 1)
    if [ -z "$hq_skel" ]; then
        HQ_SKIP_REASON="$SKEL_NAME missing under $EXAMPLES_DIR; Hexagon SDK example payload not in image"
        return 1
    fi
    SKEL_DIR=$(dirname "$hq_skel")
    EXAMPLE_DIR=$(dirname "$EXAMPLE_BIN")
    log_info "payload: binary=$EXAMPLE_BIN skel=$hq_skel"
    fastrpc_setup_runtime_layout
    FASTRPC_RESOLVED_SKEL_PATH="$(fastrpc_append_colon_dir "${FASTRPC_RESOLVED_SKEL_PATH:-}" "$SKEL_DIR")"
    fastrpc_export_runtime_env
    FARF_FILE="$SKEL_DIR/$EXAMPLE.farf"
    if ! printf '%s\n' "$FARF_MASK" >"$FARF_FILE"; then
        HQ_SKIP_REASON=""
        FARF_FILE=""
        return 2
    fi
    log_info "runtime FARF mask $FARF_MASK written to $FARF_FILE"
    return 0
}

# hq_cleanup: remove the FARF mask file written by hq_prepare.
hq_cleanup() {
    if [ -n "${FARF_FILE:-}" ] && [ -f "$FARF_FILE" ]; then
        rm -f "$FARF_FILE"
    fi
}

# hq_run_one TAG DOMAIN_ID PD
# Run the example once. Evidence: $RESULT_DIR/TAG.log and TAG.journal.
# Sets HQ_REASON and HQ_COUNT. Returns 0 on pass, 1 on failure.
hq_run_one() {
    hq_tag="$1"
    hq_out="$RESULT_DIR/$hq_tag.log"
    hq_jlog="$RESULT_DIR/$hq_tag.journal"
    hq_args=$(printf '%s' "$EXAMPLE_ARGS" | sed -e "s/@DOMAIN@/$2/g" -e "s/@PD@/$3/g")
    hq_start=$(date +%s)
    hq_cursor=""
    if [ "${HQ_USE_JOURNAL:-1}" = "1" ] && command -v journalctl >/dev/null 2>&1; then
        hq_cursor=$(journalctl --no-pager -n 0 --show-cursor 2>/dev/null | sed -n 's/^-- cursor: //p' | head -n 1)
    fi
    HQ_COUNT=0
    (
        cd "$EXAMPLE_DIR" || exit 127
        # shellcheck disable=SC2086
        diag_run_with_timeout "$TIMEOUT" "$EXAMPLE_BIN" $hq_args
    ) >"$hq_out" 2>&1
    hq_rc=$?
    if [ "${HQ_USE_JOURNAL:-1}" != "1" ]; then
        : >"$hq_jlog"
    elif command -v journalctl >/dev/null 2>&1; then
        # Only the FastRPC daemons' lines after this run's cursor count.
        if [ -n "$hq_cursor" ]; then
            journalctl --no-pager --after-cursor "$hq_cursor" 2>/dev/null
        else
            journalctl --no-pager --since "@$hq_start" 2>/dev/null
        fi | grep -E 'adsprpcd|cdsprpcd|sdsprpcd|gdsprpcd|fastrpc' >"$hq_jlog" 2>/dev/null || : >"$hq_jlog"
    else
        : >"$hq_jlog"
    fi
    if [ "$hq_rc" -ne 0 ]; then
        sed -n '1,40p' "$hq_out"
        HQ_REASON="$EXAMPLE exited rc=$hq_rc (124 is timeout $TIMEOUT s), output $hq_out"
        return 1
    fi
    if ! grep -E -q "$SUCCESS_PATTERN" "$hq_out"; then
        sed -n '1,40p' "$hq_out"
        HQ_REASON="exit 0 but no success line matching '$SUCCESS_PATTERN' in $hq_out"
        return 1
    fi
    cat "$hq_out" "$hq_jlog" | grep -E "$QPRINTF_PATTERN" >"$RESULT_DIR/$hq_tag.matched" 2>/dev/null
    HQ_COUNT=$(wc -l <"$RESULT_DIR/$hq_tag.matched" | tr -d ' ')
    log_info "$hq_tag: $HQ_COUNT qprintf lines (pattern '$QPRINTF_PATTERN', need $MIN_QPRINTF_LINES); first matches:"
    sed -n '1,8p' "$RESULT_DIR/$hq_tag.matched"
    if [ "$HQ_COUNT" -lt "$MIN_QPRINTF_LINES" ]; then
        sed -n '1,40p' "$hq_out"
        HQ_REASON="only $HQ_COUNT DSP-side qprintf lines in client output or daemon journal, need $MIN_QPRINTF_LINES"
        return 1
    fi
    HQ_REASON="example passed and $HQ_COUNT qprintf lines arrived"
    return 0
}

# hq_targets
# Print "DOMAIN_ID PD" pairs of runnable domain/PD combinations, one per line.
hq_targets() {
    for hq_dom in $(resolve_domains_to_test); do
        fastrpc_domain_endpoint_available "$hq_dom" || continue
        fastrpc_domain_ready "$hq_dom" >&2 || continue
        for hq_pd in $(effective_pds_for_domain "$hq_dom"); do
            printf '%s %s\n' "$hq_dom" "$hq_pd"
        done
    done
}
