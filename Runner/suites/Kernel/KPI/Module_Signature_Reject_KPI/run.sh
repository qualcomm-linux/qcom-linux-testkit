#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# Measure how long the kernel takes to reject unsigned and damaged module
# images (finit_module latency in microseconds): median, min and max after
# warm-up for each rejected variant, with every sample verified.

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
# shellcheck disable=SC1091
. "$TOOLS/lib_module_sig.sh"
TESTNAME="Module_Signature_Reject_KPI"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1
# shellcheck disable=SC2034 # Consumed by check_dependencies.
CHECK_DEPS_RECOVER=0

SAMPLES=15
WARMUP=3
MAX_REJECT_US=""
WORK_DIR=""

usage() {
    cat <<USAGE
Usage: $0 [--samples N] [--warmup N] [--max-reject-us US] [--help]

  --samples N         measured rejected loads per variant (default 15)
  --warmup N          unmeasured loads per variant first (default 3)
  --max-reject-us US  optional goal: FAIL when a variant median exceeds US
USAGE
}

cleanup() {
    if [ -n "$WORK_DIR" ]; then
        rm -rf "$WORK_DIR"
    fi
    return 0
}
# shellcheck disable=SC2034 # Consumed by test_result_finalize.
TEST_RESULT_CLEANUP=cleanup
trap 'test_result_finish FAIL "$TESTNAME interrupted by signal"' HUP INT TERM

while [ "$#" -gt 0 ]; do
    case "$1" in
        --help|-h) usage; exit 0 ;;
        --samples) [ "$#" -ge 2 ] || test_result_finish FAIL "--samples needs a number"; SAMPLES="$2"; shift 2 ;;
        --warmup) [ "$#" -ge 2 ] || test_result_finish FAIL "--warmup needs a number"; WARMUP="$2"; shift 2 ;;
        --max-reject-us) [ "$#" -ge 2 ] || test_result_finish FAIL "--max-reject-us needs a number"; MAX_REJECT_US="$2"; shift 2 ;;
        *) test_result_finish FAIL "Unsupported option: $1, see --help" ;;
    esac
done
for v in "$SAMPLES" "$WARMUP" ${MAX_REJECT_US:+"$MAX_REJECT_US"}; do
    case "$v" in ''|*[!0-9]*) test_result_finish FAIL "Numeric options must be non-negative integers, got '$v'" ;; esac
done
[ "$SAMPLES" -ge 3 ] || test_result_finish FAIL "--samples must be at least 3 for a median, got $SAMPLES"

if ! CHECK_DEPS_NO_EXIT=1 check_dependencies awk grep sed sort tr uname cat; then
    test_result_finish SKIP "Image-provided utilities are unavailable (awk grep sed sort tr uname cat)"
fi
OUT_DIR=$(test_create_run_directory "$PWD/results/$TESTNAME") ||
    test_result_finish FAIL "Cannot create evidence under CWD=$PWD"
WORK_DIR="$OUT_DIR/work"
mkdir -p "$WORK_DIR" || test_result_finish FAIL "Cannot create $WORK_DIR"
log_info "Evidence: $OUT_DIR kernel=$(uname -r) samples=$SAMPLES warmup=$WARMUP max-reject-us=${MAX_REJECT_US:-none} build=$(uname -v)"

msig_find_python "$TOOLS" ||
    test_result_finish SKIP "python3 or $TOOLS/modsig_client.py is unavailable, timing needs the bundled client"
[ "$(id -u)" -eq 0 ] ||
    test_result_finish SKIP "Module load cases need root (uid $(id -u)): finit_module needs CAP_SYS_MODULE"
if [ ! -r /sys/module/module/parameters/sig_enforce ] &&
   [ "$(hardening_config_state CONFIG_MODULE_SIG)" != y ]; then
    test_result_finish SKIP "The kernel has no module signature support (no sig_enforce parameter, CONFIG_MODULE_SIG not y)"
fi
msig_decide_enforcement
log_info "Enforcement: enforced=$MSIG_ENFORCED ($MSIG_ENFORCE_WHY)"
if [ "$MSIG_ENFORCED" -eq 1 ]; then pick_mode=any; else pick_mode=safe; fi
msig_pick_candidate "$pick_mode" "$OUT_DIR/candidates.list" ||
    test_result_finish SKIP "No installed, unloaded, dependency-free ($pick_mode) module found under /lib/modules/$(uname -r)"
log_info "Candidate: $MSIG_CAND (name $MSIG_CAND_NAME signed=$MSIG_CAND_SIGNED)"
if [ "$MSIG_CAND_SIGNED" -ne 1 ]; then
    test_result_finish SKIP "Candidate $MSIG_CAND is unsigned: no signature to verify or damage, so rejection cost cannot be measured"
fi

VARIANTS="tamper badlen"
if [ "$MSIG_ENFORCED" -eq 1 ]; then VARIANTS="strip $VARIANTS"; fi
TABLE="$OUT_DIR/reject_latency.csv"
printf 'variant,samples,median_us,min_us,max_us,errno\n' >"$TABLE"
log_info "Workload: finit_module of $MSIG_CAND_NAME damaged copies, rejected before ELF parsing; unit microseconds, build $(uname -r)"

measure_variant() {
    mv_v=$1
    mv_f="$WORK_DIR/$mv_v.ko"
    mv_out=$(msig_py make "$mv_v" "$MSIG_CAND" "$mv_f" 2>&1) || {
        test_result_record FAIL "[$mv_v] cannot build variant: $mv_out"
        return 1
    }
    mv_exp=$(msig_expect "$mv_v" "$MSIG_ENFORCED")
    : >"$WORK_DIR/$mv_v.ns"
    mv_i=0
    mv_total=$((WARMUP + SAMPLES))
    mv_err=""
    while [ "$mv_i" -lt "$mv_total" ]; do
        mv_i=$((mv_i + 1))
        msig_load_once "$mv_f" || true
        if [ "$MSIG_LAST_RC" = 0 ]; then
            msig_py unload "$MSIG_CAND_NAME" >/dev/null 2>&1 || true
        fi
        if [ "$MSIG_LAST_RC" = 0 ] || ! msig_outcome_ok "$mv_exp" "$MSIG_LAST_RC" "$MSIG_LAST_ERR"; then
            test_result_record FAIL "[$mv_v] sample $mv_i gave rc=$MSIG_LAST_RC $MSIG_LAST_ERR, expected rejection $mv_exp: measurement invalid"
            return 1
        fi
        mv_err=$MSIG_LAST_ERR
        if [ "$mv_i" -gt "$WARMUP" ]; then
            printf '%s\n' "$MSIG_LAST_NS" >>"$WORK_DIR/$mv_v.ns"
        fi
    done
    sort -n "$WORK_DIR/$mv_v.ns" >"$WORK_DIR/$mv_v.sorted"
    mv_stats=$(awk '{ a[NR] = $1 } END {
        if (NR == 0) exit 1
        m = (NR % 2) ? a[(NR + 1) / 2] : (a[NR / 2] + a[NR / 2 + 1]) / 2
        printf "%d %d %d %d", NR, m / 1000, a[1] / 1000, a[NR] / 1000 }' "$WORK_DIR/$mv_v.sorted") || {
        test_result_record FAIL "[$mv_v] no samples collected"
        return 1
    }
    # shellcheck disable=SC2086 # Four numeric fields.
    set -- $mv_stats
    log_info "[$mv_v] samples(us): $(tr '\n' ' ' <"$WORK_DIR/$mv_v.ns" | awk '{ for (i = 1; i <= NF; i++) printf "%d ", $i / 1000 }')"
    log_info "[$mv_v] n=$1 median=${2}us min=${3}us max=${4}us errno=$mv_err"
    printf '%s,%s,%s,%s,%s,%s\n' "$mv_v" "$1" "$2" "$3" "$4" "$mv_err" >>"$TABLE"
    if [ -n "$MAX_REJECT_US" ] && [ "$2" -gt "$MAX_REJECT_US" ]; then
        test_result_record FAIL "[$mv_v] median ${2}us exceeds the goal of ${MAX_REJECT_US}us"
        return 1
    fi
    test_result_record PASS "[$mv_v] median ${2}us (min ${3}, max ${4}) over $1 verified rejections"
    return 0
}

failed=0
for v in $VARIANTS; do
    measure_variant "$v" || failed=1
done
log_info "Results table $TABLE:"
while IFS= read -r l; do log_info "  $l"; done <"$TABLE"
if [ "$failed" -eq 0 ]; then
    test_result_record PASS "Rejection latency measured for:$VARIANTS"
fi

test_result_finish
