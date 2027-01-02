#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
#
# Objective: after boot, check that systemd-analyze critical-chain and blame
# succeed, that every unit that ran honoured its After= dependencies, and that
# sysinit.target, basic.target and the default target activated in that order.

SCRIPT_DIR="$(
    cd "$(dirname "$0")" || exit 1
    pwd
)"

TESTNAME="Systemd_Boot_Order_Validation"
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
fi

# critical-chain: exit 0 and names the default target
sdb_run "$EVID/critical-chain.txt" systemd-analyze critical-chain --no-pager
cc_rc=$?
sdb_show_report critical-chain "$EVID/critical-chain.txt" 30
if [ "$cc_rc" -ne 0 ]; then
    test_result_record FAIL "systemd-analyze critical-chain exited $cc_rc: $(tail -n 3 "$EVID/critical-chain.txt" | tr '\n' ';')"
elif [ -n "$DEFAULT_TARGET" ] && ! grep -q -F "$DEFAULT_TARGET" "$EVID/critical-chain.txt"; then
    test_result_record FAIL "critical-chain output does not name the default target $DEFAULT_TARGET"
else
    test_result_record PASS "critical-chain exit 0 and names ${DEFAULT_TARGET}"
fi

# blame: exit 0 and lists units
sdb_run "$EVID/blame.txt" systemd-analyze blame --no-pager
bl_rc=$?
sdb_show_report blame "$EVID/blame.txt" 10
bl_units=$(grep -c -E '\.(service|mount|socket|target|path|timer|swap)[[:space:]]*$' "$EVID/blame.txt")
if [ "$bl_rc" -ne 0 ]; then
    test_result_record FAIL "systemd-analyze blame exited $bl_rc: $(tail -n 3 "$EVID/blame.txt" | tr '\n' ';')"
elif [ "$bl_units" -lt 1 ]; then
    test_result_record FAIL "systemd-analyze blame listed no unit (exit 0, ${bl_units} unit lines)"
else
    test_result_record PASS "blame exit 0 with $bl_units unit(s)"
fi

if ! sdb_take "$EVID" boot; then
    test_result_record FAIL "systemctl list-units/show produced no unit timestamps"
    test_result_finish
fi
log_info "Snapshot: $(awk 'END { print NR }' "$SDB_TABLE") unit(s) in $SDB_TABLE"
sdb_judge_order "unit ordering"
sdb_judge_targets "target ordering"

test_result_finish
