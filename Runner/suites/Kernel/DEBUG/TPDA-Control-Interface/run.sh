#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# Validate the TPDA sysfs control interface on one TPDM to TPDA route:
# trigger and channel options store and read back as booleans and reject
# non-numeric input; the SYNC counter rejects values above its 12-bit range;
# flush requests and the SYNC registers are refused while the TPDA is idle;
# the SYNC mode and count set before enabling are programmed into hardware
# on enable, a zero count programs the maximum; global and port flush
# requests complete while the route is enabled, and the route still
# delivers TPDM test data with every trigger option set. The original
# settings are restored. Only one route is exercised, because enabling
# TPDMs route after route has reset some SoCs.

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

TESTNAME="TPDA-Control-Interface"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1
# shellcheck disable=SC2034 # Consumed by check_dependencies.
CHECK_DEPS_RECOVER=0
CS_ROOT="/sys/bus/coresight/devices"

TPDM_SEL=""
SYNC_COUNT=256
FLUSH_TIMEOUT=2
# Boolean trigger and channel options of the TPDA, stored as !!value.
TRIG_ATTRS="freq_ts_enable trig_freq_enable trig_flag_ts_enable trig_async_enable cmbchan_mode"
# Attributes only accessible while the TPDA is enabled on a path.
ACTIVE_ATTRS="global_flush_req port_flush_req syncr_mode syncr_count"
# TPDA_SYNCR_COUNT_MASK, GENMASK(11, 0).
SYNC_COUNT_MAX=4095

usage() {
    cat <<EOF
Usage: $0 [options]

  --tpdm NAME         Enable the route of this TPDM, named by its CoreSight
                      device (tpdm3) or device-tree node (tpdm@4003000).
                      Default: the first route with a readable sink.
  --sync-count N      SYNC count programmed before the first enable, 1 to
                      $((SYNC_COUNT_MAX - 1)) (default $SYNC_COUNT)
  --flush-timeout S   Seconds a flush request may take to complete (default $FLUSH_TIMEOUT)
EOF
}
while [ "$#" -gt 0 ]; do
    case "$1" in
        --tpdm|--sync-count|--flush-timeout)
            [ "$#" -ge 2 ] || test_result_finish FAIL "$1 needs a value"
            case "$1" in
                --tpdm) TPDM_SEL=$2 ;;
                --sync-count) SYNC_COUNT=$2 ;;
                --flush-timeout) FLUSH_TIMEOUT=$2 ;;
            esac
            shift 2
            ;;
        --help|-h)
            usage
            exit 0
            ;;
        *) test_result_finish FAIL "Unsupported option: $1, see --help" ;;
    esac
done
case "$TPDM_SEL" in
    *[!A-Za-z0-9@,._-]*) test_result_finish FAIL "--tpdm must be a CoreSight device or DT node name, got '$TPDM_SEL'" ;;
esac
case "$SYNC_COUNT" in
    ''|*[!0-9]*) test_result_finish FAIL "--sync-count must be a number, got '$SYNC_COUNT'" ;;
esac
if [ "$SYNC_COUNT" -lt 1 ] || [ "$SYNC_COUNT" -ge "$SYNC_COUNT_MAX" ]; then
    test_result_finish FAIL "--sync-count must be 1 to $((SYNC_COUNT_MAX - 1)), got $SYNC_COUNT"
fi
case "$FLUSH_TIMEOUT" in
    ''|*[!0-9]*|0) test_result_finish FAIL "--flush-timeout must be a positive number of seconds, got '$FLUSH_TIMEOUT'" ;;
esac

coresight_log_environment
log_info "Parameters: tpdm=${TPDM_SEL:-first route} sync_count=$SYNC_COUNT sync_count_max=$SYNC_COUNT_MAX flush_timeout=${FLUSH_TIMEOUT}s integration_test_writes=$CORESIGHT_TPDM_TEST_WRITES min_bytes_per_write=$CORESIGHT_TPDM_TEST_BYTES_PER_WRITE"
# shellcheck disable=SC2034 # Read by coresight_write: log every sysfs write.
CORESIGHT_WRITE_LOG=1
if ! CHECK_DEPS_NO_EXIT=1 check_dependencies awk od cat readlink wc sort sed; then
    test_result_finish SKIP "Image-provided utilities for TPDA validation are unavailable (awk od cat readlink wc sort sed)"
fi
if [ ! -d "$CS_ROOT" ]; then
    reason=$(coresight_bus_absent_reason)
    case $? in
        1) test_result_finish FAIL "$reason" ;;
        *) test_result_finish SKIP "$reason" ;;
    esac
fi
[ "$(id -u)" -eq 0 ] || test_result_finish SKIP "Enabling TPDM sources needs root"
dt_list_compatible_nodes '(^|[[:space:]])qcom,coresight-tpda([[:space:]]|$)' regex >/dev/null 2>&1 ||
    test_result_finish SKIP "The runtime device tree has no enabled qcom,coresight-tpda node, this SoC has no TPDA"
# Leave tracing someone else started untouched. The SYNC settings are only
# programmed on the first enable of a TPDA, so the whole bus must be idle.
busy=""
for flag in "$CS_ROOT"/*/enable_source "$CS_ROOT"/*/enable_sink; do
    [ -e "$flag" ] || continue
    [ "$(cat "$flag" 2>/dev/null)" = 0 ] || busy="$busy ${flag#"$CS_ROOT"/}"
done
[ -z "$busy" ] ||
    test_result_finish SKIP "CoreSight tracing is already active ($busy), existing tracing is left untouched"

OUT_DIR=$(test_create_run_directory "$PWD/results/$TESTNAME") ||
    test_result_finish FAIL "Cannot create evidence under CWD=$PWD"
log_info "Evidence: $OUT_DIR"
ERR="$OUT_DIR/errno.txt"

# A TPDA driver built as a module is not always loaded at boot. It is
# unloaded again by the cleanup.
set -- "$CS_ROOT"/tpda*
if [ ! -e "$1" ]; then
    if ! coresight_module_load coresight-tpda CONFIG_CORESIGHT_TPDA "$OUT_DIR/module-load.txt"; then
        test_result_finish FAIL "The device tree has enabled TPDA nodes but no TPDA is registered: $(cat "$OUT_DIR/module-load.txt")"
    fi
    if [ -n "${CORESIGHT_LOADED_MODULES:-}" ]; then
        log_info "Loaded the coresight-tpda module, no TPDA was registered at boot"
        # Replaced by the full cleanup once the route is chosen.
        trap 'coresight_module_unload || true' 0
    fi
    set -- "$CS_ROOT"/tpda*
    if [ ! -e "$1" ]; then
        coresight_module_unload || true
        test_result_finish FAIL "The device tree has enabled TPDA nodes but none registered on the CoreSight bus, even with the coresight-tpda driver loaded"
    fi
fi

tpda_devs=""
for dev in "$CS_ROOT"/tpda*; do
    tpda_devs="$tpda_devs ${dev##*/}"
done
coresight_tpdm_tnoc_routes "$CS_ROOT" "$tpda_devs" >"$OUT_DIR/candidates.txt"
[ -s "$OUT_DIR/candidates.txt" ] ||
    test_result_finish SKIP "No TPDM with an integration_test control is connected to a TPDA input, the TPDA cannot be enabled"
routes=$(awk '{ printf "%s(%s) %s; ", $1, $3, $2 }' "$OUT_DIR/candidates.txt")
log_info "TPDM to TPDA routes: $routes"
if [ -n "$TPDM_SEL" ]; then
    awk -v want="$TPDM_SEL" '$1 == want || $3 == want' "$OUT_DIR/candidates.txt" >"$OUT_DIR/selected.txt"
    [ -s "$OUT_DIR/selected.txt" ] ||
        test_result_finish FAIL "--tpdm $TPDM_SEL is not a TPDM with an integration_test control feeding a TPDA, choose one of: $routes"
    mv "$OUT_DIR/selected.txt" "$OUT_DIR/candidates.txt"
fi
SRC=""
while read -r src tpda _; do
    sink=$(coresight_find_sink "$CS_ROOT/$tpda" /dev "") || continue
    SRC=$src
    TPDA=$tpda
    SINK=$sink
    break
done <"$OUT_DIR/candidates.txt"
[ -n "$SRC" ] || test_result_finish SKIP "No TPDM to TPDA route reaches a readable trace sink"
TD="$CS_ROOT/$TPDA"
log_info "Route: $SRC -> $TPDA -> ${SINK##*/}"
for dev in "$SRC" "$TPDA" "${SINK##*/}"; do
    coresight_log_device "$CS_ROOT" "$dev"
done

missing=""
present=0
for attr in $TRIG_ATTRS $ACTIVE_ATTRS; do
    if [ -e "$TD/$attr" ]; then
        present=$((present + 1))
    else
        missing="$missing $attr"
    fi
done
log_info "$TPDA control attributes present: $present of $(printf '%s\n' "$TRIG_ATTRS $ACTIVE_ATTRS" | wc -w | tr -d ' ')${missing:+, missing:$missing}"
[ "$present" -gt 0 ] ||
    test_result_finish SKIP "$TPDA exports none of the TPDA control attributes ($TRIG_ATTRS $ACTIVE_ATTRS), the kernel predates the interface"
[ -z "$missing" ] ||
    test_result_finish FAIL "$TPDA exports only part of the TPDA control interface, missing:$missing"

# Original option values, restored by the cleanup. The SYNC settings are
# unreadable while the TPDA is idle and are captured on the first enable.
: >"$OUT_DIR/saved.txt"
for attr in $TRIG_ATTRS; do
    v=$(sysfs_attr_read_logged "$TD/$attr" "$ERR") || test_result_finish FAIL "$TPDA/$attr is unreadable while the TPDA is idle"
    printf '%s %s\n' "$attr" "$v" >>"$OUT_DIR/saved.txt"
done
SAVED_SYNC_MODE=""
SAVED_SYNC_COUNT=""

ROUTE_ON=0
# route_off
# Disable the TPDM source, then deselect the sink, when this test enabled
# them.
route_off() {
    [ "$ROUTE_ON" -eq 1 ] || return 0
    ROUTE_ON=0
    ro_rc=0
    coresight_write "$CS_ROOT/$SRC/enable_source" 0 || ro_rc=1
    coresight_write "$SINK/enable_sink" 0 || ro_rc=1
    return "$ro_rc"
}

# route_on
# Select the sink and enable the TPDM source, so the TPDA is on the path.
route_on() {
    ROUTE_ON=1
    coresight_write "$SINK/enable_sink" 1 && coresight_write "$CS_ROOT/$SRC/enable_source" 1
}

# cleanup
# Release the route, drain the sink and restore the saved option values.
# Runs once: test_result_finish calls it and the exit trap would call it
# again after the TPDA module, and so its attributes, may be gone.
CLEANUP_DONE=0
cleanup() {
    [ "$CLEANUP_DONE" -eq 0 ] || return 0
    CLEANUP_DONE=1
    cleanup_rc=0
    route_off || cleanup_rc=1
    coresight_sink_drain "$SINK" /dev "$OUT_DIR"
    while read -r c_attr c_val; do
        sysfs_attr_write_logged "$TD/$c_attr" "$c_val" "$ERR" || cleanup_rc=1
    done <"$OUT_DIR/saved.txt"
    [ -z "$SAVED_SYNC_MODE" ] || sysfs_attr_write_logged "$TD/syncr_mode" "$SAVED_SYNC_MODE" "$ERR" || cleanup_rc=1
    [ -z "$SAVED_SYNC_COUNT" ] || sysfs_attr_write_logged "$TD/syncr_count" "$SAVED_SYNC_COUNT" "$ERR" || cleanup_rc=1
    coresight_module_unload || log_warn "The coresight-tpda module loaded by this test is still in use"
    if [ "$cleanup_rc" -eq 0 ]; then
        log_info "Cleanup: route released, options restored to $(tr '\n' ' ' <"$OUT_DIR/saved.txt")syncr_mode ${SAVED_SYNC_MODE:-untouched} syncr_count ${SAVED_SYNC_COUNT:-untouched}"
    fi
    if [ "$cleanup_rc" -ne 0 ]; then
        log_fail "The TPDA route or its option values could not be restored, see $OUT_DIR/saved.txt"
        printf '%s FAIL\n' "$TESTNAME" >"$RES_FILE"
    fi
    return "$cleanup_rc"
}
# shellcheck disable=SC2034 # Consumed by shared finalization.
TEST_RESULT_CLEANUP=cleanup
trap cleanup 0
trap 'test_result_finish FAIL "TPDA control interface validation interrupted, inspect $OUT_DIR"' HUP INT TERM
LOG_MARK=$(kernel_log_mark || printf '0\n')

# expect_rejected <description> read|write <attr> [value]
# Record PASS when the access is refused with EINVAL (or an unnamed error)
# and FAIL when it succeeds or is refused for another reason.
expect_rejected() {
    er_desc=$1
    er_file="$TD/$3"
    if [ "$2" = read ]; then
        er_got=$(sysfs_attr_read_logged "$er_file" "$ERR") &&
            { test_result_record FAIL "$TPDA/$3 $er_desc: read returned '$er_got', expected EINVAL"; return; }
    else
        sysfs_attr_write_logged "$er_file" "$4" "$ERR" &&
            { test_result_record FAIL "$TPDA/$3 $er_desc: writing '$4' was accepted, expected EINVAL"; return; }
    fi
    er_err=$(cat "$ERR" 2>/dev/null)
    er_what=$2
    [ "$2" = read ] || er_what="write of '$4'"
    case "$er_err" in
        *"Invalid argument"*|*"I/O error"*|*"write error"*|'')
            test_result_record PASS "$TPDA/$3 $er_desc: $er_what refused (${er_err:-error})"
            ;;
        *)
            test_result_record FAIL "$TPDA/$3 $er_desc: $er_what refused with '$er_err', expected EINVAL"
            ;;
    esac
}

# flush_completes <attr> <value> <done-value>
# Write a flush request and wait up to FLUSH_TIMEOUT seconds for the
# attribute to read <done-value>. Print the last value read.
flush_completes() {
    sysfs_attr_write_logged "$TD/$1" "$2" "$ERR" || { printf 'write refused: %s\n' "$(cat "$ERR")"; return 1; }
    fc_end=$(( $(get_monotonic_seconds) + FLUSH_TIMEOUT ))
    while :; do
        fc_v=$(sysfs_attr_read_logged "$TD/$1" "$ERR") || fc_v=unreadable
        if [ "$fc_v" = "$3" ]; then
            printf '%s\n' "$fc_v"
            return 0
        fi
        [ "$(get_monotonic_seconds)" -lt "$fc_end" ] || break
        sleep 0.1 2>/dev/null || sleep 1
    done
    printf '%s\n' "$fc_v"
    return 1
}

# 1. Boolean options while the TPDA is idle.
for attr in $TRIG_ATTRS; do
    bad=""
    for pair in 1:1 0:0 2:1 0x10:1 0:0; do
        v=${pair%%:*}
        want=${pair#*:}
        if ! sysfs_attr_write_logged "$TD/$attr" "$v" "$ERR"; then
            bad="writing $v was refused ($(cat "$ERR"))"
            break
        fi
        got=$(sysfs_attr_read_logged "$TD/$attr" "$ERR") || got=unreadable
        if [ "$got" != "$want" ]; then
            bad="writing $v reads back '$got', expected $want"
            break
        fi
    done
    if [ -n "$bad" ]; then
        test_result_record FAIL "$TPDA/$attr: $bad"
    else
        test_result_record PASS "$TPDA/$attr stores booleans: 1, 0, 2 and 0x10 read back 1, 0, 1 and 1"
    fi
    sysfs_attr_write_logged "$TD/$attr" 1 "$ERR" || true
    expect_rejected "with non-numeric input" write "$attr" enable
    got=$(sysfs_attr_read_logged "$TD/$attr" "$ERR") || got=unreadable
    [ "$got" = 1 ] ||
        test_result_record FAIL "$TPDA/$attr reads '$got' after a refused write, the stored value 1 changed"
    sysfs_attr_write_logged "$TD/$attr" 0 "$ERR" || true
done

# 2. Range checks and idle refusals.
expect_rejected "above the 12-bit range" write syncr_count $((SYNC_COUNT_MAX + 1))
expect_rejected "with non-numeric input" write syncr_count count
expect_rejected "with non-numeric input" write syncr_mode mode
for attr in $ACTIVE_ATTRS; do
    expect_rejected "while the TPDA is idle" read "$attr"
done
expect_rejected "while the TPDA is idle" write global_flush_req 1
expect_rejected "while the TPDA is idle" write port_flush_req 1

# 3. The SYNC registers become readable once the TPDA is on an enabled
# path; their values are kept for the cleanup. A count of the maximum is
# what the driver programs for a stored 0, so 0 is restored for it.
if ! route_on; then
    test_result_finish FAIL "The route $SRC -> $TPDA -> ${SINK##*/} could not be enabled"
fi
SAVED_SYNC_MODE=$(sysfs_attr_read_logged "$TD/syncr_mode" "$ERR") || SAVED_SYNC_MODE=""
SAVED_SYNC_COUNT=$(sysfs_attr_read_logged "$TD/syncr_count" "$ERR") || SAVED_SYNC_COUNT=""
case "$SAVED_SYNC_MODE:$SAVED_SYNC_COUNT" in
    [01]:[0-9]*)
        test_result_record PASS "$TPDA SYNC registers are readable while enabled: mode $SAVED_SYNC_MODE, count $SAVED_SYNC_COUNT"
        [ "$SAVED_SYNC_COUNT" != "$SYNC_COUNT_MAX" ] || SAVED_SYNC_COUNT=0
        ;;
    *)
        test_result_record FAIL "$TPDA SYNC registers are not readable while enabled: mode '$SAVED_SYNC_MODE', count '$SAVED_SYNC_COUNT' ($(cat "$ERR"))"
        SAVED_SYNC_MODE=0
        SAVED_SYNC_COUNT=0
        ;;
esac
route_off || test_result_record FAIL "The route $SRC -> $TPDA -> ${SINK##*/} could not be disabled"

# 4. SYNC settings stored while idle are programmed on enable, then flush
# requests complete.
sysfs_attr_write_logged "$TD/syncr_mode" 0 "$ERR" || test_result_record FAIL "$TPDA/syncr_mode refused 0 while idle ($(cat "$ERR"))"
sysfs_attr_write_logged "$TD/syncr_count" "$SYNC_COUNT" "$ERR" ||
    test_result_record FAIL "$TPDA/syncr_count refused $SYNC_COUNT while idle ($(cat "$ERR"))"
if ! route_on; then
    test_result_finish FAIL "The route $SRC -> $TPDA -> ${SINK##*/} could not be enabled"
fi
mode=$(sysfs_attr_read_logged "$TD/syncr_mode" "$ERR") || mode=unreadable
count=$(sysfs_attr_read_logged "$TD/syncr_count" "$ERR") || count=unreadable
if [ "$mode" = 0 ] && [ "$count" = "$SYNC_COUNT" ]; then
    test_result_record PASS "$TPDA programmed SYNC mode 0 and count $SYNC_COUNT, set before enabling, into hardware on enable"
else
    test_result_record FAIL "$TPDA SYNC registers read mode '$mode' count '$count' after enable, expected 0 and $SYNC_COUNT as set before enabling"
fi
expect_rejected "while enabled, with 0" write global_flush_req 0
expect_rejected "while enabled, with 0" write port_flush_req 0
if last=$(flush_completes global_flush_req 1 0); then
    test_result_record PASS "$TPDA global flush request completed and cleared within ${FLUSH_TIMEOUT} s"
else
    test_result_record FAIL "$TPDA global flush request did not complete within ${FLUSH_TIMEOUT} s, global_flush_req reads '$last'"
fi
if port=$(coresight_in_port "$TD" "$SRC"); then
    bit=$(printf '0x%x' $((1 << port)))
    if last=$(flush_completes port_flush_req "$bit" 0x0); then
        test_result_record PASS "$TPDA port $port ($SRC) flush request $bit completed and cleared within ${FLUSH_TIMEOUT} s"
    else
        test_result_record FAIL "$TPDA port $port ($SRC) flush request $bit did not complete within ${FLUSH_TIMEOUT} s, port_flush_req reads '$last'"
    fi
else
    test_result_record FAIL "$TPDA has no connections/in:<port> link to $SRC, the input port for a port flush is unknown"
fi
route_off || test_result_record FAIL "The route $SRC -> $TPDA -> ${SINK##*/} could not be disabled"
for attr in syncr_mode syncr_count; do
    expect_rejected "after the route is disabled again" read "$attr"
done

# 5. A count of 0 programs the maximum, SYNC mode 1 is programmed.
sysfs_attr_write_logged "$TD/syncr_mode" 1 "$ERR" || test_result_record FAIL "$TPDA/syncr_mode refused 1 while idle ($(cat "$ERR"))"
sysfs_attr_write_logged "$TD/syncr_count" 0 "$ERR" || test_result_record FAIL "$TPDA/syncr_count refused 0 while idle ($(cat "$ERR"))"
if route_on; then
    mode=$(sysfs_attr_read_logged "$TD/syncr_mode" "$ERR") || mode=unreadable
    count=$(sysfs_attr_read_logged "$TD/syncr_count" "$ERR") || count=unreadable
    if [ "$mode" = 1 ] && [ "$count" = "$SYNC_COUNT_MAX" ]; then
        test_result_record PASS "$TPDA programmed SYNC mode 1 and, for count 0, the maximum count $SYNC_COUNT_MAX on enable"
    else
        test_result_record FAIL "$TPDA SYNC registers read mode '$mode' count '$count' after enable with mode 1 and count 0, expected 1 and $SYNC_COUNT_MAX"
    fi
else
    test_result_record FAIL "The route $SRC -> $TPDA -> ${SINK##*/} could not be enabled a second time"
fi
route_off || test_result_record FAIL "The route $SRC -> $TPDA -> ${SINK##*/} could not be disabled"
sysfs_attr_write_logged "$TD/syncr_mode" 0 "$ERR" || true

# 6. TPDM test data still reaches the sink with every option set.
for attr in $TRIG_ATTRS; do
    sysfs_attr_write_logged "$TD/$attr" 1 "$ERR" || test_result_record FAIL "$TPDA/$attr refused 1 before the capture ($(cat "$ERR"))"
done
MIN_DELTA=$((CORESIGHT_TPDM_TEST_WRITES * CORESIGHT_TPDM_TEST_BYTES_PER_WRITE))
found=$(coresight_tpdm_grown_id "$CS_ROOT" /dev "$CS_ROOT/$SRC" "$SINK" "$OUT_DIR/options-on" "$MIN_DELTA")
rc=$?
coresight_log_tpdm_grown options-on "$OUT_DIR/options-on"
case $rc in
    0)
        read -r mode id test_bytes ctl_bytes <<EOF
$found
EOF
        test_result_record PASS "With every TPDA trigger and channel option set, TPDM $SRC test data (integration_test=$mode) reached ${SINK##*/} under trace ID $id ($test_bytes bytes, control $ctl_bytes)"
        ;;
    3)
        test_result_record FAIL "With every TPDA trigger and channel option set, no single trace ID grew by at least $MIN_DELTA bytes in ${SINK##*/} ($(tr '\n' ' ' <"$OUT_DIR/options-on/tried.txt")); check the route alone with TPDA-TPDM-Trace-Capture, see $OUT_DIR/options-on"
        ;;
    *)
        test_result_record FAIL "Capture with every TPDA option set: $(cat "$OUT_DIR/options-on/reason.txt" 2>/dev/null || printf 'route busy or failed'), see $OUT_DIR/options-on"
        ;;
esac
coresight_sink_drain "$SINK" /dev "$OUT_DIR"

if kernel_log_since "$LOG_MARK" "$OUT_DIR/kernel-during-test.log"; then
    if coresight_kernel_faults "$OUT_DIR/kernel-during-test.log" "$OUT_DIR/kernel-faults.log" "$OUT_DIR/kernel-known-issues.log"; then
        coresight_log_faults "$OUT_DIR/kernel-faults.log"
        test_result_record FAIL "Kernel logged trace path errors during the test, see $OUT_DIR/kernel-faults.log: $(head -n 1 "$OUT_DIR/kernel-faults.log")"
    fi
else
    log_warn "Kernel log is unavailable, trace driver messages during the test were not checked"
fi
test_result_finish
