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
# shellcheck disable=SC1091
. "$TOOLS/lib_performance.sh"

TESTNAME="CPUFreq_ABI_Integrity"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1
trap 'test_result_finish FAIL "CPUFreq ABI check interrupted, original policy restored by the policy helper"' HUP INT TERM

NEGATIVE="${NEGATIVE:-1}"

# usage
# Print supported invocation, no mutation.
usage() {
    echo "Usage: $0 [--no-negative] [--help]"
    echo "  --no-negative  skip the invalid-write checks (read-only run)"
}

# parse_args <arguments...>
# Reject unsupported options before any policy mutation.
parse_args() {
    while [ "$#" -gt 0 ]; do
        case "$1" in
            --help|-h)
                usage
                exit 0
                ;;
            --no-negative)
                NEGATIVE=0
                ;;
            *)
                test_result_finish FAIL "Unsupported CPUFreq ABI option: $1"
                ;;
        esac
        shift
    done
}
parse_args "$@"

case "$NEGATIVE" in
    0|1) ;;
    *) test_result_finish FAIL "NEGATIVE must be 0 or 1, got '$NEGATIVE'" ;;
esac

OUT_DIR="$SCRIPT_DIR/results/$TESTNAME"
rm -rf "$OUT_DIR"
mkdir -p "$OUT_DIR" || test_result_finish FAIL "Cannot create evidence directory $OUT_DIR"
log_info "CPUFreq ABI evidence: $OUT_DIR negative_writes=$NEGATIVE root=$(cpufreq_cpu_root)"

policy_count=0
for policy_dir in "$(cpufreq_cpu_root)"/cpufreq/policy*; do
    [ -d "$policy_dir" ] || continue
    policy_count=$((policy_count + 1))
    policy_name=${policy_dir##*/}
    # A policy whose CPUs are all offline stays in sysfs, but the kernel refuses to
    # read its attributes, so judging it would report a fault that is not one.
    cpufreq_policy_online "$policy_dir"
    online_rc=$?
    case "$online_rc" in
        0)
            ;;
        4)
            test_result_record SKIP "$policy_name has no online CPU, its attributes cannot be read, not checked"
            continue
            ;;
        *)
            # Without the list no policy can be told from an offline one, and
            # skipping them all would hide the fault as a SKIP.
            test_result_finish FAIL "The list of online CPUs cannot be read, so the policies cannot be judged"
            ;;
    esac
    mkdir "$OUT_DIR/$policy_name" || test_result_finish FAIL "Cannot create evidence for $policy_name"
    cpufreq_abi_check_policy "$policy_dir" "$OUT_DIR/$policy_name" "$NEGATIVE" >"$OUT_DIR/$policy_name/abi.log" 2>&1
    policy_rc=$?
    cat "$OUT_DIR/$policy_name/abi.log"
    case "$policy_rc" in
        0)
            test_result_record PASS "$policy_name ABI consistent (membership, limits, governor, table)"
            ;;
        4)
            test_result_record SKIP "$policy_name exposes no readable scaling_governor"
            ;;
        *)
            test_result_record FAIL "$policy_name ABI violation: $(grep -m1 '^ABI-FAIL' "$OUT_DIR/$policy_name/abi.log" || echo 'helper failed, see abi.log')"
            ;;
    esac
done

if [ "$policy_count" -eq 0 ]; then
    if dt_cpu=$(cpufreq_dt_expected_cpu); then
        test_result_record FAIL "No CPUFreq policy registered, but devicetree ${dt_cpu%% *} declares DVFS (${dt_cpu#* }), cpufreq driver missing or not probed"
    else
        test_result_record SKIP "No CPUFreq policy and no devicetree DVFS declaration, feature absent on this image"
    fi
fi

test_result_finish
