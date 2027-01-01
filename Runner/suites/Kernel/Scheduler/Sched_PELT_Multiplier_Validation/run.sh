#!/bin/sh

# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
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
. "$TOOLS/lib_sched_pelt.sh"
# shellcheck disable=SC1091
. "$TOOLS/lib_sched_pelt_mult.sh"

VALUES="1 2 4"
INVALID="3 0 abc"
HOLD_SECONDS=3
READS=5

usage() {
    echo "Usage: $0 [--values \"1 2 4\"] [--invalid \"3 0 abc\"] [--hold-seconds N] [--reads N]"
}

# parse_args <arguments...>
parse_args() {
    while [ "$#" -gt 0 ]; do
        case "$1" in
            --help|-h) usage; exit 0 ;;
            --values|--invalid|--hold-seconds|--reads)
                [ "$#" -ge 2 ] || test_result_finish FAIL "option $1 needs a value"
                case "$1" in
                    --values) VALUES="$2" ;;
                    --invalid) INVALID="$2" ;;
                    --hold-seconds) HOLD_SECONDS="$2" ;;
                    *) READS="$2" ;;
                esac
                shift 2
                ;;
            *)
                usage
                test_result_finish FAIL "Unsupported option: $1"
                ;;
        esac
    done
}

pmult_init Sched_PELT_Multiplier_Validation
parse_args "$@"
pelt_need_uint --hold-seconds "$HOLD_SECONDS" 1
pelt_need_uint --reads "$READS" 1
[ -n "$VALUES" ] || test_result_finish FAIL "--values is empty: nothing to validate"
pelt_outdir
pmult_detect
ensure_reasonable_clock
wait_for_time_sync || log_info "time sync not available; durations use the monotonic clock"
log_info "Selection: valid values='$VALUES' invalid values='$INVALID' hold=${HOLD_SECONDS}s reads=$READS"
pelt_dmesg_baseline "$OUT_DIR/dmesg-before"

if [ "$PMULT_RUNTIME" -eq 1 ]; then
    # Case 1: every valid value is accepted and reads back.
    last_ok=""
    for v in $VALUES; do
        if pmult_set "$v"; then
            test_result_record PASS "multiplier $v accepted and read back as $PMULT_READ"
            last_ok="$v"
        else
            test_result_record FAIL "multiplier $v not accepted: readback '$PMULT_READ' (expected $v)"
        fi
    done

    # Case 2: invalid values are rejected and leave the last valid value intact.
    if [ -z "$last_ok" ]; then
        test_result_record FAIL "invalid-value rejection not judged: none of '$VALUES' was accepted"
    else
        pmult_set "$last_ok" >/dev/null 2>&1
        for bad in $INVALID; do
            pmult_write "$bad"
            log_info "invalid write '$bad': valid value before was $last_ok"
            if [ "$PMULT_WRC" -eq 0 ]; then
                test_result_record FAIL "invalid multiplier '$bad' accepted with rc 0 (readback $PMULT_READ)"
            elif [ "$PMULT_READ" != "$last_ok" ]; then
                test_result_record FAIL "invalid multiplier '$bad' rejected rc=$PMULT_WRC but the value changed from $last_ok to '$PMULT_READ'"
            else
                test_result_record PASS "invalid multiplier '$bad' rejected (rc=$PMULT_WRC), value stays $last_ok"
            fi
        done
    fi
else
    # Read-only boot parameter: the value is fixed for this boot.
    last_ok="$PMULT_ORIG"
    log_info "read-only interface: runtime write, invalid-value and restore cases do not apply; checking the booted value against '$VALUES' and the command line"

    # Case R1: the booted value is one the kernel accepts.
    case " $VALUES " in
        *" $PMULT_ORIG "*) test_result_record PASS "booted multiplier $PMULT_ORIG is one of '$VALUES'" ;;
        *) test_result_record FAIL "booted multiplier $PMULT_ORIG at $PMULT_PATH is not one of '$VALUES'" ;;
    esac

    # Case R2: it matches the command line (the kernel keeps 1 when the token
    # is absent or not an accepted value).
    want=1
    if [ "$PMULT_CMDLINE_SET" -eq 1 ]; then
        case " $VALUES " in
            *" $PMULT_CMDLINE "*) want="$PMULT_CMDLINE" ;;
        esac
    fi
    log_info "command line: set=$PMULT_CMDLINE_SET token='$PMULT_CMDLINE' expected booted value $want"
    if [ "$PMULT_ORIG" = "$want" ]; then
        test_result_record PASS "booted multiplier $PMULT_ORIG matches the command line ($PMULT_CMDLINE_NAME='$PMULT_CMDLINE', set=$PMULT_CMDLINE_SET)"
    else
        test_result_record FAIL "booted multiplier $PMULT_ORIG does not match the command line: expected $want ($PMULT_CMDLINE_NAME='$PMULT_CMDLINE', set=$PMULT_CMDLINE_SET)"
    fi

    # Case R3: a runtime write is refused and the value stays.
    probe=""
    for v in $VALUES; do
        [ "$v" = "$PMULT_ORIG" ] || { probe="$v"; break; }
    done
    [ -n "$probe" ] || probe="$PMULT_ORIG"
    pmult_write "$probe"
    if [ "$PMULT_READ" != "$PMULT_ORIG" ]; then
        # shellcheck disable=SC2034 # Read by pmult_cleanup.
        PMULT_CHANGED=1
        test_result_record FAIL "read-only $PMULT_PATH (mode ${PMULT_MODE:-unknown}) changed from $PMULT_ORIG to '$PMULT_READ' on a runtime write of $probe (rc=$PMULT_WRC)"
    elif [ "$PMULT_WRC" -eq 0 ]; then
        test_result_record FAIL "read-only $PMULT_PATH (mode ${PMULT_MODE:-unknown}) accepted a runtime write of $probe with rc 0 (value stays $PMULT_ORIG)"
    else
        test_result_record PASS "runtime write of $probe refused (rc=$PMULT_WRC${PMULT_WERR:+, $PMULT_WERR}), value stays $PMULT_ORIG"
    fi
fi

# Case 3: the value persists over time and under a CPU-bound load.
if [ -n "$last_ok" ]; then
    [ "$PMULT_RUNTIME" -ne 1 ] || pmult_set "$last_ok" >/dev/null 2>&1
    (while :; do :; done) &
    bg=$!
    PELT_BG_PIDS="$PELT_BG_PIDS $bg"
    log_info "persistence: busy loop pid $bg for ${HOLD_SECONDS}s, $READS reads"
    r=0
    bad_reads=0
    while [ "$r" -lt "$READS" ]; do
        r=$((r + 1))
        sleep "$HOLD_SECONDS"
        cur=$(cat "$PMULT_PATH" 2>/dev/null)
        log_info "persistence read $r/$READS: $cur (expected $last_ok)"
        [ "$cur" = "$last_ok" ] || bad_reads=$((bad_reads + 1))
    done
    kill "$bg" 2>/dev/null
    wait "$bg" 2>/dev/null
    if [ "$bad_reads" -eq 0 ]; then
        test_result_record PASS "multiplier $last_ok persisted over $READS reads x ${HOLD_SECONDS}s under CPU load"
    else
        test_result_record FAIL "multiplier changed in $bad_reads of $READS reads while held at $last_ok"
    fi
fi

# Case 4: the original value can be written back.
if [ "$PMULT_RUNTIME" -eq 1 ]; then
    if pmult_set "$PMULT_ORIG"; then
        pmult_restored
        test_result_record PASS "original multiplier $PMULT_ORIG restored and read back"
    else
        test_result_record FAIL "cannot restore original multiplier $PMULT_ORIG (readback '$PMULT_READ')"
    fi
fi

pelt_dmesg_check "after tunable cases" "$OUT_DIR/dmesg-after"
test_result_finish
