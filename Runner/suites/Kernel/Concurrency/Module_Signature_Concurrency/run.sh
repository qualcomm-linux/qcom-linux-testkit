#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# Load several unsigned and damaged copies of one unused module from
# truly overlapping finit_module callers, with and without CPU load, and
# check each caller gets the verdict the enforcement state requires.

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
TESTNAME="Module_Signature_Concurrency"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1
# shellcheck disable=SC2034 # Consumed by check_dependencies.
CHECK_DEPS_RECOVER=0

WORKERS=""
ROUNDS=5
LOAD_CPUS=""
ALLOW_TAINT=0
REQUIRE_SIG_SUPPORT=1
WORK_DIR=""
BG_PIDS=""

usage() {
    cat <<USAGE
Usage: $0 [--workers N] [--rounds N] [--load-cpus N] [--allow-taint 0|1]
          [--require-sig-support 0|1] [--help]

  --workers N      overlapping loaders per round (default min(nproc,8), at least 2)
  --rounds N       rounds without and with background CPU load (default 5)
  --load-cpus N    busy-loop processes during the loaded rounds (default nproc)
  --allow-taint 1  with enforcement off, include the unsigned and tampered
                   workers and the same-module race (taints the kernel until
                   reboot); the default 0 leaves them out
  --require-sig-support 1  FAIL when the kernel does not verify module
                   signatures (CONFIG_MODULE_SIG=n), default 1; 0 SKIPs then.
                   Whether sig_enforce is on is judged by the Enforcement suite
USAGE
}

stop_background() {
    for bp in $BG_PIDS; do
        kill -TERM "$bp" 2>/dev/null || true
    done
    for bp in $BG_PIDS; do
        wait "$bp" 2>/dev/null || true
    done
    BG_PIDS=""
}

cleanup() {
    stop_background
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
        --workers) [ "$#" -ge 2 ] || test_result_finish FAIL "--workers needs a number"; WORKERS="$2"; shift 2 ;;
        --rounds) [ "$#" -ge 2 ] || test_result_finish FAIL "--rounds needs a number"; ROUNDS="$2"; shift 2 ;;
        --load-cpus) [ "$#" -ge 2 ] || test_result_finish FAIL "--load-cpus needs a number"; LOAD_CPUS="$2"; shift 2 ;;
        --allow-taint) [ "$#" -ge 2 ] || test_result_finish FAIL "--allow-taint needs 0 or 1"; ALLOW_TAINT="$2"; shift 2 ;;
        --require-sig-support) [ "$#" -ge 2 ] || test_result_finish FAIL "--require-sig-support needs 0 or 1"; REQUIRE_SIG_SUPPORT="$2"; shift 2 ;;
        *) test_result_finish FAIL "Unsupported option: $1, see --help" ;;
    esac
done

NCPU=$(getconf _NPROCESSORS_ONLN 2>/dev/null)
case "$NCPU" in ''|*[!0-9]*) NCPU=$(grep -c '^processor' /proc/cpuinfo 2>/dev/null) ;; esac
case "$NCPU" in ''|*[!0-9]*|0) NCPU=1 ;; esac
if [ -z "$WORKERS" ]; then
    WORKERS=$NCPU
    [ "$WORKERS" -le 8 ] || WORKERS=8
    [ "$WORKERS" -ge 2 ] || WORKERS=2
fi
[ -n "$LOAD_CPUS" ] || LOAD_CPUS=$NCPU
for v in "$WORKERS" "$ROUNDS" "$LOAD_CPUS"; do
    case "$v" in ''|*[!0-9]*) test_result_finish FAIL "--workers/--rounds/--load-cpus must be numbers, got '$v'" ;; esac
done
if [ "$WORKERS" -lt 2 ] || [ "$WORKERS" -gt 64 ]; then
    test_result_finish FAIL "--workers must be 2..64, got $WORKERS"
fi
[ "$ROUNDS" -ge 1 ] || test_result_finish FAIL "--rounds must be at least 1"
case "$ALLOW_TAINT" in 0|1) ;; *) test_result_finish FAIL "--allow-taint must be 0 or 1, got '$ALLOW_TAINT'" ;; esac
case "$REQUIRE_SIG_SUPPORT" in 0|1) ;; *) test_result_finish FAIL "--require-sig-support must be 0 or 1, got '$REQUIRE_SIG_SUPPORT'" ;; esac

if ! CHECK_DEPS_NO_EXIT=1 check_dependencies awk grep sed tr uname cat; then
    test_result_finish SKIP "Image-provided utilities are unavailable (awk grep sed tr uname cat)"
fi
OUT_DIR=$(test_create_run_directory "$PWD/results/$TESTNAME") ||
    test_result_finish FAIL "Cannot create evidence under CWD=$PWD"
WORK_DIR="$OUT_DIR/work"
mkdir -p "$WORK_DIR" || test_result_finish FAIL "Cannot create $WORK_DIR"
log_info "Evidence: $OUT_DIR kernel=$(uname -r) cpus=$NCPU workers=$WORKERS rounds=$ROUNDS load-cpus=$LOAD_CPUS allow-taint=$ALLOW_TAINT require-sig-support=$REQUIRE_SIG_SUPPORT"

msig_find_python "$TOOLS" ||
    test_result_finish SKIP "python3 or $TOOLS/modsig_client.py is unavailable, overlapping loads need the bundled client"
[ "$(id -u)" -eq 0 ] ||
    test_result_finish SKIP "Module load cases need root (uid $(id -u)): finit_module needs CAP_SYS_MODULE"
msig_detect_sig_support
if [ "$MSIG_SIG_ACTIVE" -eq 0 ]; then
    test_result_finish_unavailable "$REQUIRE_SIG_SUPPORT" "This kernel does not verify module signatures ($MSIG_SIG_WHY): unsigned and damaged modules are not checked, so overlapping loads cannot test signature verification (--require-sig-support $REQUIRE_SIG_SUPPORT: 1 FAILs, 0 SKIPs)"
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
[ "$MSIG_CAND_SIGNED" -eq 1 ] || log_warn "Candidate $MSIG_CAND is unsigned: no tamper or badlen workers (they need a signed source)"
log_info "Candidate: $MSIG_CAND (name $MSIG_CAND_NAME signed=$MSIG_CAND_SIGNED)"

# Build one file per variant once. marker-only carries no real signature, so it
# needs no signed source, and the kernel rejects it in mod_verify_sig() with
# EBADMSG whatever the enforcement policy: every round judges a verdict that
# only signature verification gives, not only the ELF check of garbage. It is
# first, so worker 0 runs it in every mixed round even with 2 workers.
VARIANTS="marker-only strip garbage"
if [ "$MSIG_CAND_SIGNED" -eq 1 ]; then VARIANTS="$VARIANTS tamper badlen"; fi
for v in $VARIANTS; do
    out=$(msig_py make "$v" "$MSIG_CAND" "$WORK_DIR/$v.ko" 2>&1) ||
        test_result_finish FAIL "Cannot build $v variant of $MSIG_CAND: $out"
    log_info "built $v: $out"
done

# run_round <label> <mode> : overlapping loaders, one variant per worker
#   mode=mixed : worker i loads variant i mod len(VARIANTS)
#   mode=race  : every worker loads the same unsigned copy (enforcement off)
# Overlapping finit_module calls on one file are idempotent in the kernel
# (kernel/module/main.c idempotent_init_module): the first caller loads, the
# callers waiting on it get its return value (0), and a caller that arrives
# after it completed gets EEXIST or EBUSY. So every strip worker must report
# 0, EEXIST or EBUSY, at least one must load, and exactly one module instance
# may be listed in /proc/modules afterwards.
run_round() {
    rr_label="$1"; rr_mode="$2"
    rr_i=0
    rr_vlist=""
    # shellcheck disable=SC2086 # Word splitting of the variant list is intended.
    set -- $VARIANTS
    rr_nv=$#
    rr_files=""
    while [ "$rr_i" -lt "$WORKERS" ]; do
        if [ "$rr_mode" = race ]; then
            rr_v='strip'
        else
            rr_idx=$((rr_i % rr_nv + 1))
            eval "rr_v=\${$rr_idx}"
        fi
        rr_vlist="$rr_vlist $rr_v"
        rr_files="$rr_files $WORK_DIR/$rr_v.ko"
        rr_i=$((rr_i + 1))
    done
    rr_t0=$(msig_taint_value)
    rr_b0=$(msig_unsigned_taint "$rr_t0")
    rr_mark=$(kernel_log_mark 2>/dev/null || true)
    # shellcheck disable=SC2086 # Word splitting of the file list is intended.
    rr_out=$(msig_py loadmany $rr_files 2>&1)
    printf '%s\n' "$rr_out" >"$OUT_DIR/$rr_label.out"
    log_info "[$rr_label] workers=$WORKERS variants:$rr_vlist"
    printf '%s\n' "$rr_out" | while IFS= read -r l; do log_info "[$rr_label] $l"; done
    rr_ok=0
    rr_w=0
    rr_bad=""
    rr_real=0
    rr_strip=0
    rr_seen=0
    rr_dup=0
    for rr_v in $rr_vlist; do
        rr_line=$(printf '%s\n' "$rr_out" | grep "^worker=$rr_w ")
        rr_rc=$(printf '%s\n' "$rr_line" | sed -n 's/.* rc=\(-\{0,1\}[0-9]*\) .*/\1/p')
        rr_err=$(printf '%s\n' "$rr_line" | sed -n 's/.* err=\([A-Z0-9_]*\) .*/\1/p')
        if [ -n "$rr_rc" ]; then rr_seen=$((rr_seen + 1)); fi
        [ "$rr_v" != strip ] || rr_strip=$((rr_strip + 1))
        [ "$rr_rc" != 0 ] || rr_real=$((rr_real + 1))
        if [ "$rr_mode" = race ]; then
            if [ "$rr_rc" = 0 ]; then
                rr_ok=$((rr_ok + 1))
            elif [ "$rr_err" = EEXIST ] || [ "$rr_err" = EBUSY ]; then
                rr_ok=$((rr_ok + 1))
                rr_dup=$((rr_dup + 1))
            else
                rr_bad="$rr_bad w$rr_w:$rr_v:rc=$rr_rc:$rr_err"
            fi
        else
            rr_exp=$(msig_expect "$rr_v" "$MSIG_ENFORCED")
            # A variant that may load races the other loads of the same module
            # name: the loser gets EEXIST or EBUSY, which counts as that load.
            case " $rr_exp " in
                *" LOAD "*)
                    if [ "$rr_err" = EEXIST ] || [ "$rr_err" = EBUSY ]; then
                        rr_exp="$rr_exp EEXIST EBUSY"
                        rr_err=LOAD
                        rr_rc=0
                        rr_dup=$((rr_dup + 1))
                    fi
                    ;;
            esac
            if [ -n "$rr_rc" ] && msig_outcome_ok "$rr_exp" "$rr_rc" "$rr_err"; then
                rr_ok=$((rr_ok + 1))
            else
                rr_bad="$rr_bad w$rr_w:$rr_v:rc=$rr_rc:$rr_err(expected $rr_exp)"
            fi
        fi
        rr_w=$((rr_w + 1))
    done
    rr_fail=0
    if [ "$rr_seen" -ne "$WORKERS" ]; then
        test_result_record FAIL "[$rr_label] only $rr_seen of $WORKERS workers reported a result: $rr_out"
        rr_fail=1
    fi
    if [ -n "$rr_bad" ]; then
        test_result_record FAIL "[$rr_label] unexpected worker verdicts:$rr_bad"
        rr_fail=1
    fi
    rr_inst=$(awk -v n="$MSIG_CAND_NAME" '$1 == n { c++ } END { print c + 0 }' /proc/modules 2>/dev/null)
    log_info "[$rr_label] strip workers=$rr_strip returned 0=$rr_real refused as duplicate=$rr_dup, $MSIG_CAND_NAME instances in /proc/modules=$rr_inst"
    if [ "$rr_strip" -gt 0 ] && [ "$MSIG_ENFORCED" -eq 0 ] && [ "$rr_real" -lt 1 ]; then
        test_result_record FAIL "[$rr_label] none of $rr_strip overlapping unsigned loads of $MSIG_CAND_NAME returned 0 with enforcement off, at least 1 must load"
        rr_fail=1
    fi
    if [ "$rr_real" -gt 0 ] && [ "$rr_inst" != 1 ]; then
        test_result_record FAIL "[$rr_label] $rr_real loads returned 0 but /proc/modules lists $rr_inst instances of $MSIG_CAND_NAME, exactly 1 must"
        rr_fail=1
    fi
    if [ "$rr_real" -gt 0 ]; then
        msig_py unload "$MSIG_CAND_NAME" >/dev/null 2>&1 || true
    fi
    if msig_is_loaded "$MSIG_CAND_NAME"; then
        test_result_record FAIL "[$rr_label] $MSIG_CAND_NAME is still loaded after the round"
        rr_fail=1
    fi
    rr_t1=$(msig_taint_value)
    rr_b1=$(msig_unsigned_taint "$rr_t1")
    if [ "$rr_real" -eq 0 ] && [ "$rr_b0" = 0 ] && [ "$rr_b1" = 1 ]; then
        test_result_record FAIL "[$rr_label] all loads were rejected but the unsigned-module taint (bit 13) was set: tainted $rr_t0 -> $rr_t1"
        rr_fail=1
    fi
    rr_frc=0
    msig_fault_check "$rr_mark" "$OUT_DIR" "$rr_label" "$MSIG_CAND_NAME" || rr_frc=$?
    if [ "$rr_frc" -eq 1 ]; then
        test_result_record FAIL "[$rr_label] kernel fault in the module load path during overlapping loads (blocks above)"
        rr_fail=1
    fi
    if [ "$rr_fail" -eq 0 ]; then
        log_info "[$rr_label] ok: $rr_ok/$WORKERS verdicts as expected, loaded=$rr_real tainted $rr_t0 -> $rr_t1"
    fi
    return "$rr_fail"
}

start_background() {
    sb_i=0
    while [ "$sb_i" -lt "$LOAD_CPUS" ]; do
        ( while :; do :; done ) &
        BG_PIDS="$BG_PIDS $!"
        sb_i=$((sb_i + 1))
    done
    log_info "Background load: $LOAD_CPUS busy loops (pids$BG_PIDS)"
}

# Variants that may load with enforcement off (strip, and tamper when the
# signing key is missing) taint the kernel.
if [ "$MSIG_ENFORCED" -eq 0 ] && [ "$ALLOW_TAINT" -eq 0 ]; then
    VARIANTS=$(printf '%s\n' "$VARIANTS" | sed 's/strip//; s/tamper//')
    test_result_record SKIP "Unsigned-load and tamper workers not run: they may load with enforcement off, and --allow-taint 0 forbids tainting the kernel"
fi
log_info "Worker variants:$VARIANTS"

failed=0
round=1
while [ "$round" -le "$ROUNDS" ]; do
    run_round "idle-r$round" mixed || failed=1
    round=$((round + 1))
done
start_background
round=1
while [ "$round" -le "$ROUNDS" ]; do
    run_round "loaded-r$round" mixed || failed=1
    round=$((round + 1))
done
stop_background
if [ "$MSIG_ENFORCED" -eq 0 ] && [ "$ALLOW_TAINT" -eq 1 ]; then
    run_round "race-same-module" race || failed=1
fi
if [ "$failed" -eq 0 ]; then
    test_result_record PASS "$((ROUNDS * 2)) mixed rounds of $WORKERS overlapping loaders (idle and under $LOAD_CPUS busy loops) all matched the enforcement policy (enforced=$MSIG_ENFORCED)"
fi

test_result_finish
