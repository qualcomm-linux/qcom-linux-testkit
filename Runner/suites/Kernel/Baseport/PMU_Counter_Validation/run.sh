#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# Functional validation of the Arm PMU through perf_event_open: counting,
# time accounting, disable/reset/enable, exclude_kernel, error paths and
# per-CPU counting on every online CPU.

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

TESTNAME="PMU_Counter_Validation"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1
# shellcheck disable=SC2034 # Consumed by check_dependencies.
CHECK_DEPS_RECOVER=0

LOOPS=2000000
MIN_COUNT=100000
PMU_ROOT=${PMU_ROOT:-/sys/bus/event_source/devices}

usage() {
    cat <<EOF
Usage: $0 [options]

  --loops N       Busy-loop iterations per measurement (default $LOOPS)
  --min-count N   Minimum cycle/instruction count expected (default $MIN_COUNT)
EOF
}

trap 'test_result_finish FAIL "interrupted"' HUP INT TERM

while [ "$#" -gt 0 ]; do
    case "$1" in
        --loops|--min-count)
            [ "$#" -ge 2 ] || test_result_finish FAIL "$1 needs a value"
            case "$2" in
                ''|*[!0-9]*) test_result_finish FAIL "$1 must be a positive number, got '$2'" ;;
            esac
            if [ "$2" -eq 0 ] 2>/dev/null; then
                test_result_finish FAIL "$1 must be greater than 0, got '$2'"
            fi
            if [ "$1" = "--loops" ]; then
                LOOPS=$2
            else
                MIN_COUNT=$2
            fi
            shift 2
            ;;
        --help|-h)
            usage
            exit 0
            ;;
        *)
            test_result_finish FAIL "Unsupported option: $1, see --help"
            ;;
    esac
done

if ! CHECK_DEPS_NO_EXIT=1 check_dependencies python3 uname grep; then
    test_result_finish SKIP "python3 is not available for the perf_event_open client"
fi
[ "$(uname -m)" = "aarch64" ] ||
    test_result_finish SKIP "Arm PMU validation applies to arm64, this machine is $(uname -m)"
OUT_DIR=$(test_create_run_directory "$PWD/results/$TESTNAME") ||
    test_result_finish FAIL "Cannot create evidence under CWD=$PWD"
log_info "Evidence: $OUT_DIR loops=$LOOPS min_count=$MIN_COUNT pmu_root=$PMU_ROOT"

found=0
for d in "$PMU_ROOT"/armv8_*; do
    if [ -d "$d" ]; then
        found=1
    fi
done
if [ "$found" -eq 0 ]; then
    test_result_finish SKIP "No armv8_* PMU under $PMU_ROOT: kernel without ARM_PMUV3 or no PMU DT node"
fi

BASE_DMESG="$OUT_DIR/dmesg_before.log"
dmesg >"$BASE_DMESG" 2>/dev/null || : >"$BASE_DMESG"
LOG="$OUT_DIR/pmu_client.log"
LOOPS=$LOOPS MIN_COUNT=$MIN_COUNT python3 "$SCRIPT_DIR/pmu_client.py" >"$LOG" 2>&1
rc=$?
cat "$LOG"
ncase=$(grep -c '^CASE ' "$LOG")
if [ "$ncase" -eq 0 ]; then
    test_result_finish FAIL "pmu_client.py reported no cases"
fi

while IFS= read -r line; do
    case "$line" in
        "CASE "*)
            rest=${line#CASE }
            name=${rest%% *}
            rest=${rest#* }
            st=${rest%% *}
            detail=${rest#* }
            test_result_record "$st" "$name: $detail"
            ;;
    esac
done <"$LOG"
if [ "$rc" -ne 0 ]; then
    test_result_record FAIL "pmu_client.py exited with rc=$rc after $ncase case(s), see log above"
fi

scan_dmesg_errors "$OUT_DIR" "pmu|perf|armv8" || true
log_info "dmesg access: ${DMESG_ACCESS_STATUS:-unknown}"
NEW_ERRORS="$OUT_DIR/dmesg_new_errors.log"
grep -vxFf "$BASE_DMESG" "$OUT_DIR/dmesg_errors.log" >"$NEW_ERRORS" 2>/dev/null || true
if [ "${DMESG_ACCESS_STATUS:-}" = "ok" ] && [ -s "$NEW_ERRORS" ]; then
    head -20 "$NEW_ERRORS"
    test_result_record FAIL "kernel log gained PMU/perf errors during the run, see above"
fi

test_result_finish
