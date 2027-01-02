#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
#
# Check the default target is active, the standard targets activated in order and are configured After= each other, and that the critical-chain times are parent-ordered and match the unit ActiveEnter timestamps

SCRIPT_DIR="$(
    cd "$(dirname "$0")" || exit 1
    pwd
)"

TESTNAME="Systemd_Boot_Order_Target_Validation"
RES_FILE="$SCRIPT_DIR/${TESTNAME}.res"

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
    echo "[ERROR] Could not find init_env, starting at $SCRIPT_DIR" >&2
    echo "$TESTNAME FAIL" >"$RES_FILE"
    exit 0
fi

if [ -z "${__INIT_ENV_LOADED:-}" ]; then
    # shellcheck disable=SC1090
    . "$INIT_ENV"
    __INIT_ENV_LOADED=1
fi

# shellcheck disable=SC1091
. "$TOOLS/functestlib.sh"
# shellcheck disable=SC1091
. "$TOOLS/lib_systemd_boot.sh"

test_result_init "$TESTNAME" "$RES_FILE" || exit 1

BOOT_TO="${BOOT_TO:-180}"
EVID="$SCRIPT_DIR/results/$TESTNAME"

usage() {
    cat <<USAGE
Usage: $0 [--boot-timeout S] [--help]

  --boot-timeout S  Bounded wait for is-system-running to report running or
                    degraded, 1 to 1800 (default $BOOT_TO, env BOOT_TO)

USAGE
}

while [ "$#" -gt 0 ]; do
    case "$1" in
        --boot-timeout)
            [ "$#" -ge 2 ] || sdb_usage_error "--boot-timeout needs a value"
            BOOT_TO="$2"
            shift 2
            ;;
        -h|--help)
            usage
            exit 0
            ;;
        *)
            usage
            sdb_usage_error "unknown option: $1"
            ;;
    esac
done

if ! sdb_is_uint "$BOOT_TO" || [ "$BOOT_TO" -lt 1 ] || [ "$BOOT_TO" -gt 1800 ]; then
    sdb_usage_error "--boot-timeout must be 1 to 1800, got '$BOOT_TO'"
fi

on_signal() {
    test_result_record FAIL "interrupted"
    test_result_finish
}
trap on_signal HUP INT TERM

log_info "Starting $TESTNAME (boot-timeout=${BOOT_TO}s)"
ensure_reasonable_clock || log_warn "System clock is not plausible; the unit timestamps checked are monotonic"
wait_for_time_sync || log_info "System clock not synchronized; the unit timestamps checked are monotonic"
sdb_begin "$BOOT_TO" "$EVID"

sdb_default_target "$EVID"
if [ -z "$DEFAULT_TARGET" ]; then
    test_result_record FAIL "systemctl get-default printed no target: $(head -n 2 "$EVID/get-default.txt" | tr '\n' ';')"
    test_result_finish
fi

if ! sdb_take "$EVID" target; then
    test_result_record FAIL "systemctl list-units/show produced no unit timestamps"
    test_result_finish
fi

# 1. the default target (resolved through its alias) is active
sdb_prop "$EVID" ActiveState "$DEFAULT_TARGET"
def_state=$SDB_PROP
sdb_prop "$EVID" ActiveEnterTimestampMonotonic "$DEFAULT_TARGET"
def_aem=$SDB_PROP
log_info "$DEFAULT_TARGET ActiveState=$def_state ActiveEnterTimestampMonotonic=$def_aem"
if [ "$def_state" = active ] && sdb_is_uint "$def_aem" && [ "$def_aem" -gt 0 ]; then
    test_result_record PASS "default target $DEFAULT_TARGET is active since ${def_aem}us"
else
    test_result_record FAIL "default target $DEFAULT_TARGET not active: state='$def_state' ActiveEnter='$def_aem'"
fi

# 2. activation order of the standard targets
sdb_judge_targets "target ordering"

# 3. the unit files encode the order: basic After sysinit, multi-user After basic
for pair in basic.target:sysinit.target multi-user.target:basic.target; do
    cur=${pair%%:*}
    prev=${pair##*:}
    afters=$(awk -F '\t' -v u="$cur" '$1 == u { print $3; exit }' "$SDB_TABLE")
    echo "[config] $cur After=$afters"
    case " $afters " in
        *" $prev "*) test_result_record PASS "$cur is configured After=$prev" ;;
        *) test_result_record FAIL "$cur has no After=$prev (After=$afters)" ;;
    esac
done

# 4. critical-chain text against unit timestamps
sdb_run "$EVID/critical-chain.txt" systemd-analyze critical-chain --no-pager
cc_rc=$?
sdb_show_report critical-chain "$EVID/critical-chain.txt" 30
if [ "$cc_rc" -ne 0 ]; then
    test_result_record FAIL "systemd-analyze critical-chain exited $cc_rc: $(tail -n 3 "$EVID/critical-chain.txt" | tr '\n' ';')"
else
    sdb_chain_ms <"$EVID/critical-chain.txt" >"$EVID/chain-ms.txt"
    sed 's/^/    chain: /' "$EVID/chain-ms.txt" | head -n 30
    sdb_chain_check "$EVID/chain-ms.txt" "$SDB_TABLE" "$EVID/chain-check.txt"
    cc_chk=$?
    sed 's/^/    /' "$EVID/chain-check.txt"
    case "$cc_chk" in
        0) test_result_record PASS "critical-chain times are parent-ordered and match unit timestamps ($(tail -n 1 "$EVID/chain-check.txt"))" ;;
        1) test_result_record FAIL "critical-chain inconsistent: $(grep -m 1 '^VIOLATION' "$EVID/chain-check.txt")" ;;
        *) test_result_record FAIL "critical-chain printed no unit with an @ time (see output above)" ;;
    esac
fi

test_result_finish
