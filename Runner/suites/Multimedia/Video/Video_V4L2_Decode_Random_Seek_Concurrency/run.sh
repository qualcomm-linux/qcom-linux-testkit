#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause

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
. "$TOOLS/lib_pkg_provider.sh"
# shellcheck disable=SC1091
. "$TOOLS/lib_video.sh"
# shellcheck disable=SC1091
. "$TOOLS/lib_video_seek.sh"

TESTNAME="Video_V4L2_Decode_Random_Seek_Concurrency"
RES_FILE="$PWD/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1

vseek_defaults
vseek_parse_args "$@"
vseek_setup
# shellcheck disable=SC2034 # Read by test_result_finalize.
TEST_RESULT_CLEANUP=vseek_cleanup
trap vseek_interrupted HUP INT TERM

# run_worker <slot> <codec> <idr|random>: one decoder instance with its own
# codec, plan, seed and directory. Runs in the background and writes
# worker-<slot>.rc.
# shellcheck disable=SC2034 # VS_SLOT and VS_CODEC are read by lib_video_seek.sh.
run_worker() {
    VS_SLOT=$1
    VS_CODEC=$2
    if ! vseek_prepare_codec "$2"; then
        echo "SKIP $VS_SKIP" >"$OUT_DIR/worker-$1.rc"
    elif ! vseek_baseline; then
        echo "FAIL plain decode of $VS_STREAM failed, no seek was attempted: $VS_WHY" >"$OUT_DIR/worker-$1.rc"
    elif ! vseek_plan "w$1" "$3" "$SEEK_COUNT" "$((SEED + $1))"; then
        echo "FAIL cannot build the $3 seek plan seed=$((SEED + $1))" >"$OUT_DIR/worker-$1.rc"
    elif vseek_seek_case "w$1" "$3" "$VS_DIR/w$1.plan"; then
        echo PASS >"$OUT_DIR/worker-$1.rc"
    else
        echo "FAIL $VS_WHY" >"$OUT_DIR/worker-$1.rc"
    fi
}

# shellcheck disable=SC2086 # CODECS is a word list.
set -- $CODECS
[ "$#" -gt 0 ] || test_result_finish FAIL "--codecs is empty"
slot=0
pids=""
while [ "$slot" -lt "$WORKERS" ]; do
    # Rotate over the codecs and alternate IDR and random seeks so the
    # instances differ.
    codec=$(printf '%s\n' "$CODECS" | awk -v n="$((slot % $# + 1))" '{ print $n }')
    kind=idr
    [ $((slot % 2)) -eq 0 ] || kind=random
    rm -f "${OUT_DIR:?}/worker-$slot.rc"
    log_info "Starting worker $slot codec=$codec seeks=$kind seed=$((SEED + slot))"
    run_worker "$slot" "$codec" "$kind" >"$OUT_DIR/worker-$slot.out" 2>&1 &
    pids="$pids $!"
    VSEEK_PIDS=$pids
    slot=$((slot + 1))
done
for pid in $pids; do
    wait "$pid" || true
done
# shellcheck disable=SC2034 # Read by vseek_cleanup.
VSEEK_PIDS=""
slot=0
passed=0
while [ "$slot" -lt "$WORKERS" ]; do
    log_file_tail_with_label "WORKER-$slot" "$OUT_DIR/worker-$slot.out" 60
    res=$(cat "$OUT_DIR/worker-$slot.rc" 2>/dev/null || echo "FAIL worker produced no result")
    case "$res" in
        PASS)
            test_result_record PASS "worker $slot finished with verified seeks while $((WORKERS - 1)) other instance(s) ran"
            passed=$((passed + 1))
            ;;
        SKIP*)
            test_result_record SKIP "worker $slot: ${res#SKIP }"
            ;;
        *)
            test_result_record FAIL "worker $slot overlapped with $((WORKERS - 1)) other instance(s): ${res#FAIL }"
            ;;
    esac
    slot=$((slot + 1))
done
[ "$passed" -gt 0 ] || test_result_finish_skip_unless_failed "No concurrent worker could run, see the per-worker SKIP lines"
vseek_kernel_gate concurrency
test_result_finish
