#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# shellcheck disable=SC2034 # globals shared with the sourced helper libraries

# Shared helpers of the Hexagon SDK qprintf suites. Needs functestlib.sh,
# lib_diag.sh and lib_fastrpc.sh. Callers set SDK_DIR, APP_DIR, EXAMPLE,
# EXAMPLE_ARGS, SKEL_NAME, FARF_MASK, TIMEOUT, SUCCESS_PATTERN,
# QPRINTF_PATTERN and RESULT_DIR before calling.
#
# No image ships the Hexagon SDK examples. The example tree comes from the
# path the user pushed to the target (SDK_DIR, --sdk-dir) or from the top
# directory of the CI-staged hexagon-sdk-examples.tar.gz (APP_DIR, --app-dir):
# <top>/<example>/<example>, lib<example>.so and lib<example>_skel.so (or
# hexagon_v<NN>/lib<example>_skel.so per Hexagon architecture). Nothing is
# downloaded here.
HQ_PAYLOAD_FILE="hexagon-sdk-examples.tar.gz"

# hq_usage_payload: the payload options of every qprintf runner usage text.
hq_usage_payload() {
    cat <<EOF
  --sdk-dir DIR        Hexagon SDK example tree pushed to the target (DIR/<example>/<example>)
  --app-dir DIR        top directory of the CI-staged $HQ_PAYLOAD_FILE (APP_FALLBACK_DIR),
                       used without --sdk-dir
EOF
}

# hq_prepare
# Locate the example through fastrpc_payload_prepare, export the FastRPC
# runtime env and write the FARF mask file into RESULT_DIR (the payload tree
# may be read-only). Sets EXAMPLE_BIN, EXAMPLE_DIR and FARF_FILE.
# Returns 0 when ready, 1 when no payload is provided (SKIP) and 2 when the
# given payload or the FARF file is unusable (FAIL), with HQ_PREP_REASON set.
hq_prepare() {
    HQ_PREP_REASON=""
    [ -n "$SKEL_NAME" ] || SKEL_NAME="lib${EXAMPLE}_skel.so"
    fastrpc_payload_prepare "$EXAMPLE/$EXAMPLE" "" "" "$RESULT_DIR" "$SDK_DIR" "$APP_DIR"
    case $? in
        0) ;;
        1)
            HQ_PREP_REASON="Hexagon SDK example $EXAMPLE not provided ($FASTRPC_PAYLOAD_REASON): push the example tree and pass --sdk-dir (YAML SDK_DIR), or stage $HQ_PAYLOAD_FILE through APP_FALLBACK_DIR; no image ships the SDK examples"
            return 1
            ;;
        2)
            HQ_PREP_REASON="--sdk-dir: $FASTRPC_PAYLOAD_REASON (expected DIR/$EXAMPLE/$EXAMPLE)"
            return 2
            ;;
        *)
            HQ_PREP_REASON="Hexagon SDK example payload unusable: $FASTRPC_PAYLOAD_REASON"
            return 2
            ;;
    esac
    EXAMPLE_BIN="$FASTRPC_APP_BIN"
    EXAMPLE_DIR="$FASTRPC_APP_DIR"
    log_info "payload: binary=$EXAMPLE_BIN source=$FASTRPC_APP_SOURCE skel=$SKEL_NAME"
    fastrpc_setup_runtime_layout
    FARF_FILE="$RESULT_DIR/$EXAMPLE.farf"
    if ! printf '%s\n' "$FARF_MASK" >"$FARF_FILE"; then
        FARF_FILE=""
        HQ_PREP_REASON="cannot write the FARF mask file $RESULT_DIR/$EXAMPLE.farf"
        return 2
    fi
    log_info "runtime FARF mask $FARF_MASK written to $FARF_FILE"
    return 0
}

# hq_skel_dir DOMAIN_ID: the skeleton directory hq_targets selected for the domain.
hq_skel_dir() {
    awk -v d="$1" '$1 == d { print $3; exit }' "$RESULT_DIR/targets.txt" 2>/dev/null
}

# hq_cleanup: remove the FARF mask file written by hq_prepare.
hq_cleanup() {
    if [ -n "${FARF_FILE:-}" ] && [ -f "$FARF_FILE" ]; then
        rm -f "$FARF_FILE"
    fi
}

# hq_dsp_lines: filter stdin to the lines libadsprpc relays from the DSP.
# adspmsgd prints the DSP's runtime FARF output as "adsprpc:<msg>" (syslog
# with USE_SYSLOG, else stdout) or "adsprpc: <file>:<line>:..."; libadsprpc's
# own HLOS lines are "ADSPRPC: ..." on stdout, "<file>:<line>: ..." in syslog
# or "adsprpc:apps:..." and do not count.
hq_dsp_lines() {
    awk '{
        i = index($0, "adsprpc:")
        if (i == 0) next
        rest = substr($0, i + 8)
        sub(/^ /, "", rest)
        if (rest == "" || rest ~ /^apps:/) next
        print
    }'
}

# hq_run_one TAG DOMAIN_ID PD
# Run the example once and judge that run: exit status, the success line,
# the qprintf lines its DSP side relayed (hq_dsp_lines matching
# QPRINTF_PATTERN, from the client's own output and the journal lines of its
# own PID), the kernel log window of the run (fastrpc_kernel_window_check) and
# the domain's remoteproc state afterwards. Overlapping runs do not credit
# each other's lines. Evidence: $RESULT_DIR/TAG.log, TAG.journal, TAG.dsp and
# TAG.kfaults/. Sets HQ_REASON and HQ_COUNT.
# Returns: 0 pass, 1 fail, 2 the DSP log relay cannot be observed here (no
# journalctl and nothing relayed on the client's output).
hq_run_one() {
    hq_tag="$1"
    hq_out="$RESULT_DIR/$hq_tag.log"
    hq_jlog="$RESULT_DIR/$hq_tag.journal"
    hq_pidf="$RESULT_DIR/$hq_tag.pid"
    hq_args=$(printf '%s' "$EXAMPLE_ARGS" | sed -e "s/@DOMAIN@/$2/g" -e "s/@PD@/$3/g")
    hq_journal=0
    hq_cursor=""
    if command -v journalctl >/dev/null 2>&1; then
        hq_journal=1
        hq_cursor=$(journalctl --no-pager -n 0 --show-cursor 2>/dev/null | sed -n 's/^-- cursor: //p' | head -n 1)
    fi
    HQ_COUNT=0
    hq_skel=$(hq_skel_dir "$2")
    hq_kmark=$(kernel_log_mark 2>/dev/null) || hq_kmark=""
    rm -f "$hq_pidf"
    # The FARF mask file is looked up on the DSP library path, so RESULT_DIR joins it.
    log_info "$hq_tag: $EXAMPLE_BIN $hq_args skel_dir=${hq_skel:-none} farf_dir=$RESULT_DIR"
    (
        fastrpc_payload_env "$EXAMPLE_DIR" "$hq_skel"
        fastrpc_payload_env "" "$RESULT_DIR"
        cd "$EXAMPLE_DIR" || exit 127
        # The client replaces this shell, so the PID it writes is the client's.
        # shellcheck disable=SC2016,SC2086
        run_with_managed_timeout "$TIMEOUT" "$RESULT_DIR" "$hq_tag" sh -c 'echo "$$" >"$1"; shift; exec "$@"' hq-client "$hq_pidf" "$EXAMPLE_BIN" $hq_args
    ) <"/dev/null" >"$hq_out" 2>&1
    hq_rc=$?
    hq_pid=$(cat "$hq_pidf" 2>/dev/null)
    : >"$hq_jlog"
    if [ "$hq_journal" -eq 1 ] && [ -n "$hq_pid" ]; then
        if [ -n "$hq_cursor" ]; then
            journalctl --no-pager -o cat --after-cursor "$hq_cursor" "_PID=$hq_pid" >"$hq_jlog" 2>/dev/null
        else
            journalctl --no-pager -o cat -b "_PID=$hq_pid" >"$hq_jlog" 2>/dev/null
        fi
    fi
    hq_state=$(fastrpc_remoteproc_domain_state "$2" 2>/dev/null | head -n 1 | cut -d '|' -f 1)
    hq_kwhy=$(fastrpc_kernel_window_check "$hq_kmark" "$2" "$RESULT_DIR/$hq_tag.kfaults" "$EXAMPLE $hq_tag")
    hq_krc=$?
    if [ "$hq_rc" -ne 0 ]; then
        sed -n '1,40p' "$hq_out"
        HQ_REASON="$EXAMPLE exited rc=$hq_rc (124 is timeout $TIMEOUT s), output $hq_out"
        [ "$hq_krc" -eq 0 ] || HQ_REASON="$HQ_REASON; $hq_kwhy"
        return 1
    fi
    if [ "$hq_krc" -ne 0 ]; then
        HQ_REASON="$hq_kwhy"
        return 1
    fi
    case "${hq_state:-unknown}" in
        running|attached|unknown) ;;
        *)
            HQ_REASON="remoteproc of $(domain_to_name "$2") is '$hq_state' after the run"
            return 1
            ;;
    esac
    if ! grep -E -q "$SUCCESS_PATTERN" "$hq_out"; then
        sed -n '1,40p' "$hq_out"
        HQ_REASON="exit 0 but no success line matching '$SUCCESS_PATTERN' in $hq_out"
        return 1
    fi
    cat "$hq_out" "$hq_jlog" | hq_dsp_lines | grep -E "$QPRINTF_PATTERN" >"$RESULT_DIR/$hq_tag.dsp" 2>/dev/null
    HQ_COUNT=$(wc -l <"$RESULT_DIR/$hq_tag.dsp" | tr -d ' ')
    log_info "$hq_tag: $HQ_COUNT DSP-relayed qprintf line(s) (client pid ${hq_pid:-unknown}, pattern '$QPRINTF_PATTERN', need $MIN_QPRINTF_LINES); first:"
    sed -n '1,8p' "$RESULT_DIR/$hq_tag.dsp"
    if [ "$HQ_COUNT" -lt "$MIN_QPRINTF_LINES" ]; then
        if [ "$hq_journal" -eq 0 ] && ! hq_dsp_lines <"$hq_out" | grep -q .; then
            HQ_REASON="DSP log relay not observable: no journalctl for the client's syslog and no adsprpc: line on its output"
            return 2
        fi
        sed -n '1,40p' "$hq_out"
        HQ_REASON="only $HQ_COUNT DSP-relayed qprintf lines (adsprpc: lines matching '$QPRINTF_PATTERN') from client pid ${hq_pid:-unknown} on its output or in its journal, need $MIN_QPRINTF_LINES"
        return 1
    fi
    HQ_REASON="example passed, $HQ_COUNT DSP-relayed qprintf lines, kernel log clean, remoteproc ${hq_state:-unknown}"
    return 0
}

# hq_targets
# Print "DOMAIN_ID PD SKEL_DIR" for each runnable domain/PD combination whose
# DSP has a skeleton in the payload, one per line, and keep the list in
# RESULT_DIR/targets.txt. Domains without one are listed with the reason in
# RESULT_DIR/noskel.txt.
hq_targets() {
    : >"$RESULT_DIR/targets.txt"
    : >"$RESULT_DIR/noskel.txt"
    for hq_dom in $(resolve_domains_to_test); do
        fastrpc_domain_endpoint_available "$hq_dom" || continue
        fastrpc_domain_ready "$hq_dom" >&2 || continue
        if ! fastrpc_select_skel_dir "$EXAMPLE_DIR" "$SKEL_NAME" "$hq_dom" "$RESULT_DIR"; then
            printf '%s %s\n' "$(domain_to_name "$hq_dom")" "$FASTRPC_SKEL_REASON" >>"$RESULT_DIR/noskel.txt"
            continue
        fi
        echo "[INFO] $(domain_to_name "$hq_dom"): skel_dir=$FASTRPC_SKEL_DIR skel_arch=$FASTRPC_SKEL_ARCH dsp_arch=${FASTRPC_DSP_ARCH:-unknown} arch_source=${FASTRPC_DSP_ARCH_SOURCE:-none}" >&2
        for hq_pd in $(effective_pds_for_domain "$hq_dom"); do
            printf '%s %s %s\n' "$hq_dom" "$hq_pd" "$FASTRPC_SKEL_DIR" >>"$RESULT_DIR/targets.txt"
        done
    done
    cat "$RESULT_DIR/targets.txt"
}

# hq_no_targets_verdict
# End the test when hq_targets found nothing: FAIL when runnable domains were
# dropped only because the payload has no skeleton for their DSP, else SKIP.
hq_no_targets_verdict() {
    if [ -s "$RESULT_DIR/noskel.txt" ]; then
        test_result_finish FAIL "the provided payload has no DSP skeleton usable on any runnable domain: $(tr '\n' ';' <"$RESULT_DIR/noskel.txt")"
    fi
    test_result_finish SKIP "no runnable FastRPC domain/PD (healthcheck, else remoteproc running plus /dev/fastrpc-* endpoint)"
}
