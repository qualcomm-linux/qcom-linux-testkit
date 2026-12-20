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
TESTNAME="ARM64_Boot_CPU_Validation"
RES_FILE="$PWD/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1
# shellcheck disable=SC2034 # Consumed by check_dependencies.
CHECK_DEPS_RECOVER=0

EXPECTED_MPIDR=""

# usage
# Print supported options without executing validation.
usage() {
    cat <<EOF
Usage: $0 [options]
Validate the firmware-selected Arm64 boot CPU against the expected physical MPIDR.
  --expected-mpidr <value>  Expected physical boot CPU MPIDR in hexadecimal
EOF
}

# parse_args <arguments>...
# Parse explicit values before accessing runtime evidence.
parse_args() {
    while [ "$#" -gt 0 ]; do
        if [ "$1" = --help ]; then
            usage
            test_result_finish SKIP "Help requested, no test executed"
        fi
        if [ "$#" -lt 2 ] || [ -z "$2" ]; then
            test_result_finish FAIL "Missing value for $1"
        fi
        case "$2" in
            --*)
                test_result_finish FAIL "Missing value for $1 before option=$2"
                ;;
        esac
        case "$1" in
            --expected-mpidr)
                EXPECTED_MPIDR="$2"
                ;;
            *)
                test_result_finish FAIL "Unknown option=$1"
                ;;
        esac
        shift 2
    done
}

parse_args "$@"

if ! CHECK_DEPS_NO_EXIT=1 check_dependencies awk grep sed tr uname; then
    test_result_finish SKIP "Required shell tools are missing from the image, install awk, grep, sed, tr and uname"
fi
OUT_DIR=$(test_create_run_directory "$PWD/results/$TESTNAME") ||
    test_result_finish FAIL "Cannot create retained evidence under CWD=$PWD"

if [ -n "$EXPECTED_MPIDR" ] && ! printf '%s\n' "$EXPECTED_MPIDR" | grep -Eq '^(0[xX])?[0-9a-fA-F]{1,16}$'; then
    test_result_finish FAIL "--expected-mpidr must contain up to 16 hexadecimal digits"
fi

case "$(uname -m)" in
    aarch64|arm64)
        ;;
    *)
        test_result_finish SKIP "This boot contract requires an Arm64 kernel"
        ;;
esac
boot_log="$OUT_DIR/boot-kernel.log"
if ! kernel_boot_log_capture "$boot_log"; then
    test_result_finish SKIP "The kernel log no longer covers early boot (no journalctl boot log and the dmesg ring buffer has wrapped), run the suite early after boot or keep the journal"
fi
arm64_boot_log_cpus "$boot_log" | awk '$1 == 0' >"$OUT_DIR/boot-cpu.log" || true
count=$(awk 'END {print NR}' "$OUT_DIR/boot-cpu.log")
if [ "$count" -ne 1 ]; then
    test_result_finish FAIL "Expected one 'Booting Linux on physical CPU' record, found $count in $boot_log"
fi
observed=$(awk '{ print $2 }' "$OUT_DIR/boot-cpu.log")
log_info "Kernel booted on physical CPU MPIDR=$observed, expected=${EXPECTED_MPIDR:-not supplied}"
if [ -z "$EXPECTED_MPIDR" ]; then
    test_result_finish SKIP "Boot CPU MPIDR=$observed has no independent expectation, provide --expected-mpidr from the firmware boot contract (Multi_Core_Boot_Validation checks it against the DT)"
fi
expected=$(printf '%s\n' "$EXPECTED_MPIDR" | sed 's/^0[xX]//; s/^0*//' | tr 'A-F' 'a-f')
if [ "$observed" = "0x${expected:-0}" ]; then
    test_result_record PASS "Physical boot CPU matches expected MPIDR=$EXPECTED_MPIDR"
else
    test_result_record FAIL "Boot CPU MPIDR=$observed differs from expected=$EXPECTED_MPIDR"
fi

test_result_finish
