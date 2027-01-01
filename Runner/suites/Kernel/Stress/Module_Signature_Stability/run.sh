#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# Repeat unsigned and damaged module loads for a bounded number of iterations
# or a duration and check every iteration still gets the verdict the
# enforcement state requires while descriptors, processes, memory, slab and the
# taint word stay stable and the candidate is never left loaded.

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
ALLOW_TAINT=0
REQUIRE_SIG_SUPPORT=1
SLAB_MAX_KB=2048
WORK_DIR=""

usage() {
    cat <<USAGE
Usage: $0 [--iterations N] [--duration SEC] [--allow-taint 0|1]
          [--slab-max-kb KB] [--require-sig-support 0|1] [--help]

  --iterations N    load attempts, cycling the variants (default 50)
  --duration SEC    run for SEC seconds instead of a fixed count (default 0)
  --allow-taint 1   with enforcement off, include the unsigned and tampered
                    loads that may taint the kernel until reboot (default 0)
  --slab-max-kb KB  allowed steady kernel-memory and SUnreclaim growth over the
                    run, judged on the trend of all iterations (2048)
  --require-sig-support 1  FAIL when the kernel does not verify module
                    signatures (CONFIG_MODULE_SIG=n), default 1; 0 SKIPs then.
                    Whether sig_enforce is on is judged by the Enforcement suite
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
        --require-sig-support) [ "$#" -ge 2 ] || test_result_finish FAIL "--require-sig-support needs 0 or 1"; REQUIRE_SIG_SUPPORT="$2"; shift 2 ;;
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
case "$REQUIRE_SIG_SUPPORT" in 0|1) ;; *) test_result_finish FAIL "--require-sig-support must be 0 or 1, got '$REQUIRE_SIG_SUPPORT'" ;; esac

if ! CHECK_DEPS_NO_EXIT=1 check_dependencies awk grep sed tr uname cat; then
    test_result_finish SKIP "Image-provided utilities are unavailable (awk grep sed tr uname cat)"
fi
OUT_DIR=$(test_create_run_directory "$PWD/results/$TESTNAME") ||
    test_result_finish FAIL "Cannot create evidence under CWD=$PWD"
WORK_DIR="$OUT_DIR/work"
mkdir -p "$WORK_DIR" || test_result_finish FAIL "Cannot create $WORK_DIR"
log_info "Evidence: $OUT_DIR kernel=$(uname -r) iterations=$ITERATIONS duration=$DURATION allow-taint=$ALLOW_TAINT slab-max-kb=$SLAB_MAX_KB require-sig-support=$REQUIRE_SIG_SUPPORT"

msig_find_python "$TOOLS" ||
    test_result_finish SKIP "python3 or $TOOLS/modsig_client.py is unavailable, the load cases need the bundled client"
[ "$(id -u)" -eq 0 ] ||
    test_result_finish SKIP "Module load cases need root (uid $(id -u)): finit_module needs CAP_SYS_MODULE"
msig_detect_sig_support
if [ "$MSIG_SIG_ACTIVE" -eq 0 ]; then
    test_result_finish_unavailable "$REQUIRE_SIG_SUPPORT" "This kernel does not verify module signatures ($MSIG_SIG_WHY): unsigned and damaged modules are not checked, so repeated loads cannot test signature verification (--require-sig-support $REQUIRE_SIG_SUPPORT: 1 FAILs, 0 SKIPs)"
fi
log_info "Signature support: active ($MSIG_SIG_WHY)"
msig_decide_enforcement
log_info "Enforcement: enforced=$MSIG_ENFORCED ($MSIG_ENFORCE_WHY)"
if [ "$MSIG_ENFORCED" -eq 1 ]; then pick_mode=any; else pick_mode=safe; fi
pick_rc=0
msig_pick_candidate "$pick_mode" "$OUT_DIR/candidates.list" || pick_rc=$?
[ "$pick_rc" -ne 2 ] ||
    test_result_finish SKIP "No candidate module under /lib/modules/$(uname -r) is readable by the helper ($MSIG_PICK_WHY)"
[ "$pick_rc" -eq 0 ] ||
    test_result_finish SKIP "No installed, unloaded, dependency-free ($pick_mode) module found under /lib/modules/$(uname -r)"
LOADED_AT_START=0
log_info "Candidate: $MSIG_CAND (name $MSIG_CAND_NAME signed=$MSIG_CAND_SIGNED)"

# marker-only needs no signed source and is rejected by mod_verify_sig()
# (EBADMSG) under any policy, so every run judges signature verification.
# strip, and tamper when the signing key is missing, may load with enforcement
# off and taint the kernel: they run then only with --allow-taint 1.
VARIANTS="garbage marker-only"
if [ "$MSIG_CAND_SIGNED" -eq 1 ]; then VARIANTS="$VARIANTS badlen"; fi
if [ "$MSIG_ENFORCED" -eq 1 ] || [ "$ALLOW_TAINT" -eq 1 ]; then
    if [ "$MSIG_CAND_SIGNED" -eq 1 ]; then VARIANTS="$VARIANTS tamper"; fi
    VARIANTS="$VARIANTS strip"
else
    log_info "Enforcement is off and --allow-taint 0: the strip and tamper variants, which may load and taint the kernel, are not cycled"
fi
# shellcheck disable=SC2086 # Word splitting of the variant list is intended.
set -- $VARIANTS
NV=$#
log_info "Variants cycled ($NV):$VARIANTS"

SAMPLES="$OUT_DIR/samples.tsv"
printf 'iter\tvariant\trc\terr\tfds\tchildren\tprocs\tmodules\tmemavail_kb\tsunreclaim_kb\ttainted\n' >"$SAMPLES"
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
    # Processes this suite could leak are its own descendants that still run
    # once the scan is over; the scan's own pipeline has exited by then.
    s_desc=$(process_descendants "$$" 2>/dev/null) || s_desc=""
    s_children=$(process_saved_alive "$s_desc")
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
base_fds=$s_fds; base_children=$s_children; base_procs=$s_procs; base_mods=$s_mods
cat /proc/modules >"$WORK_DIR/modules.base" 2>/dev/null || : >"$WORK_DIR/modules.base"
start=$(get_monotonic_seconds)
iter=0
failed=0
while :; do
    iter=$((iter + 1))
    if [ "$DURATION" -gt 0 ]; then
        [ $(( $(get_monotonic_seconds) - start )) -lt "$DURATION" ] || break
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
    printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$iter" "$variant" "$MSIG_LAST_RC" "$MSIG_LAST_ERR" \
        "$s_fds" "$s_children" "$s_procs" "$s_mods" "$s_mem" "$s_slab" "$s_taint" | tee -a "$SAMPLES"
    if [ "$rc" -ne 0 ]; then
        test_result_record FAIL "Iteration $iter ($variant) failed first: rc=$MSIG_LAST_RC err=$MSIG_LAST_ERR, see $OUT_DIR/iterations.log"
        failed=1
        break
    fi
    # Iteration 1 warms caches: descriptors and child processes are judged from it.
    if [ "$iter" -eq 1 ]; then
        base_fds=$s_fds; base_children=$s_children; base_procs=$s_procs
    fi
    if [ "$s_fds" != "$base_fds" ]; then
        test_result_record FAIL "Iteration $iter: open descriptors of this shell changed from $base_fds to $s_fds"
        failed=1; break
    fi
    # The suite loads only the candidate and unloads it every iteration. Other
    # modules come and go with udev and driver probing while the board settles,
    # so they are logged as system activity and only the candidate is judged.
    if msig_is_loaded "$MSIG_CAND_NAME"; then
        test_result_record FAIL "Iteration $iter ($variant): $MSIG_CAND_NAME is still listed in /proc/modules after the iteration (modules $base_mods -> $s_mods)"
        failed=1; break
    fi
    if [ "$s_mods" != "$base_mods" ]; then
        cat /proc/modules >"$WORK_DIR/modules.now" 2>/dev/null || : >"$WORK_DIR/modules.now"
        mod_changes=$(msig_module_list_changes "$WORK_DIR/modules.base" "$WORK_DIR/modules.now" | tr '\n' ' ')
        log_info "Iteration $iter: module count $base_mods -> $s_mods from other system activity (candidate $MSIG_CAND_NAME not loaded): ${mod_changes:-no name change}"
        mv "$WORK_DIR/modules.now" "$WORK_DIR/modules.base"
        base_mods=$s_mods
    fi
    # Only the unsigned-module taint (bit 13) belongs to this suite. It may
    # rise in an iteration whose load was accepted (enforcement off, strip or
    # tamper variant) and must never clear again or rise after a rejected load.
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
    # Only the suite's own descendants are judged. The system-wide count
    # moves with services and kernel workers while the board settles, so it
    # is logged as system activity.
    if [ "$s_children" -gt "$base_children" ]; then
        log_info "Iteration $iter: descendants of this shell (pid start comm cmdline):"
        printf '%s\n' "$s_desc" | while read -r c_pid c_start; do
            [ -n "$c_pid" ] || continue
            { read -r c_line <"/proc/$c_pid/stat"; } 2>/dev/null || continue
            # shellcheck disable=SC2086 # The stat fields after the command name.
            set -- ${c_line##*) }
            [ "${20:-}" = "$c_start" ] || continue
            c_comm=$(cat "/proc/$c_pid/comm" 2>/dev/null) || continue
            c_cmd=$(tr '\000' ' ' <"/proc/$c_pid/cmdline" 2>/dev/null) || c_cmd=""
            printf '  %s %s %s %s\n' "$c_pid" "$c_start" "$c_comm" "$c_cmd"
        done
        test_result_record FAIL "Iteration $iter: processes left running by this suite grew from $base_children to $s_children (listed above)"
        failed=1; break
    fi
    if [ "$s_procs" -ne "$base_procs" ]; then
        log_info "Iteration $iter: system process count $base_procs -> $s_procs from other system activity (this suite's descendants unchanged at $s_children)"
        base_procs=$s_procs
    fi
done
done_iters=$((iter - 1))
log_info "Iterations run: $done_iters (elapsed $(( $(get_monotonic_seconds) - start ))s)"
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
    test_result_record PASS "$done_iters load iterations cycling:$VARIANTS all matched the policy (enforced=$MSIG_ENFORCED) with stable fds, child processes, no candidate left loaded, unsigned-module taint and kernel memory trend"
fi

test_result_finish
