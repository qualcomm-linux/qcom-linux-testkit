#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# Repeatedly switch vm.compaction_proactiveness between 0, 20 and 100 and
# verify, every iteration, the readback, that the kcompactd threads keep their
# pids and that no compaction-related kernel fault appears.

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
. "$TOOLS/lib_vm_compaction.sh"

TESTNAME="VM_Compaction_Proactiveness_Stability"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1

ITERATIONS=30
ORIG=""

usage() {
    cat <<USAGE
Usage: $0 [--iterations N] [--help]

  --iterations   Rounds of 0 -> 100 -> 20 transitions, 1..10000 (default $ITERATIONS).
USAGE
}

restore_value() {
    if [ -n "$ORIG" ]; then
        if vmc_write_value "$ORIG"; then
            log_info "Restored compaction_proactiveness to $ORIG"
        else
            log_warn "Could not restore compaction_proactiveness to $ORIG"
        fi
        ORIG=""
    fi
    return 0
}
# shellcheck disable=SC2034 # Consumed by shared finalization.
TEST_RESULT_CLEANUP=restore_value
trap restore_value 0
trap 'test_result_finish FAIL "Compaction proactiveness stability interrupted"' HUP INT TERM

while [ "$#" -gt 0 ]; do
    case "$1" in
        --iterations)
            [ "$#" -ge 2 ] || test_result_finish FAIL "--iterations needs a value"
            ITERATIONS=$2
            shift 2
            ;;
        --help|-h) usage; exit 0 ;;
        *) test_result_finish FAIL "Unsupported option: $1, see --help" ;;
    esac
done

# Seed the wall clock before the first step so the console timestamps
# are real; every duration below stays on the monotonic clock.
ensure_reasonable_clock || log_warn "System clock is still before 2020; durations stay monotonic"
wait_for_time_sync || log_info "System clock is not synchronized; durations stay monotonic"

if ! is_unsigned_number "$ITERATIONS" || [ "$ITERATIONS" -lt 1 ] || [ "$ITERATIONS" -gt 10000 ]; then
    test_result_finish FAIL "--iterations must be an integer 1..10000, got '$ITERATIONS'"
fi

vmc_common_checks
case $? in
    0) ;;
    2) test_result_finish SKIP "$VMC_REASON" ;;
    *) test_result_finish FAIL "$VMC_REASON" ;;
esac
if [ ! -w "$VMC_SYSCTL_DIR/compaction_proactiveness" ]; then
    test_result_finish SKIP "$VMC_SYSCTL_DIR/compaction_proactiveness is not writable by uid $(id -u 2>/dev/null), run as root"
fi

ORIG=$(vmc_read_value)
PIDS0=$(vmc_kcompactd_pids)
if [ -z "$PIDS0" ]; then
    test_result_finish FAIL "No kcompactd[0-9]* thread under $VMC_PROC_DIR although compaction_proactiveness exists"
fi
log_info "Original value $ORIG, iterations $ITERATIONS, kcompactd: $(printf '%s' "$PIDS0" | tr '\n' ' ')"
MARK=$(vmc_dmesg_mark)
FDS0=$(vmc_fd_count)

i=1
bad=""
while [ "$i" -le "$ITERATIONS" ] && [ -z "$bad" ]; do
    for v in 0 100 20; do
        if ! vmc_write_value "$v"; then
            bad="iteration $i: write $v failed"
            break
        fi
        back=$(vmc_read_value)
        if [ "$back" != "$v" ]; then
            bad="iteration $i: wrote $v, read back '$back'"
            break
        fi
    done
    if [ -z "$bad" ] && [ "$(vmc_kcompactd_pids)" != "$PIDS0" ]; then
        bad="iteration $i: kcompactd threads changed from '$PIDS0' to '$(vmc_kcompactd_pids | tr '\n' ' ')'"
    fi
    if [ -z "$bad" ] && [ $((i % 10)) -eq 0 ]; then
        log_info "iteration $i/$ITERATIONS ok: $(vmc_snapshot now)"
    fi
    i=$((i + 1))
done
if [ -n "$bad" ]; then
    test_result_record FAIL "$bad"
else
    test_result_record PASS "$ITERATIONS rounds of 0/100/20 transitions read back and kcompactd pids unchanged"
fi

FDS1=$(vmc_fd_count)
if [ "$FDS1" -le "$FDS0" ]; then
    test_result_record PASS "Open file descriptors $FDS0 -> $FDS1"
else
    test_result_record FAIL "Open file descriptors grew $FDS0 -> $FDS1 over $ITERATIONS rounds"
fi
if FAULTS=$(vmc_dmesg_faults "$MARK"); then
    test_result_record FAIL "Kernel fault naming compaction during the run: $FAULTS"
else
    test_result_record PASS "No compaction-related kernel fault during the run"
fi
test_result_finish
