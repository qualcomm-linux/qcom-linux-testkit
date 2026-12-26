#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# Repeat unsigned and damaged module loads for a bounded number of iterations
# or a duration and check every iteration still gets the verdict the
# enforcement state requires while descriptors, processes, memory, slab, the
# module list and the taint word stay stable.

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
TESTNAME="Module_Signature_Stability"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1
# shellcheck disable=SC2034 # Consumed by check_dependencies.
CHECK_DEPS_RECOVER=0

ITERATIONS=50
DURATION=0
ALLOW_TAINT=1
SLAB_MAX_KB=2048
WORK_DIR=""

usage() {
    cat <<USAGE
Usage: $0 [--iterations N] [--duration SEC] [--allow-taint 0|1]
          [--slab-max-kb KB] [--help]

  --iterations N    load attempts, cycling the variants (default 50)
  --duration SEC    run for SEC seconds instead of a fixed count (default 0)
  --allow-taint 1   with enforcement off, include the unsigned load that
                    taints the kernel until reboot (default 1)
  --slab-max-kb KB  allowed steady kernel-memory and SUnreclaim growth over the
                    run, judged on the trend of all iterations (2048)
USAGE
}

cleanup() {
    if [ -n "$MSIG_CAND_NAME" ] && [ "${LOADED_AT_START:-1}" -eq 0 ] &&
       msig_is_loaded "$MSIG_CAND_NAME"; then
        msig_py unload "$MSIG_CAND_NAME" >/dev/null 2>&1 || true
    fi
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
        --iterations) [ "$#" -ge 2 ] || test_result_finish FAIL "--iterations needs a number"; ITERATIONS="$2"; shift 2 ;;
        --duration) [ "$#" -ge 2 ] || test_result_finish FAIL "--duration needs a number"; DURATION="$2"; shift 2 ;;
        --allow-taint) [ "$#" -ge 2 ] || test_result_finish FAIL "--allow-taint needs 0 or 1"; ALLOW_TAINT="$2"; shift 2 ;;
        --slab-max-kb) [ "$#" -ge 2 ] || test_result_finish FAIL "--slab-max-kb needs a number"; SLAB_MAX_KB="$2"; shift 2 ;;
        *) test_result_finish FAIL "Unsupported option: $1, see --help" ;;
    esac
done
for v in "$ITERATIONS" "$DURATION" "$SLAB_MAX_KB"; do
    case "$v" in ''|*[!0-9]*) test_result_finish FAIL "Numeric options must be non-negative integers, got '$v'" ;; esac
done
if [ "$ITERATIONS" -lt 2 ] && [ "$DURATION" -eq 0 ]; then
    test_result_finish FAIL "--iterations must be at least 2"
fi
case "$ALLOW_TAINT" in 0|1) ;; *) test_result_finish FAIL "--allow-taint must be 0 or 1, got '$ALLOW_TAINT'" ;; esac

if ! CHECK_DEPS_NO_EXIT=1 check_dependencies awk grep sed tr uname cat date; then
    test_result_finish SKIP "Image-provided utilities are unavailable (awk grep sed tr uname cat date)"
fi
OUT_DIR=$(test_create_run_directory "$PWD/results/$TESTNAME") ||
    test_result_finish FAIL "Cannot create evidence under CWD=$PWD"
WORK_DIR="$OUT_DIR/work"
mkdir -p "$WORK_DIR" || test_result_finish FAIL "Cannot create $WORK_DIR"
log_info "Evidence: $OUT_DIR kernel=$(uname -r) iterations=$ITERATIONS duration=$DURATION allow-taint=$ALLOW_TAINT slab-max-kb=$SLAB_MAX_KB"

msig_find_python "$TOOLS" ||
    test_result_finish SKIP "python3 or $TOOLS/modsig_client.py is unavailable, the load cases need the bundled client"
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
LOADED_AT_START=0
log_info "Candidate: $MSIG_CAND (name $MSIG_CAND_NAME signed=$MSIG_CAND_SIGNED)"

VARIANTS="garbage"
if [ "$MSIG_CAND_SIGNED" -eq 1 ]; then VARIANTS="$VARIANTS tamper badlen marker-only"; fi
if [ "$MSIG_ENFORCED" -eq 1 ] || [ "$ALLOW_TAINT" -eq 1 ]; then VARIANTS="$VARIANTS strip"; fi
# shellcheck disable=SC2086 # Word splitting of the variant list is intended.
set -- $VARIANTS
NV=$#
log_info "Variants cycled ($NV):$VARIANTS"

SAMPLES="$OUT_DIR/samples.tsv"
printf 'iter\tvariant\trc\terr\tfds\tprocs\tmodules\tmemavail_kb\tsunreclaim_kb\ttainted\n' >"$SAMPLES"
cat "$SAMPLES"

nth_word() {
    nw_n=$1
    shift
    nw_i=1
    for nw_w in "$@"; do
        if [ "$nw_i" -eq "$nw_n" ]; then
            printf '%s\n' "$nw_w"
            return 0
        fi
        nw_i=$((nw_i + 1))
    done
    return 1
}

sample() {
    s_fds=0
    for s_f in /proc/"$$"/fd/*; do
        [ -e "$s_f" ] && s_fds=$((s_fds + 1))
    done
    s_procs=0
    for s_p in /proc/[0-9]*; do
        [ -d "$s_p" ] && s_procs=$((s_procs + 1))
    done
    s_mods=$(wc -l </proc/modules | tr -d ' ')
    s_mem=$(msig_meminfo_kb MemAvailable)
    s_slab=$(msig_meminfo_kb SUnreclaim)
    s_taint=$(msig_taint_value)
}

DMESG_MARK=$(kernel_log_mark 2>/dev/null || true)
sample
SERIES="$OUT_DIR/resource-series.txt"
: >"$SERIES"
prev_e=$(msig_unsigned_taint "$s_taint")
base_fds=$s_fds; base_procs=$s_procs; base_mods=$s_mods
start=$(date +%s)
iter=0
failed=0
while :; do
    iter=$((iter + 1))
    if [ "$DURATION" -gt 0 ]; then
        [ $(( $(date +%s) - start )) -lt "$DURATION" ] || break
    elif [ "$iter" -gt "$ITERATIONS" ]; then
        break
    fi
    idx=$(((iter - 1) % NV + 1))
    # shellcheck disable=SC2086 # Word splitting of the variant list is intended.
    variant=$(nth_word "$idx" $VARIANTS)
    rc=0
    msig_check_variant "$variant" "$MSIG_CAND" "$WORK_DIR" "iter$iter" >"$WORK_DIR/iter.log" 2>&1 || rc=$?
    cat "$WORK_DIR/iter.log" >>"$OUT_DIR/iterations.log"
    log_file_with_label_escaped "iter$iter" "$WORK_DIR/iter.log" 20
    sample
    printf '%s %s\n' "$iter" "$(system_resource_snapshot)" >>"$SERIES"
    printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$iter" "$variant" "$MSIG_LAST_RC" "$MSIG_LAST_ERR" \
        "$s_fds" "$s_procs" "$s_mods" "$s_mem" "$s_slab" "$s_taint" | tee -a "$SAMPLES"
    if [ "$rc" -ne 0 ]; then
        test_result_record FAIL "Iteration $iter ($variant) failed first: rc=$MSIG_LAST_RC err=$MSIG_LAST_ERR, see $OUT_DIR/iterations.log"
        failed=1
        break
    fi
    # Iteration 1 warms caches: descriptors and processes are judged from it.
    if [ "$iter" -eq 1 ]; then
        base_fds=$s_fds; base_procs=$s_procs
    fi
    if [ "$s_fds" != "$base_fds" ]; then
        test_result_record FAIL "Iteration $iter: open descriptors of this shell changed from $base_fds to $s_fds"
        failed=1; break
    fi
    if [ "$s_mods" != "$base_mods" ]; then
        test_result_record FAIL "Iteration $iter: loaded module count changed from $base_mods to $s_mods"
        failed=1; break
    fi
    # Only the unsigned-module taint (bit 13) belongs to this suite. It may
    # rise in an iteration whose load was accepted (enforcement off, strip
    # variant) and must never clear again or rise after a rejected load.
    cur_e=$(msig_unsigned_taint "$s_taint")
    if [ "$prev_e" = 0 ] && [ "$cur_e" = 1 ] && [ "$MSIG_LAST_RC" != 0 ]; then
        test_result_record FAIL "Iteration $iter ($variant): load was rejected ($MSIG_LAST_ERR) but bit 13 (E) of tainted rose, tainted=$s_taint"
        failed=1; break
    fi
    if [ "$prev_e" = 1 ] && [ "$cur_e" = 0 ]; then
        test_result_record FAIL "Iteration $iter ($variant): bit 13 (E) of tainted cleared, tainted=$s_taint"
        failed=1; break
    fi
    prev_e=$cur_e
    if [ "$s_procs" -gt $((base_procs + 20)) ]; then
        test_result_record FAIL "Iteration $iter: process count grew from $base_procs to $s_procs"
        failed=1; break
    fi
done
done_iters=$((iter - 1))
log_info "Iterations run: $done_iters (elapsed $(( $(date +%s) - start ))s)"
if [ "$failed" -eq 0 ]; then
    if [ "$done_iters" -lt 2 ]; then
        test_result_finish FAIL "Only $done_iters iterations ran, cannot judge stability"
    fi
    log_info "Resource series (iteration and snapshot) in $SERIES; MemAvailable is logged only, it moves with page cache"
    log_file_with_label_escaped resource "$SERIES" 60
    for counter in kernel_kb sunreclaim_kb; do
        trend_rc=0
        trend=$(system_resource_trend_growth "$counter" "$SERIES" "$SLAB_MAX_KB" iteration) || trend_rc=$?
        log_info "$counter trend (limit ${SLAB_MAX_KB}kB): $trend"
        if [ "$trend_rc" -eq 1 ]; then
            test_result_record FAIL "$counter grew steadily over $done_iters iterations: $trend (limit ${SLAB_MAX_KB}kB)"
            failed=1
        elif [ "$trend_rc" -ne 0 ]; then
            log_warn "$counter trend not judged (rc=$trend_rc: too few readable samples or invalid limit)"
        fi
    done
fi
fault_rc=0
msig_fault_check "$DMESG_MARK" "$OUT_DIR" stability "$MSIG_CAND_NAME" || fault_rc=$?
if [ "$fault_rc" -eq 1 ]; then
    test_result_record FAIL "Kernel fault in the module load or signature path during the run (blocks above, saved in $OUT_DIR/kernel-faults-stability.log)"
    failed=1
fi
if [ "$failed" -eq 0 ]; then
    test_result_record PASS "$done_iters load iterations cycling:$VARIANTS all matched the policy (enforced=$MSIG_ENFORCED) with stable fds, processes, module list, unsigned-module taint and kernel memory trend"
fi

test_result_finish
