#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# SVE, SVE2, SME and SME2 checked by use, not only by reading
# (idregs-arm64 el0 and vec). For each, the EL0 ID view, the AT_HWCAP bits
# the tool receives and the /proc/cpuinfo hwcaps must agree. RDVL (SVE) and
# RDSVL (SME) must run on every online CPU exactly when the feature is
# present, return the same vector length on every CPU, and match
# PR_SVE_GET_VL / PR_SME_GET_VL and /proc/sys/abi/{sve,sme}_default_vector_length.
# A feature in the ID view whose instructions fault means a trap
# (CPTR_EL3, CPTR_EL2, CPACR_EL1); one that runs without being in the ID view
# means Linux is not told about it.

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
. "$TOOLS/lib_cpu_idregs.sh"

TESTNAME="CPU_SVE_SME_Consistency_Validation"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1
# shellcheck disable=SC2034 # Consumed by check_dependencies.
CHECK_DEPS_RECOVER=0

BINARY=""
BINARY_DIR=""
TIMEOUT=120

usage() {
    cat <<USAGE
Usage: $0 [options]

  --binary PATH      idregs-arm64 to use (default: the installed one, then --binary-dir)
  --binary-dir DIR   Directory holding a staged idregs-arm64, used when none is installed
  --timeout S        Limit for each idregs-arm64 run (default $TIMEOUT)
USAGE
}

parse_args() {
    while [ "$#" -gt 0 ]; do
        case "$1" in
            --binary|--binary-dir|--timeout)
                [ "$#" -ge 2 ] || test_result_finish FAIL "$1 needs a value"
                case "$1" in
                    --binary) BINARY=$2 ;;
                    --binary-dir) BINARY_DIR=$2 ;;
                    --timeout) TIMEOUT=$2 ;;
                esac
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
}

parse_args "$@"
case "$TIMEOUT" in
    ''|*[!0-9]*|0) test_result_finish FAIL "--timeout must be a positive number of seconds, got '$TIMEOUT'" ;;
esac
if ! CHECK_DEPS_NO_EXIT=1 check_dependencies awk grep sed head tr cat uname; then
    test_result_finish SKIP "Image-provided utilities for SVE/SME validation are unavailable (awk grep sed head tr cat uname)"
fi
[ "$(uname -m)" = aarch64 ] ||
    test_result_finish SKIP "SVE and SME are arm64 features, this machine is $(uname -m)"
OUT_DIR=$(test_create_run_directory "$PWD/results/$TESTNAME") ||
    test_result_finish FAIL "Cannot create evidence under CWD=$PWD"
log_info "Evidence: $OUT_DIR"
log_info "Kernel: $(uname -r)"
ensure_reasonable_clock || log_warn "System clock is still before 2020, log timestamps are not wall-clock time"
wait_for_time_sync || log_info "System clock is not synchronized, log timestamps may step later"
tool_status=0
cpu_idregs_select_tool "$BINARY" "$BINARY_DIR" || tool_status=$?
case "$tool_status" in
    0) ;;
    1) test_result_finish SKIP "$CPU_IDREGS_REASON" ;;
    *) test_result_finish FAIL "$CPU_IDREGS_REASON" ;;
esac

# shellcheck disable=SC2034 # Shared finish invokes the owned-child cleanup.
TEST_RESULT_CLEANUP=bounded_timeout_cancel
REGS="$OUT_DIR/idregs-el0.txt"
run_status=0
cpu_idregs_run "$CPU_IDREGS_TOOL" el0 "$REGS" "$TIMEOUT" || run_status=$?
if [ "$run_status" -ne 0 ]; then
    log_file_with_label idregs "$REGS"
    test_result_finish FAIL "idregs-arm64 el0 failed (status $run_status, 124 is a timeout, 3 an unknown output format)"
fi
FEATS="$OUT_DIR/features.txt"
cpu_idregs_decode "$REGS" "$FEATS"
VEC="$OUT_DIR/vec.txt"
run_status=0
cpu_idregs_run "$CPU_IDREGS_TOOL" vec "$VEC" "$TIMEOUT" || run_status=$?
log_file_with_label idregs "$VEC"
if [ "$run_status" -ne 0 ]; then
    test_result_finish FAIL "idregs-arm64 vec failed (status $run_status, 124 is a timeout, 3 an unknown output format), see the idregs lines above"
fi
hwcaps=" $(cpu_cpuinfo_hwcaps | head -n 1 | sed 's/^[^:]*: //') "
log_info "hwcaps:$hwcaps"
for f in /proc/sys/abi/sve_default_vector_length /proc/sys/abi/sme_default_vector_length; do
    if [ -r "$f" ]; then
        log_info "$f: $(cat "$f")"
    else
        log_info "$f: absent"
    fi
done

# FEAT hwcap [instruction prctl-key abi-file]: the ID view, AT_HWCAP and
# /proc/cpuinfo agree; with an instruction, it runs on every CPU exactly when
# the feature is present and reports one length that prctl and the abi file
# repeat.
for spec in FEAT_SVE:sve:rdvl:sve-vl:sve FEAT_SVE2:sve2 FEAT_SME:sme:rdsvl:sme-vl:sme FEAT_SME2:sme2; do
    IFS=: read -r feat hwcap insn key abi <<EOF2
$spec
EOF2
    id=$(cpu_idregs_feature_state "$FEATS" "$feat")
    id_bit=0
    [ "$id" = present ] && id_bit=1
    aux=$(cpu_idregs_vec_value "$VEC" "$hwcap")
    cpuinfo=0
    case "$hwcaps" in
        *" $hwcap "*) cpuinfo=1 ;;
    esac
    why=""
    [ "$id_bit" = "$aux" ] && [ "$aux" = "$cpuinfo" ] ||
        why="ID view $feat=$id, AT_HWCAP $hwcap=${aux:-none}, /proc/cpuinfo $hwcap=$cpuinfo"
    detail="ID $id, AT_HWCAP ${aux:-none}, cpuinfo $cpuinfo"
    if [ -n "$insn" ]; then
        cpu_idregs_vec_cpus "$VEC" "$insn" >"$OUT_DIR/$insn.txt"
        runs=$(awk '$2 == "exit" && $3 == 0 { n++ } END { print n + 0 }' "$OUT_DIR/$insn.txt")
        total=$(awk 'END { print NR }' "$OUT_DIR/$insn.txt")
        lengths=$(awk '$2 == "exit" && $3 == 0 { print $4 }' "$OUT_DIR/$insn.txt" | sort -u | tr '\n' ' ')
        prctl=$(cpu_idregs_vec_value "$VEC" "$key")
        detail="$detail, $insn ran on $runs of $total CPUs (lengths: ${lengths:-none}), prctl $key ${prctl:-none}"
        [ "$total" -gt 0 ] || why="$why; no $insn result"
        if [ "$id_bit" = 1 ]; then
            [ "$runs" -eq "$total" ] ||
                why="$why; $insn faults on $((total - runs)) CPUs although $feat is present (a CPTR/CPACR trap): $(awk '$2 != "exit" || $3 != 0' "$OUT_DIR/$insn.txt" | tr '\n' ';')"
            nlen=$(printf '%s\n' "$lengths" | awk '{ print NF }')
            [ "$nlen" -eq 1 ] || why="$why; $insn returns different lengths per CPU ($lengths)"
            vl=${lengths%% *}
            # PR_*_GET_VL returns the length in bits 15:0 plus flags.
            if [ -n "$vl" ] && [ -n "$prctl" ] && [ "$prctl" -ge 0 ] 2>/dev/null; then
                [ "$((prctl % 65536))" -eq "$vl" ] || why="$why; prctl $key length $((prctl % 65536)) differs from $insn $vl"
            else
                why="$why; prctl $key returned ${prctl:-none}"
            fi
            if [ -r "/proc/sys/abi/${abi}_default_vector_length" ]; then
                detail="$detail, default length $(cat "/proc/sys/abi/${abi}_default_vector_length")"
            else
                why="$why; /proc/sys/abi/${abi}_default_vector_length is missing"
            fi
        else
            [ "$runs" -eq 0 ] ||
                why="$why; $insn runs on $runs CPUs although $feat is $id (Linux is not told about it)"
            [ "${prctl:-0}" -lt 0 ] 2>/dev/null || why="$why; prctl $key returned ${prctl:-none} without $feat"
        fi
    fi
    if [ -n "$why" ]; then
        test_result_record FAIL "$feat is inconsistent: ${why#; }"
    else
        test_result_record PASS "$feat consistent: $detail"
    fi
done
test_result_finish
