#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# Sched_Uclamp_ABI_Validation: the sched_setattr() utilization clamp ABI.
# Out-of-range requests, a minimum above the maximum (also against the
# current clamp of the side not given) and clamps in a struct sched_attr
# smaller than SCHED_ATTR_SIZE_VER1 fail with EINVAL and leave the clamps
# unchanged; the full range, equal clamps, resets (-1) and a request by pid
# from another task are accepted and read back by sched_getattr(). A case
# with a setup request must read the setup clamps back before its request;
# as a non-root user without CAP_SYS_NICE a request for another user's task
# fails with EPERM.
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

# Only source once (idempotent)
# NOTE: We intentionally **do not export** any new vars. They stay local to this shell.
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
. "$TOOLS/lib_sched.sh"

TESTNAME="Sched_Uclamp_ABI_Validation"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
EOPNOTSUPP=95
CASES_MIN=12

usage() {
    cat <<EOF
Usage: $0

A child task sends boundary and invalid utilization clamp requests to itself
through sched_setattr() and reads each result back with sched_getattr() and
/proc/self/sched (Runner/utils/sched_load_client.py uclamp-abi); the client
then sets the child's clamps by pid. The child runs as SCHED_OTHER. Each
case must return its expected errno: EINVAL (EPERM for another user's task
when not root) with the clamps unchanged, or success with the requested
clamps read back. A case with a setup request must read the setup clamps
back first. No privilege is needed. The first accepted request enables
the kernel's uclamp static key until the next boot.
EOF
}

case "${1:-}" in
    --help|-h)
        usage
        exit 0
        ;;
esac

test_result_init "$TESTNAME" "$RES_FILE" || exit 1
trap 'test_result_finish FAIL "$TESTNAME interrupted by signal"' HUP INT TERM

if [ "$#" -gt 0 ]; then
    usage
    test_result_finish FAIL "invalid command line option: $*, this test takes none"
fi
# Seed the wall clock before the first step, so the evidence directory name
# and the console timestamps are not 1970; nothing here is timed.
CLOCK_BEFORE=$(date -u '+%Y-%m-%d %H:%M:%S UTC' 2>/dev/null)
ensure_reasonable_clock || log_warn "System clock is still before 2020 (no usable RTC or kernel build time)"
log_info "Clock: before seeding ${CLOCK_BEFORE:-unreadable}, now $(date -u '+%Y-%m-%d %H:%M:%S UTC' 2>/dev/null)"
OUT_DIR=$(test_create_run_directory "$PWD/results/$TESTNAME") ||
    test_result_finish FAIL "cannot create the evidence directory under $PWD/results/$TESTNAME"
log_info "Evidence: $OUT_DIR"

command -v python3 >/dev/null 2>&1 ||
    test_result_finish SKIP "python3 is not available: the clamp requests (Runner/utils/sched_load_client.py) use the sched_setattr() and sched_getattr() syscalls"
kcfg_y=0
if kcfg=$(kernel_config_value CONFIG_UCLAMP_TASK 2>/dev/null); then
    [ "$kcfg" != "CONFIG_UCLAMP_TASK=y" ] || kcfg_y=1
else
    kcfg="CONFIG_UCLAMP_TASK not in a readable kernel config"
fi
log_info "Kernel $(uname -r), $kcfg"
for k in sched_util_clamp_min sched_util_clamp_max; do
    v=$(read_first_line "/proc/sys/kernel/$k" 2>/dev/null)
    log_info "$k=${v:-absent} (limits the effective clamps, not the requests checked here)"
done
log_info "The first accepted clamp request enables the uclamp static key (sched_uclamp_used), which stays on until the next boot: the run queue clamp accounting runs from then on"

out="$OUT_DIR/abi.txt"
# A pending NTP step lands before the requests (console timestamps only).
wait_for_time_sync || log_info "System clock is not synchronized; nothing in this test is timed"
sched_load_client_run 40 "$out" "$OUT_DIR/abi.err" uclamp-abi
rc=$?
log_file_with_label ABI "$out"
pl=$(grep '^ABI-POLICY ' "$out")
if [ -n "$pl" ] && { [ "$(system_resource_field "$pl" policy)" != 0 ] || [ "$(system_resource_field "$pl" errno)" != 0 ]; }; then
    test_result_record FAIL "the clamp client could not run its child as SCHED_OTHER (policy $(system_resource_field "$pl" policy), errno $(system_resource_field "$pl" errno)): an RT child resets uclamp.min to sched_util_clamp_min_rt_default"
fi
uns=$(grep '^ABI-UNSUPPORTED ' "$out")
if [ -n "$uns" ]; then
    if [ "$(system_resource_field "$uns" errno)" = "$EOPNOTSUPP" ] && [ "$kcfg_y" = 1 ]; then
        test_result_finish FAIL "sched_setattr() rejects utilization clamps with EOPNOTSUPP although the kernel config has CONFIG_UCLAMP_TASK=y: the uclamp syscall interface is broken"
    fi
    if [ "$(system_resource_field "$uns" errno)" = "$EOPNOTSUPP" ]; then
        test_result_finish SKIP "sched_setattr() rejects utilization clamps with EOPNOTSUPP: the kernel has no CONFIG_UCLAMP_TASK ($kcfg)"
    fi
    test_result_finish FAIL "a clamp reset (-1/-1) of the task itself failed with errno $(system_resource_field "$uns" errno) ($(system_resource_field "$uns" errname)), expected success"
fi
if [ "$rc" -ne 0 ]; then
    log_file_tail_with_label CLIENT-ERR "$OUT_DIR/abi.err" 5
    test_result_record FAIL "the clamp client failed (exit $rc): $(read_last_line "$OUT_DIR/abi.err")"
fi

cases=0
while IFS= read -r a; do
    [ -n "$a" ] || continue
    cases=$((cases + 1))
    c=$(system_resource_field "$a" case)
    e=$(system_resource_field "$a" errno)
    en=$(system_resource_field "$a" errname)
    want_e=$(system_resource_field "$a" expect)
    setup=$(system_resource_field "$a" setup)
    before=$(system_resource_field "$a" before)
    after=$(system_resource_field "$a" after)
    want=$(system_resource_field "$a" want)
    eff=$(system_resource_field "$a" eff)
    if [ -n "$setup" ] && [ "$setup" != - ] && [ "$before" != "$setup" ]; then
        test_result_record FAIL "$c: setup not applied: sched_getattr() reads $before after the setup request, expected $setup, so the case cannot test its request (errno $e ($en), after $after)"
    elif [ "$want_e" = OK ]; then
        if [ "$e" != 0 ]; then
            test_result_record FAIL "$c: sched_setattr() failed with errno $e ($en), expected success; clamps $before -> $after"
        elif [ "$after" != "$want" ]; then
            test_result_record FAIL "$c: accepted, but sched_getattr() reads $after, expected $want (before $before)"
        else
            test_result_record PASS "$c: accepted, clamps $before -> $after (effective $eff)"
        fi
    elif [ "$en" != "$want_e" ]; then
        test_result_record FAIL "$c: sched_setattr() returned errno $e ($en), expected $want_e; clamps $before -> $after"
    elif [ "$after" != "$before" ]; then
        test_result_record FAIL "$c: $want_e as expected, but the clamps changed $before -> $after"
    else
        test_result_record PASS "$c: $want_e, clamps unchanged ($after)"
    fi
done <<CASES_EOF
$(grep '^ABI ' "$out")
CASES_EOF

[ "$cases" -ge "$CASES_MIN" ] ||
    test_result_record FAIL "the client reported $cases ABI cases, expected $CASES_MIN (see $out and $OUT_DIR/abi.err)"
test_result_finish
