#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause

SCRIPT_DIR="$(CDPATH='' cd "$(dirname "$0")" && pwd)" || exit 1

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
    exit 1
fi

if [ -z "${__INIT_ENV_LOADED:-}" ]; then
    # shellcheck disable=SC1090
    . "$INIT_ENV"
    __INIT_ENV_LOADED=1
fi

# shellcheck disable=SC1090
. "$INIT_ENV"

# shellcheck disable=SC1091
. "$TOOLS/functestlib.sh"
# shellcheck disable=SC1091
. "$TOOLS/lib_systemctl_unit.sh"

TESTNAME="Systemctl_Enable_Disable_Concurrency"
RES_FILE="$PWD/${TESTNAME}.res"
RESULTS_DIR="$PWD/results/$TESTNAME"
CTL_TIMEOUT=20
WORKERS=4
test_result_init "$TESTNAME" "$RES_FILE" || exit 1
runner_install_bounded_timeout_cleanup
# shellcheck disable=SC2034 # read by test_result_finalize
TEST_RESULT_CLEANUP=scu_cleanup

usage() {
    cat <<'USAGE'
Usage: ./run.sh [options]
  --workers N   overlapping clients, one unit each, 2-32 (default 4)
  --ctl-timeout SEC   deadline of every systemctl call, 1-600 (default 20)
  -h, --help          show this help
USAGE
}

bad_option() {
    log_error "$1"
    usage >&2
    test_result_finish FAIL "$1"
}

need_value() {
    [ "$2" -ge 2 ] || bad_option "option $1 needs a value"
}

while [ $# -gt 0 ]; do
    case "$1" in
        --workers)
            need_value "$1" "$#"
            WORKERS=$2
            shift 2
            ;;
        --ctl-timeout)
            need_value "$1" "$#"
            CTL_TIMEOUT=$2
            shift 2
            ;;
        -h|--help)
            usage
            exit 0
            ;;
        *)
            bad_option "unknown option: $1"
            ;;
    esac
done

scu_uint_ok "$CTL_TIMEOUT" 1 600 || bad_option "--ctl-timeout must be 1-600, got '$CTL_TIMEOUT'"
scu_uint_ok "$WORKERS" 2 32 || bad_option "--workers must be 2-32, got '$WORKERS'"
log_info "Test: $TESTNAME on $(uname -n 2>/dev/null) kernel $(uname -r 2>/dev/null); systemctl: $(command -v systemctl 2>/dev/null)"
log_info "Parameters: ctl-timeout=$CTL_TIMEOUT workers=$WORKERS"

if ! scu_setup "$RESULTS_DIR" "$CTL_TIMEOUT"; then
    test_result_finish FAIL "cannot create the evidence directory $RESULTS_DIR"
fi
if ! scu_preflight; then
    test_result_finish SKIP "$SCU_SKIP_REASON"
fi
log_info "systemd: $(systemctl --version 2>/dev/null | head -n 1)"

WORK="$RESULTS_DIR/workers"
mkdir -p "$WORK" || test_result_finish FAIL "cannot create $WORK"
scu_new_unit_set() {
    nu_i=1
    while [ "$nu_i" -le "$WORKERS" ]; do
        scu_new_unit conc
        printf '%s\n' "$SCU_UNIT" > "$WORK/unit.$nu_i"
        scu_write_unit "$SCU_UNIT" "$SCU_UNIT_DIR" install || test_result_finish FAIL "cannot write $SCU_UNIT_DIR/$SCU_UNIT"
        nu_i=$((nu_i + 1))
    done
    scu_ctl daemon-reload
    scu_check_rc "daemon-reload after creating $WORKERS units" ok || test_result_finish FAIL "daemon-reload failed"
}

# worker <idx> <up|down|reload>: runs in a background subshell with its own
# output files, writes "ok" or the failure reason to $WORK/res.<idx>.
worker() {
    w_idx=$1
    w_op=$2
    SCU_OUT="$WORK/out.$w_idx"
    # shellcheck disable=SC2034 # read by scu_ctl
    SCU_LOG="$WORK/calls.$w_idx.log"
    : > "$SCU_OUT"
    w_n=0
    while [ ! -e "$WORK/go" ] && [ "$w_n" -lt 100 ]; do
        sleep 0.1 2>/dev/null || sleep 1
        w_n=$((w_n + 1))
    done
    case "$w_op" in
        up|down)
            read -r w_unit < "$WORK/unit.$w_idx"
            if [ "$w_op" = up ]; then
                scu_ctl enable ${SCU_SCOPE:+"$SCU_SCOPE"} --now "$w_unit"
            else
                scu_ctl disable ${SCU_SCOPE:+"$SCU_SCOPE"} --now "$w_unit"
            fi
            ;;
        reload)
            scu_ctl daemon-reload && scu_ctl daemon-reload && scu_ctl daemon-reload
            ;;
    esac
    if [ "$SCU_TIMED_OUT" -eq 1 ]; then
        echo "worker $w_idx $w_op: systemctl exceeded its ${SCU_CTL_TIMEOUT}s deadline" > "$WORK/res.$w_idx"
        return 1
    fi
    if [ "$SCU_RC" -ne 0 ]; then
        echo "worker $w_idx $w_op: rc=$SCU_RC: $(scu_oneline)" > "$WORK/res.$w_idx"
        return 1
    fi
    echo ok > "$WORK/res.$w_idx"
    return 0
}

# run_phase <label> <idx:op>...: start every worker, release them together and
# wait for each PID.
run_phase() {
    rp_label=$1
    shift
    rm -f "$WORK/go" "$WORK"/res.*
    rp_pids=""
    for rp_spec in "$@"; do
        ( worker "${rp_spec%%:*}" "${rp_spec#*:}" ) &
        rp_pids="$rp_pids $!:${rp_spec%%:*}:${rp_spec#*:}"
    done
    log_info "Phase $rp_label: $# overlapping clients: $*"
    : > "$WORK/go"
    for rp_p in $rp_pids; do
        rp_pid=${rp_p%%:*}
        rp_rest=${rp_p#*:}
        wait "$rp_pid"
        rp_rc=$?
        if [ "$rp_rc" -ne 0 ]; then
            test_result_record FAIL "phase $rp_label client ${rp_rest} (pid $rp_pid) exited $rp_rc: $(cat "$WORK/res.${rp_rest%%:*}" 2>/dev/null)"
        else
            test_result_record PASS "phase $rp_label client ${rp_rest} (pid $rp_pid) ok"
        fi
    done
}

# check_set <up|down> <first> <last> <label>
check_set() {
    cs_i=$2
    while [ "$cs_i" -le "$3" ]; do
        read -r cs_unit < "$WORK/unit.$cs_i"
        if [ "$1" = up ]; then
            scu_expect_enabled "$cs_unit" "$SCU_ENABLED_STATE" "$4 unit $cs_i"
            scu_expect_active "$cs_unit" active running "$4 unit $cs_i"
            scu_expect_link "$cs_unit" "$SCU_UNIT_DIR" present "$4 unit $cs_i"
        else
            scu_expect_enabled "$cs_unit" disabled "$4 unit $cs_i"
            scu_expect_active "$cs_unit" inactive dead "$4 unit $cs_i"
            scu_expect_link "$cs_unit" "$SCU_UNIT_DIR" absent "$4 unit $cs_i"
        fi
        cs_i=$((cs_i + 1))
    done
}

scu_new_unit_set
HALF=$((WORKERS / 2))
ALL=""
i=1
while [ "$i" -le "$WORKERS" ]; do
    ALL="$ALL $i:up"
    i=$((i + 1))
done
# shellcheck disable=SC2086 # word splitting builds the argument list
run_phase A-enable-all $ALL "$((WORKERS + 1)):reload"
check_set up 1 "$WORKERS" "after A"

DOWN1=""
i=1
while [ "$i" -le "$HALF" ]; do
    DOWN1="$DOWN1 $i:down"
    i=$((i + 1))
done
# shellcheck disable=SC2086
run_phase B-disable-half $DOWN1
check_set down 1 "$HALF" "after B (disabled half)"
check_set up "$((HALF + 1))" "$WORKERS" "after B (untouched half keeps its state)"

MIX=""
i=1
while [ "$i" -le "$HALF" ]; do
    MIX="$MIX $i:up"
    i=$((i + 1))
done
while [ "$i" -le "$WORKERS" ]; do
    MIX="$MIX $i:down"
    i=$((i + 1))
done
# shellcheck disable=SC2086
run_phase C-opposite-ops $MIX
check_set up 1 "$HALF" "after C (re-enabled half)"
check_set down "$((HALF + 1))" "$WORKERS" "after C (disabled half)"

DOWN2=""
i=1
while [ "$i" -le "$HALF" ]; do
    DOWN2="$DOWN2 $i:down"
    i=$((i + 1))
done
# shellcheck disable=SC2086
run_phase D-disable-rest $DOWN2
check_set down 1 "$WORKERS" "after D"
log_info "Per-client call logs are under $WORK"

test_result_finish
