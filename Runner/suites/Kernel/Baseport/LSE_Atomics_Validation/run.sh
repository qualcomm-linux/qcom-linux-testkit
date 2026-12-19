#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# Validate Armv8.1 Large System Extension atomics: every CPU exposes the
# atomics hwcap, the kernel switched its atomics to LSE instructions at boot,
# and a bounded multi-worker atomic stress keeps its results consistent.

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
. "$TOOLS/lib_kernel_hardening.sh"

TESTNAME="LSE_Atomics_Validation"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1
# shellcheck disable=SC2034 # Consumed by check_dependencies.
CHECK_DEPS_RECOVER=0
STRESS_SECONDS=10
WORKERS=0

usage() {
    cat <<EOF
Usage: $0 [--stress-seconds N] [--workers N] [--help]

  --stress-seconds  Duration of the stress-ng atomic stress with result
                    verification, 0 to 600, 0 disables it (default $STRESS_SECONDS).
  --workers         Atomic workers, 0 means one per online CPU (default $WORKERS).
EOF
}

while [ "$#" -gt 0 ]; do
    case "$1" in
        --stress-seconds)
            [ "$#" -ge 2 ] || test_result_finish FAIL "--stress-seconds needs a value"
            STRESS_SECONDS=$2
            shift 2
            ;;
        --workers)
            [ "$#" -ge 2 ] || test_result_finish FAIL "--workers needs a value"
            WORKERS=$2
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
case "$STRESS_SECONDS" in
    ''|*[!0-9]*) test_result_finish FAIL "--stress-seconds must be an integer from 0 to 600, got '$STRESS_SECONDS'" ;;
esac
[ "$STRESS_SECONDS" -le 600 ] || test_result_finish FAIL "--stress-seconds must be at most 600, got $STRESS_SECONDS"
case "$WORKERS" in
    ''|*[!0-9]*) test_result_finish FAIL "--workers must be a non-negative integer, got '$WORKERS'" ;;
esac

if ! CHECK_DEPS_NO_EXIT=1 check_dependencies awk grep sed sort uname cat; then
    test_result_finish SKIP "Image-provided utilities for LSE atomics validation are unavailable (awk grep sed sort uname cat)"
fi
[ "$(uname -m)" = "aarch64" ] ||
    test_result_finish SKIP "LSE atomics validation applies to arm64 kernels, this machine is $(uname -m)"
OUT_DIR=$(test_create_run_directory "$PWD/results/$TESTNAME") ||
    test_result_finish FAIL "Cannot create evidence under CWD=$PWD"
log_info "Evidence: $OUT_DIR"

atomics=$(hardening_cpuinfo_flag_count atomics)
with=${atomics%% *}
total=${atomics##* }
case "$with$total" in ''|*[!0-9]*) test_result_finish FAIL "Cannot parse CPU Features from /proc/cpuinfo" ;; esac
[ "$total" -gt 0 ] || test_result_finish FAIL "/proc/cpuinfo lists no CPU Features line"
if [ "$with" -eq 0 ]; then
    test_result_finish SKIP "No CPU exposes the atomics hwcap, the CPUs do not implement Armv8.1 LSE atomics"
elif [ "$with" -ne "$total" ]; then
    test_result_record FAIL "Only $with of $total CPUs expose the atomics hwcap, the sanitized system capability is inconsistent"
else
    test_result_record PASS "All $total online CPUs expose the atomics hwcap"
fi

# Older kernels made LSE optional, newer kernels always build it in.
for cfg in CONFIG_ARM64_LSE_ATOMICS CONFIG_ARM64_USE_LSE_ATOMICS; do
    state=$(hardening_config_state "$cfg")
    case "$state" in
        y|absent|unavailable) log_info "$cfg: $state" ;;
        *) test_result_record FAIL "$cfg=$state, the kernel cannot use LSE atomics; enable it" ;;
    esac
done

BOOT_LOG="$OUT_DIR/boot-kernel.log"
if hardening_capture_boot_log "$BOOT_LOG"; then
    if hardening_cpu_feature_detected "$BOOT_LOG" 'LSE atomic instructions'; then
        test_result_record PASS "The kernel switched its atomic operations to LSE instructions at boot"
    else
        test_result_record FAIL "The CPUs expose atomics but the kernel did not enable 'LSE atomic instructions' at boot"
    fi
else
    log_warn "The kernel log no longer covers early boot, kernel LSE patching could not be checked"
fi

if [ "$STRESS_SECONDS" -eq 0 ]; then
    log_info "Atomic stress disabled by --stress-seconds 0"
elif ! command -v stress-ng >/dev/null 2>&1; then
    test_result_record SKIP "stress-ng is not installed, the multi-worker atomic stress did not run; provide stress-ng in the image"
else
    [ "$WORKERS" -gt 0 ] || WORKERS=$total
    stress_log="$OUT_DIR/stress-ng-atomic.log"
    log_info "Running stress-ng --atomic $WORKERS --verify for ${STRESS_SECONDS}s"
    run_with_timeout $((STRESS_SECONDS + 60)) stress-ng --atomic "$WORKERS" --timeout "${STRESS_SECONDS}s" \
        --verify --metrics-brief >"$stress_log" 2>&1
    rc=$?
    case "$rc" in
        0)
            if grep -Eq 'stress-ng: fail:|failed: [1-9]|verification failed' "$stress_log"; then
                test_result_record FAIL "stress-ng atomic reported a failure, see $stress_log: $(grep -E 'stress-ng: fail:|failed: [1-9]|verification failed' "$stress_log" | head -n 1)"
            else
                test_result_record PASS "$WORKERS atomic workers ran ${STRESS_SECONDS}s with verified results"
            fi
            ;;
        4)
            test_result_record SKIP "This stress-ng build does not implement the atomic stressor"
            ;;
        124)
            test_result_record FAIL "stress-ng atomic did not finish within $((STRESS_SECONDS + 60))s"
            ;;
        *)
            if grep -qi "unrecognized option\|invalid option\|unknown stressor" "$stress_log"; then
                test_result_record SKIP "This stress-ng build has no atomic stressor: $(head -n 1 "$stress_log")"
            else
                test_result_record FAIL "stress-ng atomic exited with status $rc, see $stress_log: $(tail -n 1 "$stress_log")"
            fi
            ;;
    esac
fi

test_result_finish
